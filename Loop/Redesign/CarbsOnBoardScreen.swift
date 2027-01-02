//
//  CarbsOnBoardScreen.swift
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

/// One meal: how much Loop has seen absorbed, against what its absorption time said to expect by then.
struct MealAbsorption: Identifiable, Equatable {
    enum Pace: Equatable {
        /// Too little is due yet to compare.
        case tooEarly
        case asExpected
        case slower
        case faster
        /// It has finished, and Loop saw clearly less or more than was entered.
        case lessThanEntered
        case moreThanEntered
    }

    let entry: StoredCarbEntry
    let grams: Double
    let absorbed: Double
    /// What the entry's own absorption time gives at the last reading Loop compared.
    let expected: Double
    /// How long it has taken, with Loop's estimate for what's left.
    let duration: TimeInterval
    /// When Loop counts on the rest being absorbed. Loop allows half as long again as the time entered.
    let finish: Date
    let isAbsorbing: Bool

    var id: String { entry.syncIdentifier ?? "\(entry.startDate.timeIntervalSince1970)-\(grams)" }
    var enteredDuration: TimeInterval { entry.absorptionTime ?? CarbMath.defaultAbsorptionTime }

    init(entry: StoredCarbEntry, absorption: AbsorbedCarbValue) {
        self.entry = entry
        grams = absorption.totalGrams
        absorbed = absorption.observedGrams
        expected = entry.absorbedCarbs(at: absorption.observedDate.end, absorptionTime: entry.absorptionTime ?? CarbMath.defaultAbsorptionTime,
                                       delay: CarbMath.defaultEffectDelay, absorptionModel: PiecewiseLinearAbsorption())
        duration = absorption.estimatedDate.duration
        finish = absorption.estimatedDate.end
        isAbsorbing = absorption.isActive
    }

    /// A tenth either way counts as expected, as on the classic screen.
    private static let tolerance = 0.1

    var pace: Pace {
        let margin = grams * Self.tolerance
        if isAbsorbing {
            if expected < margin && absorbed < margin { return .tooEarly }
            if absorbed < expected - margin { return .slower }
            return absorbed > expected + margin ? .faster : .asExpected
        }
        if absorbed < grams - margin { return .lessThanEntered }
        if absorbed > grams + margin { return .moreThanEntered }
        let ratio = duration / enteredDuration
        if ratio > 1 + Self.tolerance { return .slower }
        return ratio < 1 - Self.tolerance ? .faster : .asExpected
    }
}

extension MealAbsorption {
    /// How it went in a line, or how it's going.
    var summary: String {
        if isAbsorbing {
            return String(format: NSLocalizedString("%1$@ absorbed so far, %2$@ expected", comment: "Favourite food insights: a meal still absorbing. (1: amount absorbed, e.g. 18 g; 2: amount expected by now, e.g. 27 g)"),
                          LoopFormat.grams(absorbed), LoopFormat.grams(expected))
        }
        return String(format: NSLocalizedString("%1$@ absorbed in %2$@, entered as %3$@", comment: "Carbs on board screen: a finished meal. (1: amount absorbed, e.g. 44 g; 2: how long it took, e.g. 2h 50m; 3: the absorption time entered, e.g. 3h)"),
               LoopFormat.grams(absorbed), LoopFormat.duration(duration), LoopFormat.duration(enteredDuration))
    }
}

extension MealAbsorption.Pace {
    var words: String {
        switch self {
        case .tooEarly: return NSLocalizedString("Too early to tell", comment: "Carbs on board screen: a meal eaten too recently to compare with what was expected")
        case .asExpected: return NSLocalizedString("As expected", comment: "Carbs on board screen: a meal is absorbing, or absorbed, at the expected speed")
        case .slower: return NSLocalizedString("Slower than expected", comment: "Carbs on board screen: a meal is absorbing, or absorbed, more slowly than expected")
        case .faster: return NSLocalizedString("Faster than expected", comment: "Carbs on board screen: a meal is absorbing, or absorbed, faster than expected")
        case .lessThanEntered: return NSLocalizedString("Less than entered", comment: "Carbs on board screen: Loop saw fewer carbs absorbed than were entered")
        case .moreThanEntered: return NSLocalizedString("More than entered", comment: "Carbs on board screen: Loop saw more carbs absorbed than were entered")
        }
    }
}

