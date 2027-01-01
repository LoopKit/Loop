//
//  PredictionScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import Charts
import LoopKit
import LoopKitUI
import LoopCore
import LoopAlgorithm

private typealias P = LoopDesign.Palette

/// How Loop gets from the latest reading to its eventual prediction, one input at a time. All values are mg/dL.
///
/// Carbs, insulin and retrospective correction simply add up. Momentum doesn't: for the first few minutes it takes
/// over from the others, so it goes after them and its push is the difference it makes to the three together. Each
/// step starts where the last one ended, so the pushes always sum to the prediction.
struct PredictionBreakdown: Equatable {
    struct Step: Identifiable, Equatable {
        let input: PredictionInputEffect
        /// False when it has been ticked off: `change` is then what it would add.
        let included: Bool
        let start: Double
        let change: Double

        var id: Int { input.rawValue }
        var end: Double { included ? start + change : start }

        /// The change as shown. It's the difference between the rounded totals either side, so the figures on screen add up.
        func change(in unit: GlucoseUnitStyle) -> Double {
            guard included else { return unit.value(change) }
            let scale: Double = unit.isMmol ? 10 : 1
            func shown(_ mgdl: Double) -> Double { (unit.value(mgdl) * scale).rounded(.toNearestOrEven) / scale }
            return shown(end) - shown(start)
        }

        func changeText(in unit: GlucoseUnitStyle) -> String {
            let decimals = unit.isMmol ? 1 : 0
            let change = change(in: unit)
            return abs(change) < pow(10, -Double(decimals)) / 2 ? LoopFormat.number(0, decimals: decimals) : LoopFormat.signed(change, decimals: decimals)
        }
    }

    static let order: [PredictionInputEffect] = [.carbs, .insulin, .retrospection, .momentum, .slowRetrospectiveCorrection]

    let now: Double
    let steps: [Step]
    var eventual: Double { steps.last?.end ?? now }

    /// - Parameter eventual: where the prediction ends with only these inputs, or nil without a reading to start from.
    init?(available: [PredictionInputEffect], selected: PredictionInputEffect, eventual: (PredictionInputEffect) throws -> Double?) rethrows {
        guard let now = try eventual([]) else { return nil }
        var steps: [Step] = []
        var applied: PredictionInputEffect = []
        var total = now
        for input in Self.order where available.contains(input) {
            guard let next = try eventual(applied.union(input)) else { return nil }
            let included = selected.contains(input)
            steps.append(Step(input: input, included: included, start: total, change: next - total))
            if included {
                applied.formUnion(input)
                total = next
            }
        }
        self.now = now
        self.steps = steps
    }
}

/// Reads Loop's last run and replays its prediction with inputs left out. It only ever reads: what-ifs are worked out
/// from a copy of the algorithm's input, and nothing here is stored or reaches dosing.
@MainActor
final class PredictionModel: ObservableObject {
    struct Forecast {
        let breakdown: PredictionBreakdown
        /// The prediction with the chosen inputs.
        let prediction: [GlucosePoint]
    }

    @Published private(set) var forecast: Forecast?
    /// Loop's own prediction, the one it doses on.
    @Published private(set) var loopPrediction: [GlucosePoint] = []
    /// Loop's prediction as the guard and runway experiment's low guard checks it.
    @Published private(set) var guardedPrediction: [GlucosePoint] = []
    @Published private(set) var readings: [GlucosePoint] = []
    @Published private(set) var targetBands: [TargetBand] = []
    @Published private(set) var output: AlgorithmOutput<StoredCarbEntry>?
    @Published private(set) var latestGlucose: LoopQuantity?
    @Published private(set) var error: String?
    @Published private(set) var loaded = false
    @Published private(set) var now = Date()
    @Published private(set) var selected = PredictionInputEffect.all

    // As in the classic screen: suspending delivery isn't offered because LoopAlgorithm can't predict it.
    let available: [PredictionInputEffect] = [.carbs, .insulin, .retrospection, .momentum]
        + (UserDefaults.standard.guardAndRunwayEnabled ? [.guardAndRunway] : [])
        + (UserDefaults.standard.slowRetrospectiveCorrectionEnabled ? [.slowRetrospectiveCorrection] : [])

