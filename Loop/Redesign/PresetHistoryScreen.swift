//
//  PresetHistoryScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import Charts
import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

/// What glucose did the last times each preset was used.
///
/// Each preset gets one chart with its uses laid over each other from the moment they started, so a pattern, or a
/// one-off, shows at once. The rows under it say how each use went and open it.
struct PresetHistoryScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager

    private let glucoseStore: GlucoseStoreProtocol
    private let viewModel: PresetsPerformanceHistoryViewModel

    @State private var readings: [GlucosePoint] = []
    @State private var now = Date()
    @State private var loadError: String?

    init(
        temporaryPresetsManager: TemporaryPresetsManager,
        glucoseStore: GlucoseStoreProtocol,
        carbStore: CarbStoreProtocol,
        doseStore: DoseStoreProtocol,
        automationHistory: @escaping () -> [AutomationHistoryEntry]
    ) {
        self.glucoseStore = glucoseStore
        viewModel = PresetsPerformanceHistoryViewModel(
            temporaryPresetsManager: temporaryPresetsManager,
            glucoseStore: glucoseStore,
            carbStore: carbStore,
            doseStore: doseStore,
            automationHistory: automationHistory
        )
    }

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }

    var body: some View {
        let groups = PresetUses.grouped(temporaryPresetsManager.presetHistory.recentRuns(at: now))
        List {
            if let loadError {
                Text(String(format: NSLocalizedString("Couldn't read your glucose: %1$@", comment: "On the preset history screen when readings can't be loaded. (1: system error description)"), loadError))
                    .foregroundStyle(P.criticalInk)
            }
            ForEach(groups) { group in
                section(group)
            }
            if !groups.isEmpty {
                Section {
                } footer: {
                    Text(NSLocalizedString("Loop keeps the last 7 days.", comment: "Footer of the preset history screen"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(P.surface)
        .overlay {
            if groups.isEmpty { empty }
        }
        .navigationTitle(NSLocalizedString("What happened last time", comment: "Title of the preset history screen"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private var empty: some View {
        VStack(spacing: LoopDesign.Space.s2) {
            Text(NSLocalizedString("No presets used in the last 7 days", comment: "On the preset history screen when there is nothing to show"))
                .font(LoopDesign.Typeface.headline)
                .foregroundStyle(P.ink)
            Text(NSLocalizedString("Start one and it shows here straight away, with what your glucose does while it's on and for 6 hours after.", comment: "On the preset history screen when there is nothing to show: when something will appear"))
                .font(LoopDesign.Typeface.subhead)
                .foregroundStyle(P.inkMuted)
        }
        .multilineTextAlignment(.center)
        .padding(LoopDesign.Space.s8)
    }

    private func section(_ group: PresetUses) -> some View {
        Section {
            PresetUsesChart(group: group, readings: readings, target: target(of: group), unit: unit, now: now)
                .padding(.vertical, LoopDesign.Space.s1)
            ForEach(group.runs, id: \.syncIdentifier) { run in
                NavigationLink {
                    PresetRunScreen(run: run, viewModel: viewModel, readings: readings)
                } label: {
                    row(run)
                }
            }
        } header: {
            HStack(spacing: LoopDesign.Space.s3) {
                PresetIcon(symbol: group.preset.icon)
                Text(group.preset.name)
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(P.ink)
                Spacer(minLength: 0)
                Text(group.runs.count == 1
                     ? NSLocalizedString("Used once", comment: "On the preset history screen: how often a preset was used in the last 7 days")
                     : String(format: NSLocalizedString("Used %1$@ times", comment: "On the preset history screen: how often a preset was used in the last 7 days. (1: number, 2 or more)"), LoopFormat.number(Double(group.runs.count), decimals: 0)))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
            }
            .textCase(nil)
            .padding(.horizontal, -LoopDesign.Space.s1)
        }
    }

    private func target(of group: PresetUses) -> ClosedRange<Double>? {
        group.runs.first.flatMap {
            PresetEffect($0, usualTarget: settingsManager.scheduledCorrectionRange, guardrail: settingsManager.correctionRangeGuardrailForPreset(group.preset)).target
        }
    }

    private func row(_ run: TemporaryScheduleOverride) -> some View {
        let outcome = PresetOutcome(readings: readings, over: run.interval(until: now))
        return VStack(alignment: .leading, spacing: 2) {
            Text(run.isActive(at: now)
                 ? PresetEnd(run).title(isOn: true, now: now)
                 : PresetsPerformanceHistoryViewModel.dateRange(from: run.startDate, to: run.actualEndDate))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
            HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s2) {
                if let outcome {
                    LegendSwatch(swatch: .solid(TimeInRangeView.color(outcome.band)))
                    Text(outcome.title(unit: unit))
                } else {
                    Text(NSLocalizedString("No CGM readings", comment: "On a preset's chart when there are no glucose readings in that time"))
                }
            }
            .font(LoopDesign.Typeface.body)
            .foregroundStyle(P.ink)
            if let outcome {
                Text(outcome.change(unit: unit))
                    .font(LoopDesign.Typeface.footnote.monospacedDigit())
                    .foregroundStyle(P.inkMuted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        now = Date()
        do {
            readings = PresetRunChart.points(try await glucoseStore.getGlucoseSamples(start: now.addingTimeInterval(.days(-8)), end: now))
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}

// MARK: - Uses of a preset

/// Every recent use of one preset, newest first.
struct PresetUses: Identifiable {
    let preset: SelectablePreset
    let runs: [TemporaryScheduleOverride]

    var id: String { runs.first?.presetId ?? preset.id }

    /// In the order the presets were last used. `runs` are newest first.
    static func grouped(_ runs: [TemporaryScheduleOverride]) -> [PresetUses] {
        let byPreset = Dictionary(grouping: runs, by: \.presetId)
        return byPreset.values
            .map { PresetUses(preset: $0[0].createPreset(), runs: $0) }
            .sorted { $0.runs[0].startDate > $1.runs[0].startDate }
    }

    /// How far past the start to draw: the longest use, then as long again after it, for what the preset left behind.
    func span(until now: Date) -> TimeInterval {
        let longest = min(runs.map { $0.interval(until: now).duration }.max() ?? 0, .hours(18))
        return longest + min(max(longest, .hours(2)), .hours(6))
    }
}

extension TemporaryScheduleOverride {
    /// When the preset was on, up to now if it still is.
    func interval(until now: Date) -> DateInterval {
        DateInterval(start: startDate, end: max(startDate, min(actualEndDate, now)))
    }

    /// The preset as if it had just ended, so a summary of one that is still on doesn't count time that hasn't happened.
    func cutOff(at now: Date) -> TemporaryScheduleOverride {
        guard isActive(at: now) else { return self }
        var run = self
        run.actualEnd = .early(now)
        return run
    }
}

/// What glucose did over one use of a preset, in mg/dL.
struct PresetOutcome: Equatable {
    let first: Double
    let last: Double
    let lowest: Double
    let highest: Double

    init?(readings: [GlucosePoint], over interval: DateInterval) {
        let points = readings.filter { interval.contains($0.date) }.sorted { $0.date < $1.date }
        guard let first = points.first, let last = points.last else { return nil }
        self.first = first.mgdl
        self.last = last.mgdl
        lowest = points.map(\.mgdl).min() ?? first.mgdl
        highest = points.map(\.mgdl).max() ?? first.mgdl
    }

    private typealias Band = LoopHistoryMath.RangeBand
    private var wentLow: Bool { [.low, .veryLow].contains(Band.band(for: lowest)) }
    private var wentHigh: Bool { [.high, .veryHigh].contains(Band.band(for: highest)) }

    /// The band furthest from where glucose should be. A low matters more than a high.
    var band: LoopHistoryMath.RangeBand { wentLow ? Band.band(for: lowest) : Band.band(for: highest) }

    func title(unit: GlucoseUnitStyle) -> String {
        switch (wentLow, wentHigh) {
        case (false, false):
            return NSLocalizedString("Stayed in range", comment: "What glucose did while a preset was on")
        case (true, false):
            return String(format: NSLocalizedString("Went as low as %1$@", comment: "What glucose did while a preset was on. (1: lowest glucose)"), unit.format(lowest))
        case (false, true):
            return String(format: NSLocalizedString("Was as high as %1$@", comment: "What glucose did while a preset was on. (1: highest glucose)"), unit.format(highest))
        case (true, true):
            return String(format: NSLocalizedString("Was as low as %1$@ and as high as %2$@", comment: "What glucose did while a preset was on. (1: lowest glucose; 2: highest glucose)"), unit.format(lowest), unit.format(highest))
        }
    }

    func change(unit: GlucoseUnitStyle) -> String {
        String(format: NSLocalizedString("From %1$@ to %2$@ %3$@", comment: "Glucose at the start and end of a preset. (1: first reading; 2: last reading; 3: glucose unit)"), unit.format(first), unit.format(last), unit.unitName)
    }
}

/// A preset's uses on top of each other, counted from when each one started. The latest is the strong line.
private struct PresetUsesChart: View {
    let group: PresetUses
    let readings: [GlucosePoint]
    let target: ClosedRange<Double>?
    let unit: GlucoseUnitStyle
    let now: Date

    private struct Point: Identifiable {
        let id: String
        let line: String
        let hours: Double
        let value: Double
        let isLatest: Bool
    }

    private static let earlierOpacity = 0.4

    private var span: TimeInterval { group.span(until: now) }
    private var latestHours: Double { (group.runs.first?.interval(until: now).duration ?? 0) / 3600 }

    private var points: [Point] {
        // The latest is drawn last, over the others.
        group.runs.enumerated().reversed().flatMap { index, run -> [Point] in
            let window = DateInterval(start: run.startDate.addingTimeInterval(-PresetRunChart.lead), duration: PresetRunChart.lead + span)
            var piece = 0
            var previous: Date?
            return readings.filter { window.contains($0.date) }.sorted { $0.date < $1.date }.map { reading in
                // A gap in the readings is a gap in the line.
                if let previous, reading.date.timeIntervalSince(previous) > .minutes(20) { piece += 1 }
                previous = reading.date
                return Point(id: "\(index) \(reading.date.timeIntervalSinceReferenceDate)", line: "\(index) \(piece)",
                             hours: reading.date.timeIntervalSince(run.startDate) / 3600, value: clamp(reading.mgdl), isLatest: index == 0)
            }
        }
    }

    private var domain: ClosedRange<Double> {
        let windows = group.runs.map { DateInterval(start: $0.startDate.addingTimeInterval(-PresetRunChart.lead), duration: PresetRunChart.lead + span) }
        let highest = readings.filter { reading in windows.contains { $0.contains(reading.date) } }.map(\.mgdl).max() ?? 180
        return unit.dayDomain.lowerBound...unit.value(max(highest + 18, 216))
    }

    private func clamp(_ mgdl: Double) -> Double {
        min(max(unit.value(mgdl), unit.dayDomain.lowerBound), unit.value(600))
    }

    private var hourMarks: [Double] {
        let hours = span / 3600
        let step = hours <= 5 ? 1.0 : hours <= 12 ? 2.0 : 6.0
        return Array(stride(from: 0, through: hours, by: step))
    }

    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            if points.isEmpty {
                ChartPlaceholder(message: NSLocalizedString("No CGM readings", comment: "On a preset's chart when there are no glucose readings in that time"))
            } else {
                chart(points)
                if group.runs.count > 1 {
                    ChartLegend(items: [
                        LegendItem(swatch: .solid(P.glucose), label: NSLocalizedString("Latest", comment: "Key on the preset history screen: the most recent use of a preset")),
                        LegendItem(swatch: .solid(P.glucose.opacity(Self.earlierOpacity)), label: NSLocalizedString("Earlier", comment: "Key on the preset history screen: earlier uses of a preset")),
                    ])
                }
            }
        }
    }

    private func chart(_ points: [Point]) -> some View {
        Chart {
            if let target, latestHours > 0 {
                RectangleMark(xStart: .value("Start", 0), xEnd: .value("End", latestHours),
                              yStart: .value("Low", clamp(target.lowerBound)), yEnd: .value("High", clamp(target.upperBound)))
                    .foregroundStyle(P.targetBand)
            }
            ForEach([0, latestHours], id: \.self) { edge in
                RuleMark(x: .value("Preset", edge))
                    .foregroundStyle(P.inkMuted)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(points) { point in
                LineMark(x: .value("Hours", point.hours), y: .value("Glucose", point.value), series: .value("Use", point.line))
                    .foregroundStyle(P.glucose.opacity(point.isLatest ? 1 : Self.earlierOpacity))
                    .lineStyle(StrokeStyle(lineWidth: point.isLatest ? 3 : 2, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(height: 140)
        .chartXScale(domain: -PresetRunChart.lead / 3600...span / 3600, range: .plotDimension(startPadding: 0, endPadding: 16))
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: hourMarks) { value in
                AxisValueLabel(horizontalSpacing: -24) {
                    if let hours = value.as(Double.self) {
                        Text(hours == 0
                             ? NSLocalizedString("start", comment: "On the preset history chart's time axis: when the preset was started")
                             : "+" + LoopFormat.duration(.hours(hours)))
                            .frame(width: 48)
                    }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: unit.dayTicks.filter { domain.contains($0) }) { _ in
                AxisGridLine().foregroundStyle(PresetGrey.quiet)
                AxisValueLabel().font(LoopDesign.Typeface.caption).foregroundStyle(P.inkMuted)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        // The rows under the chart say the same in words.
        .accessibilityHidden(true)
    }
}

// MARK: - One use

/// One use of a preset: what glucose did while it was on, or up to six hours after.
private struct PresetRunScreen: View {
    private enum Period: Hashable {
        case during
        case sixHoursAfter
    }

    private enum LoadState {
        case loading
        case failed
        case loaded(PresetsPerformanceHistoryViewModel.PerformanceData)
    }

    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager

    let run: TemporaryScheduleOverride
    let viewModel: PresetsPerformanceHistoryViewModel
    let readings: [GlucosePoint]

    @State private var period = Period.during
    @State private var during = LoadState.loading
    @State private var after = LoadState.loading
    @State private var now = Date()

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }
    private var preset: SelectablePreset { run.createPreset() }
    private var isAvailable: Bool { period == .during || run.ended6HoursAgo }

    private var interval: DateInterval {
        let on = run.interval(until: now)
        return period == .during ? on : DateInterval(start: on.start, duration: on.duration + .hours(6))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                if case .loaded(let data) = during, data.minimalData {
                    Label("This summary is based on a preset with less than 30 minutes of CGM readings.", systemImage: "info.circle")
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.inkMuted)
                }
                Picker(NSLocalizedString("Period", comment: "VoiceOver label for the choice between a preset and the 6 hours after it"), selection: $period) {
                    Text(NSLocalizedString("While it was on", comment: "On a preset's history: show only the time the preset was on")).tag(Period.during)
                    Text(NSLocalizedString("With 6 hours after", comment: "On a preset's history: show the time the preset was on and the 6 hours after it")).tag(Period.sixHoursAfter)
                }
                .pickerStyle(.segmented)
                glucoseCard
                if isAvailable, case .loaded(let data) = period == .during ? during : after {
                    StatGridView(tiles: tiles(data))
                }
                LoopCard {
                    CardHeader(title: NSLocalizedString("What it changed", comment: "Title of the card with a past preset's settings"))
                    let effect = PresetEffect(run, usualTarget: settingsManager.scheduledCorrectionRange, guardrail: settingsManager.correctionRangeGuardrailForPreset(preset))
                    PresetLanes(effect: effect, scale: PresetScale([effect]), unit: unit, isCaptioned: true)
                }
            }
            .padding(LoopDesign.Space.s4)
        }
        .background(P.surface)
        .navigationTitle(preset.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            now = Date()
            // One that is still on is summed up to now.
            let past = run.cutOff(at: now)
            during = await load(past, add6Hours: false)
            after = await load(past, add6Hours: true)
        }
    }

    private func load(_ run: TemporaryScheduleOverride, add6Hours: Bool) async -> LoadState {
        guard let data = try? await viewModel.fetchData(from: run, add6Hours: add6Hours) else { return .failed }
        return .loaded(data)
    }

    @ViewBuilder
    private var glucoseCard: some View {
        LoopCard {
            if !isAvailable {
                let ready = run.isActive(at: now) ? nil : run.actualEndDate.addingTimeInterval(.hours(6))
                ChartPlaceholder(message: ready.map { String(format: NSLocalizedString("You can see this at %1$@, 6 hours after the preset ended.", comment: "On a preset's history before the 6 hours after it have passed. (1: time, with the day if it isn't today)"), PresetEnd.clock($0, now: now)) }
                                 ?? NSLocalizedString("You can see this summary 6 hours after the preset ends.", comment: "On a preset's history while the preset is still on"))
            } else {
                Text(PresetsPerformanceHistoryViewModel.dateRange(from: interval.start, to: interval.end))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
                if let outcome = PresetOutcome(readings: readings, over: interval) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(outcome.title(unit: unit))
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(P.ink)
                        Text(outcome.change(unit: unit))
                            .font(LoopDesign.Typeface.subhead.monospacedDigit())
                            .foregroundStyle(P.inkMuted)
                    }
                    .accessibilityElement(children: .combine)
                }
                let window = DateInterval(start: interval.start.addingTimeInterval(-PresetRunChart.lead), end: max(interval.end, interval.start.addingTimeInterval(.minutes(15))))
                PresetRunChart(readings: readings, run: run, window: window,
                               targetBands: PresetRunChart.targetBands(for: run, schedule: settingsManager.therapySettings.glucoseTargetRangeSchedule, in: window),
                               unit: unit, now: now)
                switch period == .during ? during : after {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case .failed:
                    Text(NSLocalizedString("Couldn't work out the rest. Go back and open it again.", comment: "On a preset's history when its insulin, carbs and time in range can't be read"))
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.criticalInk)
                case .loaded(let data):
                    if !data.allGlucoseValues.isEmpty {
                        PresetTimeInRange(fractions: data.bands, unit: unit)
                    }
                }
            }
        }
    }

    private func tiles(_ data: PresetsPerformanceHistoryViewModel.PerformanceData) -> [StatTile] {
        [
            StatTile(label: NSLocalizedString("Average glucose", comment: "Tile on a preset's history"),
                     value: data.averageGlucose.map { unit.format($0.doubleValue(for: .milligramsPerDeciliter)) } ?? "–", unit: unit.unitName, detail: nil),
            StatTile(label: NSLocalizedString("Time in automation", comment: "Tile on a preset's history: the share of the time Loop was automating insulin"),
                     value: data.timeInAutomation.formatted(.percent.precision(.fractionLength(0))), unit: nil, detail: nil),
            StatTile(label: NSLocalizedString("Bolus", comment: "Tile on a preset's history: all the bolus insulin in that time"),
                     value: LoopFormat.number(data.totalBolus.doubleValue(for: .internationalUnit), decimals: 2), unit: NSLocalizedString("U", comment: "Abbreviation for insulin units, after the amount on the bolus screen"), detail: nil, valueColor: P.insulinInk),
            StatTile(label: NSLocalizedString("Carbs", comment: "Tile on a preset's history: all the carbs in that time"),
                     value: LoopFormat.number(data.totalCarbs.doubleValue(for: .gram), decimals: 0), unit: LoopUnit.gram.localizedShortUnitString, detail: nil, valueColor: P.carbsInk),
        ]
    }
}

extension PresetsPerformanceHistoryViewModel.PerformanceData {
    /// The shares of time the classic screen shows, under the redesign's names for the same bands.
    var bands: [LoopHistoryMath.RangeBand: Double] {
        let shares = timeInRange
        return [.veryHigh: shares[.veryHigh] ?? 0, .high: shares[.high] ?? 0, .inRange: shares[.normal] ?? 0, .low: shares[.low] ?? 0, .veryLow: shares[.veryLow] ?? 0]
    }
}

/// Time in range over one preset: a bar from low to high, and a line for each band glucose was in.
private struct PresetTimeInRange: View {
    let fractions: [LoopHistoryMath.RangeBand: Double]
    let unit: GlucoseUnitStyle

    private var bands: [LoopHistoryMath.RangeBand] {
        LoopHistoryMath.RangeBand.allCases.reversed().filter { (fractions[$0] ?? 0) > 0 }
    }

    var body: some View {
        let percentages = LoopHistoryMath.roundedPercentages(fractions)
        VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            GeometryReader { geometry in
                let width = geometry.size.width - CGFloat(bands.count - 1)
                HStack(spacing: 1) {
                    ForEach(bands) { band in
                        Rectangle().fill(TimeInRangeView.color(band)).frame(width: max(3, width * (fractions[band] ?? 0)))
                    }
                }
                .frame(width: geometry.size.width, alignment: .leading)
                .clipShape(Capsule())
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            ForEach(bands) { band in
                HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s2) {
                    LegendSwatch(swatch: .solid(TimeInRangeView.color(band)))
                    Text(band.localizedName)
                        .foregroundStyle(P.ink)
                    Text(band.localizedThresholds(unit))
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                    Spacer(minLength: 0)
                    Text(percentages[band] == 0 ? "<" + 0.01.formatted(.percent) : (Double(percentages[band] ?? 0) / 100).formatted(.percent.precision(.fractionLength(0))))
                        .font(LoopDesign.Typeface.statValueSmall)
                        .foregroundStyle(P.ink)
                }
                .font(LoopDesign.Typeface.subhead)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