/// How fast glucose moved because of carbs, per five minutes: what Loop saw, and what it put down to logged carbs.
/// After the last reading only the second carries on, as what Loop expects next.
struct CarbEffects: Equatable {
    struct Interval: Equatable {
        let start: Date
        let end: Date
        /// mg/dL per five minutes.
        let change: Double
    }

    var observed: [Interval] = []
    var fromCarbs: [Interval] = []

    init() {}

    init(velocities: [LoopKit.GlucoseEffectVelocity], carbEffects: [LoopKit.GlucoseEffect], in window: DateInterval) {
        observed = velocities.filter { $0.endDate > window.start && $0.startDate < window.end }.map {
            Interval(start: max($0.startDate, window.start), end: $0.endDate, change: $0.quantity.doubleValue(for: .milligramsPerDeciliterPerSecond) * 300)
        }
        // The effects are running totals, so the change is from one to the next.
        fromCarbs = zip(carbEffects, carbEffects.dropFirst()).compactMap { previous, next in
            let duration = next.startDate.timeIntervalSince(previous.startDate)
            guard duration > 0, next.startDate > window.start, previous.startDate < window.end else { return nil }
            let change = next.quantity.doubleValue(for: .milligramsPerDeciliter) - previous.quantity.doubleValue(for: .milligramsPerDeciliter)
            return Interval(start: max(previous.startDate, window.start), end: min(next.startDate, window.end), change: change / duration * 300)
        }
    }
}

@MainActor
final class CarbsOnBoardModel: ObservableObject {
    /// Newest first.
    @Published private(set) var meals: [MealAbsorption] = []
    @Published private(set) var effects = CarbEffects()
    @Published private(set) var window = DateInterval(start: Date(), duration: 1)
    @Published private(set) var onBoard: LoopKit.CarbValue?
    @Published private(set) var total: LoopKit.CarbValue?
    @Published private(set) var allowsEditing: Bool
    @Published private(set) var loaded = false
    @Published private(set) var loadError: String?
    @Published private(set) var now = Date()
    @Published var deleteError: String?

    let provider: LoopHistoryProvider
    private let loopDataManager: LoopDataManager
    private let carbStore: CarbStore
    private var task: Task<Void, Never>?

    init(loopDataManager: LoopDataManager, carbStore: CarbStore, provider: LoopHistoryProvider) {
        self.loopDataManager = loopDataManager
        self.carbStore = carbStore
        self.provider = provider
        allowsEditing = provider.allowsCarbEditing
    }

    var absorbing: [MealAbsorption] { meals.filter(\.isAbsorbing) }

    /// Finished meals by day, newest first.
    var finished: [(day: Date, meals: [MealAbsorption])] {
        Dictionary(grouping: meals.filter { !$0.isAbsorbing }) { Calendar.current.startOfDay(for: $0.entry.startDate) }
            .sorted { $0.key > $1.key }
            .map { ($0.key, $0.value) }
    }

    func canEdit(_ meal: MealAbsorption) -> Bool { canDelete(meal) && meal.entry.isInEntryWindow() }
    func canDelete(_ meal: MealAbsorption) -> Bool { allowsEditing && meal.entry.createdByCurrentApp }

    func reload() {
        task?.cancel()
        allowsEditing = provider.allowsCarbEditing
        task = Task {
            let now = Date()
            let midnight = Calendar.current.startOfDay(for: now)
            let window = DateInterval(start: now.addingTimeInterval(-5 * 3600), end: now.addingTimeInterval(2 * 3600))
            // The same span as the classic screen: today, yesterday and anything that could still be absorbing.
            let start = min(midnight.addingTimeInterval(-24 * 3600), now.addingTimeInterval(-LoopCoreConstants.maximumCarbAbsorptionTimeInterval))
            do {
                let review = try await loopDataManager.fetchCarbAbsorptionReview(start: start, end: now.addingTimeInterval(LoopConstants.maxCarbEntryFutureTime))
                let total = try await carbStore.getTotalCarbs(since: midnight)
                guard !Task.isCancelled else { return }
                meals = review.carbStatuses.reversed().compactMap { status in
                    status.absorption.map { MealAbsorption(entry: status.entry, absorption: $0) }
                }
                effects = CarbEffects(velocities: review.effectsVelocities, carbEffects: review.carbEffects, in: window)
                self.total = total
                loadError = nil
            } catch {
                guard !Task.isCancelled else { return }
                loadError = error.localizedDescription
            }
            onBoard = loopDataManager.activeCarbs
            self.window = window
            self.now = now
            loaded = true
        }
    }