    private let loopDataManager: LoopDataManager
    private let provider: LoopHistoryProvider
    private var task: Task<Void, Never>?

    init(loopDataManager: LoopDataManager, provider: LoopHistoryProvider) {
        self.loopDataManager = loopDataManager
        self.provider = provider
    }

    var leftOut: [PredictionInputEffect] { available.filter { !selected.contains($0) } }

    func toggle(_ input: PredictionInputEffect) {
        selected.formSymmetricDifference(input)
        reload()
    }

    func selectAll() {
        selected = .all
        reload()
    }

    func reload() {
        task?.cancel()
        task = Task {
            let state = await loopDataManager.algorithmDisplayState
            let now = Date()
            let window = DateInterval(start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(7 * 3600))
            let bands = (try? await provider.glucoseTargetBands(in: window)) ?? []
            var forecast: Forecast?
            var failure: String?
            if let input = state.input {
                do {
                    forecast = try await Self.forecast(input, multiplier: state.sensitivityMultiplier, available: available, selected: selected)
                } catch {
                    failure = error.localizedDescription
                }
            }
            guard !Task.isCancelled else { return }

            self.now = now
            self.forecast = forecast
            error = failure
            output = state.output
            latestGlucose = loopDataManager.latestGlucose?.quantity
            readings = (state.input?.glucoseHistory ?? []).filter { $0.startDate >= window.start }.map {
                GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter))
            }
            let predicted = state.output?.predictedGlucose ?? []
            loopPrediction = Self.points(predicted)
            if selected.contains(.guardAndRunway), let guardAndRunway = state.output?.guardAndRunway, guardAndRunway.bandApplied {
                guardedPrediction = Self.points(guardAndRunway.guarded(predicted))
            } else {
                guardedPrediction = []
            }
            targetBands = bands
            loaded = true
        }
    }

    /// Several runs of the prediction, so off the main thread.
    nonisolated private static func forecast(_ input: StoredDataAlgorithmInput, multiplier: Double, available: [PredictionInputEffect], selected: PredictionInputEffect) async throws -> Forecast? {
        func predict(_ inputs: PredictionInputEffect) throws -> [GlucosePoint] {
            points(try input.predictGlucose(effectsOptions: inputs.algorithmEffectOptions,
                                            sensitivityMultiplier: inputs.contains(.slowRetrospectiveCorrection) ? multiplier : 1))
        }
        guard let breakdown = try PredictionBreakdown(available: available, selected: selected, eventual: { try predict($0).last?.mgdl }) else { return nil }
        return Forecast(breakdown: breakdown, prediction: try predict(selected))
    }

    nonisolated private static func points(_ glucose: [LoopAlgorithm.PredictedGlucoseValue]) -> [GlucosePoint] {
        glucose.map(\.loopKit).map { GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) }
    }
}