    func delete(_ meal: MealAbsorption) async {
        guard provider.allowsCarbEditing, meal.entry.createdByCurrentApp else { return }
        do {
            try await provider.delete(carb: meal.entry)
        } catch {
            deleteError = [error.localizedDescription, (error as? LocalizedError)?.recoverySuggestion].compactMap { $0 }.joined(separator: "\n")
        }
        reload()
    }
}

/// Are the carbs I ate absorbing the way Loop expected? Each meal says so in words over a bar of what has been
/// absorbed against what was due by now.
struct CarbsOnBoardScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var model: CarbsOnBoardModel
    @State private var editMode: EditMode = .inactive
    @State private var editing: EditRoute?
    @State private var showHelp = false

    private let canAdd: Bool
    private let addCarbs: () -> Void

    private struct EditRoute: Identifiable {
        let id = UUID()
        let entry: StoredCarbEntry
    }

    /// - Parameters:
    ///   - canAdd: false until onboarding is complete.
    ///   - addCarbs: opens the same Add carbs flow as the Now screen.
    init(loopDataManager: LoopDataManager, carbStore: CarbStore, provider: LoopHistoryProvider, canAdd: Bool, addCarbs: @escaping () -> Void) {
        _model = StateObject(wrappedValue: CarbsOnBoardModel(loopDataManager: loopDataManager, carbStore: carbStore, provider: provider))
        self.canAdd = canAdd
        self.addCarbs = addCarbs
    }

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }

    var body: some View {
        List {
            Section {
                onBoard
                if let error = model.loadError {
                    Text(String(format: NSLocalizedString("Couldn't load your carbs: %1$@", comment: "Carbs on board screen when its data can't be read. (1: system error description)"), error))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.criticalInk)
                    Button(NSLocalizedString("Retry", comment: "Button to try loading the Logbook again")) { model.reload() }
                }
                if model.loaded, model.loadError == nil, model.meals.isEmpty {
                    Text(NSLocalizedString("No carbs logged today or yesterday. Add them when you eat, and this shows how they absorb.", comment: "Carbs on board screen when there are no entries to show"))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.inkMuted)
                }
                rows(model.absorbing) { absorbingRow($0) }
            }
            if model.loaded, model.loadError == nil {
                Section { effectsCard }
            }
            ForEach(model.finished, id: \.day) { day, meals in
                Section {
                    rows(meals) { finishedRow($0) }
                } header: {
                    Text(dayTitle(day))
                }
            }
            if model.allowsEditing, !model.meals.isEmpty {
                Section {} footer: {
                    Text(NSLocalizedString("Tap an entry to change it, or swipe to delete it. After 12 hours it can only be deleted. Entries from other apps can't be changed here.", comment: "Foot of the carbs on board screen: which entries can be edited or deleted"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(P.surface)
        .environment(\.editMode, $editMode)
        .overlay { if !model.loaded { ProgressView() } }
        .navigationTitle(NSLocalizedString("Carbs on board", comment: "Title of the screen showing how logged carbs are absorbing"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.meals.contains(where: model.canDelete) {
                    EditButton().environment(\.editMode, $editMode)
                }
                Button(action: addCarbs) { Image(systemName: "plus") }
                    .disabled(!canAdd)
                    .accessibilityLabel(NSLocalizedString("Add carbs", comment: "Button on the Now screen that opens carb entry"))
            }
        }
        .refreshable { model.reload() }
        .onAppear { model.reload() }
        // Loop posts several of these in a burst, from its data queue.
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated).debounce(for: .seconds(0.5), scheduler: RunLoop.main)) { _ in model.reload() }
        .sheet(item: $editing) { route in
            CarbEntryEditor(entry: route.entry, provider: model.provider) {
                editing = nil
                model.reload()
            }
        }
        .sheet(isPresented: $showHelp) { CarbHelpSheet.carbEffects }
        .alert(NSLocalizedString("Couldn't delete", comment: "Alert title when deleting a Logbook entry fails"), isPresented: Binding(get: { model.deleteError != nil }, set: { if !$0 { model.deleteError = nil } })) {
            Button(NSLocalizedString("OK", comment: "Button to dismiss the Logbook delete error alert"), role: .cancel) {}
        } message: {
            Text(model.deleteError ?? "")
        }
    }

    // MARK: On board

    private var onBoard: some View {
        AdaptiveRow(spacing: LoopDesign.Space.s4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.onBoard.map { LoopFormat.grams($0.quantity.doubleValue(for: .gram)) } ?? "–")
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(P.carbsInk)
                onBoardTime
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            if let total = model.total {
                VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    Text(LoopFormat.grams(total.quantity.doubleValue(for: .gram)))
                        .font(LoopDesign.Typeface.statValueSmall)
                        .foregroundStyle(P.carbsInk)
                    Text(String(format: NSLocalizedString("eaten since %1$@", comment: "Carbs on board screen, under the day's total carbs. (1: time of the day's first entry)"), LoopFormat.time(total.startDate)))
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// When Loop worked the figure out, with a warning once that's too long ago to trust.
    @ViewBuilder
    private var onBoardTime: some View {
        if let date = model.onBoard?.startDate {
            let age = model.now.timeIntervalSince(date)
            HStack(spacing: LoopDesign.Space.s1) {
                if age > 15 * 60 {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(age > 30 * 60 ? P.criticalInk : P.statusWarning)
                        .accessibilityLabel(NSLocalizedString("Out of date", comment: "VoiceOver label of the warning beside a carbs on board figure Loop worked out over 15 minutes ago"))
                }
                Text(String(format: NSLocalizedString("on board at %1$@", comment: "Carbs on board screen, under the amount. (1: when Loop worked it out)"), LoopFormat.time(date)))
                    .foregroundStyle(age > 30 * 60 ? P.criticalInk : age > 15 * 60 ? P.ink : P.inkMuted)
            }
            .font(LoopDesign.Typeface.footnote)
        }
    }

    // MARK: Meals

    private func rows<Row: View>(_ meals: [MealAbsorption], @ViewBuilder row: @escaping (MealAbsorption) -> Row) -> some View {
        ForEach(meals) { meal in
            Group {
                if model.canEdit(meal) {
                    Button { editing = EditRoute(entry: meal.entry) } label: { row(meal).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityHint(NSLocalizedString("Opens the entry to change it", comment: "VoiceOver hint for a meal on the carbs on board screen"))
                } else {
                    row(meal)
                }
            }
            .deleteDisabled(!model.canDelete(meal))
        }
        .onDelete { offsets in
            let chosen = offsets.map { meals[$0] }
            Task {
                for meal in chosen { await model.delete(meal) }
                editMode = .inactive
            }
        }
    }

    private func absorbingRow(_ meal: MealAbsorption) -> some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            heading(meal, stands: meal.pace != .asExpected && meal.pace != .tooEarly)
            AbsorptionBar(grams: meal.grams, absorbed: meal.absorbed, expected: meal.expected)
            AdaptiveRow {
                Text(String(format: NSLocalizedString("%1$@ absorbed", comment: "Carbs on board screen: how much of a meal has been absorbed. (1: amount, e.g. 18 g)"), LoopFormat.grams(meal.absorbed)))
                    .foregroundStyle(P.carbsInk)
                    .fontWeight(.semibold)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Text(String(format: NSLocalizedString("%1$@ expected by now", comment: "Carbs on board screen: how much of a meal should have been absorbed by now, going by its absorption time. (1: amount, e.g. 27 g)"), LoopFormat.grams(meal.expected)))
                    .foregroundStyle(P.ink)
            }
            .font(LoopDesign.Typeface.subhead.monospacedDigit())
            Text(String(format: NSLocalizedString("Loop counts on the rest by %1$@", comment: "Carbs on board screen: when Loop estimates a meal will have finished absorbing. (1: time)"), LoopFormat.time(meal.finish)))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
        }
        .padding(.vertical, LoopDesign.Space.s1)
        .accessibilityElement(children: .combine)
    }

    private func finishedRow(_ meal: MealAbsorption) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            heading(meal, stands: meal.pace != .asExpected)
            Text(meal.summary)
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
        }
        .accessibilityElement(children: .combine)
    }

    /// The food, amount and time, with the verdict opposite: under them when there isn't room.
    private func heading(_ meal: MealAbsorption, stands: Bool) -> some View {
        let food = Group {
            if let name = name(of: meal.entry) {
                Text(name).font(LoopDesign.Typeface.body)
            }
            Text(LoopFormat.grams(meal.grams))
                .font(LoopDesign.Typeface.statValueSmall)
                .foregroundStyle(P.carbsInk)
            Text(LoopFormat.time(meal.entry.startDate))
                .font(LoopDesign.Typeface.subhead.monospacedDigit())
                .foregroundStyle(P.inkMuted)
        }
        let words = Text(meal.pace.words)
            .font(LoopDesign.Typeface.subhead.weight(stands ? .semibold : .regular))
            .foregroundStyle(stands ? P.ink : P.inkMuted)
        return HStack(spacing: LoopDesign.Space.s2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    food.fixedSize()
                    Spacer(minLength: LoopDesign.Space.s2)
                    words.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    FlowRow(spacing: 6) { food }
                    words.fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.canEdit(meal) {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(P.inkMuted)
                    .accessibilityHidden(true)
            }
        }
    }

    /// A favourite's name when it still exists, otherwise the food type it was saved with.
    private func name(of entry: StoredCarbEntry) -> String? {
        if let id = entry.favoriteFoodID, let food = UserDefaults.standard.favoriteFoods.first(where: { $0.id == id }) { return food.title }
        return entry.foodType.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return NSLocalizedString("Today", comment: "Day page title when showing today") }
        if Calendar.current.isDateInYesterday(day) { return NSLocalizedString("Yesterday", comment: "Carbs on board screen: heading over yesterday's meals") }
        return LoopFormat.weekdayDay(day)
    }

    // MARK: Glucose change

    private var effectsCard: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            CarbEffectsHeader { showHelp = true }
            CarbEffectsChart(effects: model.effects, window: model.window, now: model.now, unit: unit)
        }
        .padding(.vertical, LoopDesign.Space.s1)
    }
}