/// Why Loop thinks glucose is heading where it is: each input's own push, standing between the reading now and the
/// eventual one, and adding up to it. Ticking an input off asks "what if", and says so.
struct PredictionScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var model: PredictionModel

    init(loopDataManager: LoopDataManager, provider: LoopHistoryProvider) {
        _model = StateObject(wrappedValue: PredictionModel(loopDataManager: loopDataManager, provider: provider))
    }

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s6) {
                if let forecast = model.forecast, model.error == nil {
                    headline(forecast)
                    breakdownCard(forecast.breakdown)
                    LoopCard {
                        CardHeader(title: NSLocalizedString("Over the next 6 hours", comment: "Title of the prediction screen's chart of glucose over time"))
                        ForecastChart(readings: model.readings, loop: model.loopPrediction,
                                      whatIf: isWhatIf ? forecast.prediction : [], guarded: model.guardedPrediction,
                                      targetBands: model.targetBands, unit: unit, now: model.now)
                    }
                    workings
                } else if model.loaded {
                    unavailable
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                }
            }
            .padding(LoopDesign.Space.s4)
        }
        .background(P.surface)
        .navigationTitle(NSLocalizedString("Prediction", comment: "Title of the screen explaining Loop's glucose prediction"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reload() }
        // Loop posts several of these in a burst, from its data queue.
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated).debounce(for: .seconds(0.5), scheduler: RunLoop.main)) { _ in model.reload() }
    }

    /// Guard and runway changes what the low guard checks, not the prediction, so leaving it out isn't a different forecast.
    private var leftOut: [PredictionInputEffect] { model.leftOut.filter { $0 != .guardAndRunway } }
    private var isWhatIf: Bool { !leftOut.isEmpty }

    private func glucose(_ mgdl: Double) -> String { "\(unit.formatPrediction(mgdl)) \(unit.unitName)" }

    // MARK: Headline

    private func headline(_ forecast: PredictionModel.Forecast) -> some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s1) {
            Text(String(format: isWhatIf
                        ? NSLocalizedString("It would be %1$@ %2$@", comment: "Title on the prediction screen while an input is ticked off: where glucose would end up without it. (1: predicted glucose; 2: glucose unit)")
                        : NSLocalizedString("Heading for %1$@ %2$@", comment: "Title on the bolus screen: where Loop predicts glucose will end up. (1: predicted glucose; 2: glucose unit)"),
                        unit.formatPrediction(forecast.breakdown.eventual), unit.unitName))
                .font(LoopDesign.Typeface.title)
                .foregroundStyle(P.ink)
                .contentTransition(.numericText())
                .accessibilityAddTraits(.isHeader)
            if isWhatIf, let loop = model.loopPrediction.last {
                Text(String(format: NSLocalizedString("This is a what-if. Loop still predicts %1$@, and that's what your dosing uses.", comment: "Under the what-if glucose on the prediction screen, while an input is ticked off. (1: Loop's own predicted glucose with its unit)"), glucose(loop.mgdl)))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Button(NSLocalizedString("Put everything back", comment: "Button on the prediction screen that ticks every input again")) { animated { model.selectAll() } }
                    .font(LoopDesign.Typeface.subhead.weight(.semibold))
                    .foregroundStyle(P.accentInk)
                    .frame(minHeight: 44)
            } else if let end = forecast.prediction.last {
                Text(subtitle(end))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subtitle(_ end: GlucosePoint) -> String {
        let time = LoopFormat.time(end.date)
        guard let target = target(at: end.date) else {
            return String(format: NSLocalizedString("By %1$@", comment: "Prediction screen: when Loop's prediction ends. (1: time)"), time)
        }
        let low = unit.format(target.lowerBound), high = unit.format(target.upperBound)
        return String(format: NSLocalizedString("By %1$@, against a target of %2$@", comment: "Prediction screen: when Loop's prediction ends, and the glucose target. (1: time; 2: target or target range, e.g. 4.5–6.0)"), time, low == high ? low : "\(low)–\(high)")
    }

    private func target(at date: Date) -> ClosedRange<Double>? {
        (model.targetBands.last { $0.start <= date && date <= $0.end } ?? model.targetBands.last)?.range
    }

    // MARK: Breakdown

    private func breakdownCard(_ breakdown: PredictionBreakdown) -> some View {
        LoopCard {
            CardHeader(title: NSLocalizedString("What's pushing it", comment: "Title of the prediction screen's card showing how much each input raises or lowers glucose"))
            PushChart(breakdown: breakdown, target: target(at: model.now), unit: unit)
            VStack(spacing: 0) {
                ForEach(model.available, id: \.rawValue) { input in
                    Rectangle().fill(P.separator.opacity(0.5)).frame(height: 0.5)
                    row(input, step: breakdown.steps.first { $0.input == input })
                }
            }
            Text(NSLocalizedString("Tick one off to see the prediction without it. It's only a what-if and never changes your dosing.", comment: "Under the inputs on the prediction screen: ticking one off is for looking only"))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ input: PredictionInputEffect, step: PredictionBreakdown.Step?) -> some View {
        let selected = model.selected.contains(input)
        return Button { animated { model.toggle(input) } } label: {
            HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s3) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? P.ink : P.inkMuted)
                let change = step?.changeText(in: unit)
                let pushes = selected && step.map { abs($0.change(in: unit)) > 0.001 } == true
                let names = VStack(alignment: .leading, spacing: 2) {
                    Text(input.localizedTitle ?? "")
                        .font(LoopDesign.Typeface.body)
                        .foregroundStyle(selected ? P.ink : P.inkMuted)
                    if let detail = detail(input, step: step) {
                        Text(detail)
                            .font(LoopDesign.Typeface.footnote)
                            .foregroundStyle(P.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                let amount = Text(change ?? NSLocalizedString("No push", comment: "Prediction screen: this input doesn't change the prediction itself"))
                    .font(change == nil ? LoopDesign.Typeface.subhead : LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(pushes ? PushChart.ink(input) : P.inkMuted)
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) { names; amount }
                    Spacer(minLength: 0)
                } else {
                    names
                    Spacer(minLength: LoopDesign.Space.s2)
                    amount
                }
            }
            .padding(.vertical, LoopDesign.Space.s3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(NSLocalizedString("Shows the prediction with or without this. It doesn't change your dosing.", comment: "VoiceOver hint for an input on the prediction screen"))
    }

    private var details: PredictionInputDetails {
        PredictionInputDetails(
            glucoseUnit: displayGlucosePreference.unit,
            latestGlucose: model.latestGlucose,
            lastDiscrepancy: model.output?.effects.retrospectiveGlucoseDiscrepancies.last?.loopKit.quantity,
            totalRetrospectiveCorrection: model.output?.effects.totalRetrospectiveCorrectionEffect.map { LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: $0) },
            guardAndRunway: model.output?.guardAndRunway,
            slowRetrospectiveCorrection: model.output?.slowRetrospectiveCorrection)
    }

    /// The person's own figures behind an input; how it's worked out is at the foot of the screen.
    private func detail(_ input: PredictionInputEffect, step: PredictionBreakdown.Step?) -> String? {
        switch input {
        case .carbs:
            return model.output?.activeCarbs.map {
                String(format: NSLocalizedString("%1$@ still to absorb", comment: "Prediction screen, under Carbohydrates: carbs on board. (1: amount, e.g. 32 g)"), LoopFormat.grams($0))
            }
        case .insulin:
            return model.output?.activeInsulin.map {
                $0 < 0
                    ? String(format: NSLocalizedString("%1$@ less than your scheduled basal", comment: "Prediction screen, under Insulin: active insulin is negative because Loop has given less than the basal schedule. (1: amount, e.g. 0.35 U)"), LoopFormat.doseUnits(-$0))
                    : String(format: NSLocalizedString("%1$@ still working", comment: "Prediction screen, under Insulin: active insulin. (1: amount, e.g. 1.25 U)"), LoopFormat.doseUnits($0))
            }
        case .momentum:
            return NSLocalizedString("How fast glucose has been moving", comment: "Prediction screen, under Glucose Momentum: what it is, in a few words")
        case .retrospection:
            guard let retrospection = details.retrospection, step?.change == 0 else { return details.retrospection }
            // The algorithm sets it aside when readings jump, which would otherwise look like a mistake here.
            return retrospection + "\n" + NSLocalizedString("Loop isn't using this right now.", comment: "Prediction screen, under Retrospective Correction: there is a difference to correct for, but the algorithm has set it aside")
        case .guardAndRunway:
            return details.guardAndRunwayText
        case .slowRetrospectiveCorrection:
            return details.slowRetrospectiveCorrectionText
        default:
            return nil
        }
    }

    // MARK: Workings

    private var workings: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            Text(NSLocalizedString("How Loop works them out", comment: "Heading over the explanations of each input at the foot of the prediction screen"))
                .font(LoopDesign.Typeface.headline)
                .foregroundStyle(P.ink)
                .accessibilityAddTraits(.isHeader)
            ForEach(model.available, id: \.rawValue) { input in
                VStack(alignment: .leading, spacing: 2) {
                    Text(input.localizedTitle ?? "")
                        .font(LoopDesign.Typeface.subhead.weight(.semibold))
                        .foregroundStyle(P.ink)
                    Text(input.localizedDescription(forGlucoseUnit: displayGlucosePreference.unit) ?? "")
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, LoopDesign.Space.s4)
    }

    private var unavailable: some View {
        LoopCard {
            CardHeader(title: NSLocalizedString("Glucose prediction unavailable", comment: "VoiceOver label for the prediction chart when Loop has no prediction"))
            Text(model.error ?? NSLocalizedString("Loop needs a recent glucose reading and your therapy settings to predict. Check your CGM, then come back.", comment: "Prediction screen when Loop has no prediction: what to do"))
                .font(LoopDesign.Typeface.subhead)
                .foregroundStyle(P.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func animated(_ change: () -> Void) {
        if reduceMotion { change() } else { withAnimation(.snappy(duration: 0.3), change) }
    }
}

// MARK: - Push chart

/// A bridge from the reading now to the eventual one: each input hangs where the last left off, up if it raises
/// glucose and down if it lowers it. It has no scale of its own because the totals part way aren't predictions.
private struct PushChart: View {
    let breakdown: PredictionBreakdown
    let target: ClosedRange<Double>?
    let unit: GlucoseUnitStyle

    static func color(_ input: PredictionInputEffect) -> Color {
        switch input {
        case .carbs: return P.carbs
        case .insulin: return P.insulin
        // Both come from the glucose readings themselves.
        default: return P.glucose
        }
    }

    static func ink(_ input: PredictionInputEffect) -> Color {
        switch input {
        case .carbs: return P.carbsInk
        case .insulin: return P.insulinInk
        default: return P.glucoseInk
        }
    }

    private static func name(_ input: PredictionInputEffect) -> String {
        switch input {
        case .carbs: return NSLocalizedString("Carbs", comment: "Chart legend and label: carbohydrates")
        case .insulin: return NSLocalizedString("Insulin", comment: "Title of the prediction input effect for insulin")
        case .momentum: return NSLocalizedString("Momentum", comment: "Short name under a bar on the prediction screen: glucose momentum. Keep it short.")
        case .retrospection: return NSLocalizedString("Correction", comment: "Short name under a bar on the prediction screen: retrospective correction. Keep it short.")
        default: return NSLocalizedString("Slow corr.", comment: "Short name under a bar on the prediction screen: slow retrospective correction. Keep it short.")
        }
    }

    private var end: Double { Double(breakdown.steps.count + 1) }

    private var domain: ClosedRange<Double> {
        let levels = [breakdown.now] + breakdown.steps.flatMap { [$0.start, $0.start + $0.change] } + (target.map { [$0.lowerBound, $0.upperBound] } ?? [])
        let low = levels.min() ?? 0, high = levels.max() ?? 1
        // Room for a figure above the tallest bar and below the lowest.
        let margin = max((high - low) * 0.16, 10)
        return (low - margin)...(high + margin)
    }

    var body: some View {
        VStack(spacing: LoopDesign.Space.s1) {
            chart
            // Each column of the chart is the same width, so the names line up under their bars.
            HStack(alignment: .top, spacing: 0) {
                ForEach(0...breakdown.steps.count + 1, id: \.self) { column in
                    Text(name(ofColumn: column))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 1)
                        .frame(maxWidth: .infinity)
                }
            }
            .font(LoopDesign.Typeface.caption)
            .foregroundStyle(P.inkMuted)
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        // Charts always run left to right, so the names must too.
        .environment(\.layoutDirection, .leftToRight)
        // The rows underneath say all of this.
        .accessibilityHidden(true)
    }

    private var chart: some View {
        Chart {
            if let target {
                RectangleMark(xStart: .value("Start", -0.5), xEnd: .value("End", end + 0.5),
                              yStart: .value("Low", target.lowerBound), yEnd: .value("High", target.upperBound))
                    .foregroundStyle(P.targetBand)
            }
            ForEach(Array(breakdown.steps.enumerated()), id: \.element.id) { index, step in
                RuleMark(xStart: .value("From", Double(index)), xEnd: .value("To", Double(index + 1)), y: .value("Level", step.start))
                    .foregroundStyle(P.inkMuted.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            RuleMark(xStart: .value("From", end - 1), xEnd: .value("To", end), y: .value("Level", breakdown.eventual))
                .foregroundStyle(P.inkMuted.opacity(0.6))
                .lineStyle(StrokeStyle(lineWidth: 1))
            ForEach(Array(breakdown.steps.enumerated()), id: \.element.id) { index, step in
                let x = Double(index + 1)
                RectangleMark(xStart: .value("Left", x - 0.3), xEnd: .value("Right", x + 0.3),
                              yStart: .value("From", step.start), yEnd: .value("To", step.start + step.change))
                    .foregroundStyle(step.included ? Self.color(step.input) : P.inkMuted.opacity(0.18))
                    .cornerRadius(3)
                    .annotation(position: step.change < 0 ? .bottom : .top, spacing: 2) {
                        Text(step.changeText(in: unit))
                            .font(.system(.footnote, design: .rounded).weight(.semibold).monospacedDigit())
                            .foregroundStyle(step.included ? Self.ink(step.input) : P.inkMuted)
                            .fixedSize()
                    }
            }
            level(at: 0, mgdl: breakdown.now, label: unit.format(breakdown.now))
            level(at: end, mgdl: breakdown.eventual, label: unit.formatPrediction(breakdown.eventual))
        }
        .chartXScale(domain: -0.5...(end + 0.5))
        .chartYScale(domain: domain)
        .chartYAxis(.hidden)
        .chartXAxis(.hidden)
        .frame(height: 170)
    }

    private func name(ofColumn column: Int) -> String {
        if column == 0 { return NSLocalizedString("Now", comment: "Title at the top of the Now screen, showing current glucose and Loop status") }
        if column > breakdown.steps.count { return NSLocalizedString("Eventually", comment: "Label over Loop's eventual predicted glucose on the Now screen") }
        return Self.name(breakdown.steps[column - 1].input)
    }

    /// A glucose value: a level, not an amount, so it's a mark at its height rather than a bar from the floor.
    private func level(at x: Double, mgdl: Double, label: String) -> some ChartContent {
        RuleMark(xStart: .value("Left", x - 0.3), xEnd: .value("Right", x + 0.3), y: .value("Level", mgdl))
            .foregroundStyle(P.ink)
            .lineStyle(StrokeStyle(lineWidth: 4, lineCap: .round))
            .annotation(position: .top, spacing: 4) {
                Text(label)
                    .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
                    .foregroundStyle(P.ink)
                    .fixedSize()
            }
    }
}

// MARK: - Forecast chart

/// The last hour of readings and Loop's whole prediction, with the what-if beside it when there is one.
private struct ForecastChart: View {
    let readings: [GlucosePoint]
    let loop: [GlucosePoint]
    let whatIf: [GlucosePoint]
    let guarded: [GlucosePoint]
    let targetBands: [TargetBand]
    let unit: GlucoseUnitStyle
    let now: Date

    @State private var selection: Date?

    private var window: DateInterval {
        DateInterval(start: now.addingTimeInterval(-3600), end: max(now.addingTimeInterval(6 * 3600), loop.last?.date ?? now))
    }

    private var domain: ClosedRange<Double> {
        let highest = (readings + loop + whatIf).map(\.mgdl).max() ?? 180
        return unit.dayDomain.lowerBound...unit.value(max(highest + 18, 216))
    }

    private func clamp(_ mgdl: Double) -> Double {
        min(max(unit.value(mgdl), domain.lowerBound), domain.upperBound)
    }

    private var ticks: [Double] { (unit.dayTicks + [unit.isMmol ? 22 : 400]).filter { domain.contains($0) } }

    private var hours: [Date] {
        let calendar = Calendar.current
        guard var hour = calendar.dateInterval(of: .hour, for: now)?.end else { return [] }
        var marks: [Date] = []
        while hour <= window.end.addingTimeInterval(-1800) {
            if hour.timeIntervalSince(now) > 40 * 60, calendar.component(.hour, from: hour) % 2 == 0 { marks.append(hour) }
            hour.addTimeInterval(3600)
        }
        return marks
    }

    private static var loopLabel: String { NSLocalizedString("Loop prediction", comment: "Chart legend: dashed line is Loop's predicted glucose") }
    private static var whatIfLabel: String { NSLocalizedString("What-if", comment: "Prediction chart legend: the prediction with some inputs left out") }

    var body: some View {
        Chart {
            ForEach(Array(targetBands.enumerated()), id: \.offset) { _, band in
                RectangleMark(xStart: .value("Start", max(band.start, window.start)), xEnd: .value("End", min(band.end, window.end)),
                              yStart: .value("Low", clamp(band.range.lowerBound)), yEnd: .value("High", clamp(band.range.upperBound)))
                    .foregroundStyle(P.targetBand)
            }
            line(guarded, name: "guarded", color: P.glucose.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1, 4]))
            line(loop, name: "loop", color: P.glucose, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
            line(whatIf, name: "what-if", color: P.ink, style: StrokeStyle(lineWidth: 2, dash: [2, 3]))
            ForEach(Array(readings.enumerated()), id: \.offset) { _, point in
                PointMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)))
                    .symbolSize(14)
                    .foregroundStyle(P.glucose)
            }
            RuleMark(x: .value("Now", now))
                .foregroundStyle(P.inkMuted)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            if let selection {
                RuleMark(x: .value("Selected", selection)).foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: 170)
        .chartXScale(domain: window.start...window.end)
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: [now] + hours) { value in
                AxisGridLine().foregroundStyle(P.grid)
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -24) {
                    if let date = value.as(Date.self) {
                        Text(date == now ? NSLocalizedString("now", comment: "Prediction chart x-axis label marking the current time") : LoopFormat.time(date))
                            .frame(width: 48)
                    }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { _ in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel().font(LoopDesign.Typeface.caption).foregroundStyle(P.inkMuted)
            }
        }
        .chartOverlay { proxy in
            ScrubOverlay(proxy: proxy, selection: $selection, clampTo: window)
        }
        .overlay(alignment: .top) {
            if let selection {
                ScrubCallout(rows: scrubRows(at: selection)).allowsHitTesting(false)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary)
        if !whatIf.isEmpty {
            ChartLegend(items: [LegendItem(swatch: .dash(P.glucose), label: Self.loopLabel), LegendItem(swatch: .dash(P.ink), label: Self.whatIfLabel)])
        }
    }

    private func line(_ points: [GlucosePoint], name: String, color: Color, style: StrokeStyle) -> some ChartContent {
        ForEach(Array(points.filter { window.contains($0.date) }.enumerated()), id: \.offset) { _, point in
            LineMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)), series: .value("Series", name))
                .foregroundStyle(color)
                .lineStyle(style)
        }
    }

    private func value(_ points: [GlucosePoint], at date: Date) -> String? {
        nearest(points.map { ($0.date, $0.mgdl) }, to: date, within: 10 * 60).map { "\(unit.formatPrediction($0)) \(unit.unitName)" }
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        guard date > now else {
            if let value = value(readings, at: date) { rows.append(.init(label: nil, value: value, color: P.glucoseInk)) }
            return rows
        }
        if let value = value(loop, at: date) {
            rows.append(.init(label: NSLocalizedString("Predicted", comment: "Prediction chart callout label for Loop's predicted glucose at the touched time"), value: value, color: P.glucoseInk))
        }
        if let value = value(whatIf, at: date) { rows.append(.init(label: Self.whatIfLabel, value: value, color: P.ink)) }
        return rows
    }

    private var summary: String {
        guard let last = loop.last else {
            return NSLocalizedString("Glucose prediction unavailable", comment: "VoiceOver label for the prediction chart when Loop has no prediction")
        }
        return String(format: NSLocalizedString("Loop predicts %1$@ %2$@ by %3$@", comment: "VoiceOver summary of the prediction chart. (1: predicted glucose value; 2: glucose unit, mmol/L or mg/dL; 3: time of the prediction)"), unit.formatPrediction(last.mgdl), unit.unitName, LoopFormat.time(last.date))
    }
}