// MARK: - Absorption bar

/// A meal's carbs as a track: what has been absorbed filled in, with a mark where it should be by now. Falling short
/// leaves a pale stretch up to the mark.
struct AbsorptionBar: View {
    let grams: Double
    let absorbed: Double
    let expected: Double

    private func share(_ value: Double) -> Double { grams > 0 ? min(max(value / grams, 0), 1) : 0 }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(P.surfaceSunken)
                Rectangle().fill(P.carbs.opacity(0.35)).frame(width: width * share(expected))
                Rectangle().fill(P.carbs).frame(width: width * share(absorbed))
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                if expected > 0 {
                    Capsule()
                        .fill(P.ink)
                        .frame(width: 3, height: 22)
                        .padding(.leading, min(max(width * share(expected) - 1.5, 0), width - 3))
                }
            }
        }
        .frame(height: 12)
        .padding(.vertical, 5)
        .accessibilityHidden(true)
    }
}

// MARK: - Glucose change chart

struct CarbEffectsHeader: View {
    let showHelp: () -> Void

    var body: some View {
        HStack(spacing: LoopDesign.Space.s1) {
            Text(NSLocalizedString("Glucose change from carbs", comment: "Title of the chart of how fast carbs are moving glucose"))
                .font(LoopDesign.Typeface.headline)
                .foregroundStyle(P.ink)
                .accessibilityAddTraits(.isHeader)
            Button(action: showHelp) {
                Image(systemName: "info.circle")
                    .font(LoopDesign.Typeface.subhead.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(P.accentInk)
            .accessibilityLabel(NSLocalizedString("Glucose Change Chart", comment: "Title of the help sheet explaining the chart of glucose change from carbs"))
            Spacer(minLength: 0)
        }
        .frame(minHeight: 24)
    }
}

struct CarbEffectsChart: View {
    let effects: CarbEffects
    let window: DateInterval
    var now = Date()
    let unit: GlucoseUnitStyle

    @State private var selection: Date?

    private static var observedLabel: String { NSLocalizedString("Observed", comment: "Chart legend: glucose change Loop saw that insulin doesn't explain") }
    private static var carbsLabel: String { NSLocalizedString("From logged carbs", comment: "Chart legend: glucose change Loop puts down to the carbs that were logged") }

    private var hours: [Date] {
        guard var hour = Calendar.current.dateInterval(of: .hour, for: window.start)?.end else { return [] }
        var marks: [Date] = []
        while hour < window.end {
            if Calendar.current.component(.hour, from: hour) % 2 == 0 { marks.append(hour) }
            hour.addTimeInterval(3600)
        }
        return marks
    }

    private var domain: ClosedRange<Double> {
        let values = (effects.observed + effects.fromCarbs).map { unit.value($0.change) }
        let least = unit.value(9)
        return min(values.min() ?? 0, 0)...max((values.max() ?? 0) * 1.1, least)
    }

    /// The line as a staircase, so each step covers the five minutes it stands for.
    private var steps: [(date: Date, change: Double)] {
        effects.fromCarbs.flatMap { [($0.start, $0.change), ($0.end, $0.change)] }
    }

    var body: some View {
        if effects.observed.isEmpty && effects.fromCarbs.allSatisfy({ $0.change == 0 }) {
            ChartPlaceholder(message: NSLocalizedString("No readings to compare yet", comment: "In place of the chart of glucose change from carbs when there are no glucose readings in its window"))
        } else {
            chart
            ChartLegend(items: [LegendItem(swatch: .solid(P.carbs), label: Self.observedLabel), LegendItem(swatch: .dash(P.ink), label: Self.carbsLabel)])
            Text(NSLocalizedString("Where the bars rise past the line, something other than your logged carbs is raising glucose.", comment: "Under the chart of glucose change from carbs: how to read it"))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chart: some View {
        Chart {
            ForEach(Array(effects.observed.enumerated()), id: \.offset) { _, interval in
                RectangleMark(xStart: .value("Start", interval.start), xEnd: .value("End", interval.end),
                              yStart: .value("Zero", 0), yEnd: .value("Observed", unit.value(interval.change)))
                    .foregroundStyle(P.carbs.opacity(0.75))
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                LineMark(x: .value("Time", step.date), y: .value("From carbs", unit.value(step.change)), series: .value("Series", "carbs"))
                    .foregroundStyle(P.ink)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            RuleMark(y: .value("Zero", 0))
                .foregroundStyle(P.inkMuted)
                .lineStyle(StrokeStyle(lineWidth: 1))
            if window.contains(now) {
                RuleMark(x: .value("Now", now))
                    .foregroundStyle(P.inkMuted)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
            if let selection {
                RuleMark(x: .value("Selected", selection)).foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: 150)
        .chartXScale(domain: window.start...window.end)
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: hours) { value in
                AxisGridLine().foregroundStyle(P.grid)
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -24) {
                    if let date = value.as(Date.self) { Text(DayAxis.hourLabel(date)).frame(width: 48) }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel {
                    if let change = value.as(Double.self) { Text(change.formatted(.number.precision(.fractionLength(0...2)))) }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxisLabel(position: .top, alignment: .leading) {
            Text(String(format: NSLocalizedString("%1$@ every 5 min", comment: "Axis title of the chart of glucose change from carbs. (1: glucose unit)"), unit.unitName))
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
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
    }

    private func change(_ intervals: [CarbEffects.Interval], at date: Date) -> String? {
        intervals.last { $0.start <= date && date <= $0.end }.map { "\(LoopFormat.signed(unit.value($0.change), decimals: unit.isMmol ? 2 : 1)) \(unit.unitName)" }
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        if let value = change(effects.observed, at: date) { rows.append(.init(label: Self.observedLabel, value: value, color: P.carbsInk)) }
        if let value = change(effects.fromCarbs, at: date) { rows.append(.init(label: Self.carbsLabel, value: value, color: P.ink)) }
        return rows
    }

    private var summary: String {
        let latest = effects.observed.last.flatMap { change(effects.observed, at: $0.end) }
        return [NSLocalizedString("Glucose change from carbs", comment: "Title of the chart of how fast carbs are moving glucose"), latest.map { "\(Self.observedLabel) \($0)" }]
            .compactMap { $0 }.joined(separator: ". ")
    }
}
