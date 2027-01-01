//
//  SettingsPages.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import Charts
import LoopKit
import LoopKitUI

private typealias P = LoopDesign.Palette

/// For the settings pages both interfaces share: the redesign's version of a colour, title or size while it is on,
/// and the page's own otherwise.
func inRedesign<Value>(_ redesign: Value, classic: Value) -> Value {
    LoopInterfacePreference.useRedesign ? redesign : classic
}

// MARK: - Rows

/// A line under a settings row's title saying what state the thing is in.
struct SettingsNote: Equatable {
    var text: String
    var severity: DeviceNotice.Severity = .info
    var symbol = "exclamationmark.triangle.fill"
}

/// The one row of every settings list: a symbol, a title, and a note or value only when it says something the title
/// doesn't.
struct SettingsRow: View {
    let symbol: String
    let title: String
    var titleColor = P.ink
    var notes: [SettingsNote] = []
    var value: String? = nil
    /// For a row that opens a sheet or another app, which SwiftUI gives no chevron.
    var showsChevron = false
    var warningIdentifier = ""

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: LoopDesign.Space.s3) {
            RowSymbol(systemName: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(titleColor)
                if typeSize.isAccessibilitySize { valueText }
                ForEach(notes, id: \.text) { note in
                    SettingsNoteText(note: note, warningIdentifier: warningIdentifier)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if !typeSize.isAccessibilitySize { valueText }
            if showsChevron {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var valueText: some View {
        if let value {
            Text(value)
                .foregroundStyle(P.inkMuted)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }
    }
}

/// A note's words, led by a coloured symbol when it is a warning.
struct SettingsNoteText: View {
    let note: SettingsNote
    var font = LoopDesign.Typeface.footnote
    var infoColor = P.inkMuted
    var warningIdentifier = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s1) {
            if note.severity > .info {
                Image(systemName: note.symbol)
                    .foregroundStyle(note.severity == .critical ? P.statusCritical : P.statusWarning)
                    .accessibilityIdentifier(warningIdentifier)
                    .accessibilityHidden(warningIdentifier.isEmpty)
            }
            Text(note.text)
                .foregroundStyle(note.severity == .critical ? P.criticalInk : note.severity == .warning ? P.ink : infoColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(font)
    }
}

/// A switch with the same start as every other settings row.
struct SettingsToggle: View {
    let symbol: String
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { SettingsRow(symbol: symbol, title: title) }
    }
}

/// A caution or warning in a card of its own. It opens with the word, as LoopKit's `Callout` does.
struct SettingsCallout: View {
    let severity: DeviceNotice.Severity
    var title: String? = nil
    var message: String? = nil

    private var heading: String {
        let word = severity == .critical
            ? NSLocalizedString("Warning", comment: "First word of a warning in settings")
            : NSLocalizedString("Caution", comment: "First word of a caution in settings")
        guard let title else { return word }
        return String(format: NSLocalizedString("%1$@: %2$@", comment: "A warning or caution in settings (1: the word Warning or Caution, 2: what it says)"), word, title)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(severity == .critical ? P.statusCritical : P.statusWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: LoopDesign.Space.s1) {
                Text(heading)
                    .font(LoopDesign.Typeface.headline)
                if let message {
                    Text(message)
                        .font(LoopDesign.Typeface.subhead)
                }
            }
            .foregroundStyle(P.ink)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, LoopDesign.Space.s1)
        .listRowBackground((severity == .critical ? P.statusCritical : P.statusWarning).opacity(0.16))
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// One style for every section header on the pages both interfaces share. Classic headers keep their own.
    @ViewBuilder
    func settingsHeader() -> some View {
        if LoopInterfacePreference.useRedesign {
            font(LoopDesign.Typeface.headline)
                .foregroundStyle(P.ink)
                .textCase(nil)
        } else {
            self
        }
    }

    /// The space between groups on a settings page while the redesign is on.
    @ViewBuilder
    func settingsSpacing() -> some View {
        if LoopInterfacePreference.useRedesign {
            listSectionSpacing(LoopDesign.Space.s6)
        } else {
            self
        }
    }

    /// A page opened from a settings row: the same spacing, with its title in the bar.
    @ViewBuilder
    func settingsPage() -> some View {
        if LoopInterfacePreference.useRedesign {
            settingsSpacing().navigationBarTitleDisplayMode(.inline)
        } else {
            self
        }
    }

    /// A button that acts on a settings page: the house button, filling its own row, or the look it has in classic.
    @ViewBuilder
    func settingsAction<Classic: View>(_ role: LoopActionButtonStyle.Role, classic: (Self) -> Classic) -> some View {
        if LoopInterfacePreference.useRedesign {
            buttonStyle(.loopAction(role))
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        } else {
            classic(self)
        }
    }
}

// MARK: - Current Setup

extension GlucoseBand {
    /// The colour Trends gives the same band.
    var trendsColor: Color {
        switch self {
        case .veryLow: return TimeInRangeView.color(.veryLow)
        case .low: return TimeInRangeView.color(.low)
        case .target: return TimeInRangeView.color(.inRange)
        case .high: return TimeInRangeView.color(.high)
        case .veryHigh: return TimeInRangeView.color(.veryHigh)
        }
    }
}

/// Median glucose by time of day before and since a setup change, drawn as Trends draws the daily pattern.
struct SetupPatternChart: View {
    let before: [AGPBand]
    let after: [AGPBand]
    let unit: GlucoseUnitStyle

    /// Time in range is counted from 70 to 180 mg/dL, so that is the band behind the lines.
    private static let range = 70.0...180.0
    private static let hourTicks = [0, 6, 12, 18, 24]

    private func v(_ mgdl: Double) -> Double {
        min(max(unit.value(mgdl), unit.agpDomain.lowerBound), unit.agpDomain.upperBound)
    }

    private static func label(hour: Int) -> String {
        DayAxis.hourLabel(Calendar.current.date(bySettingHour: hour % 24, minute: 0, second: 0, of: Date())!)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            chart
                .frame(height: 180)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(NSLocalizedString("Median glucose by time of day, before and since the change", comment: "Accessibility label for the setup comparison chart"))
            ChartLegend(items: legend)
        }
    }

    private var legend: [LegendItem] {
        var items = [
            LegendItem(swatch: .solid(P.glucose), label: NSLocalizedString("Since Change", comment: "Title of the time in range bar for the period since the setup change")),
            LegendItem(swatch: .solid(P.agpInner), label: NSLocalizedString("25–75%", comment: "Trends Daily pattern legend: band between the 25th and 75th percentiles of glucose")),
        ]
        if !before.isEmpty {
            items.insert(LegendItem(swatch: .dash(P.inkMuted), label: NSLocalizedString("Before", comment: "Title of the time in range bar for the period before the setup change")), at: 0)
        }
        return items
    }

    private var chart: some View {
        Chart {
            RectangleMark(xStart: .value("Start", 0.0), xEnd: .value("End", 24.0),
                          yStart: .value("Low", v(Self.range.lowerBound)), yEnd: .value("High", v(Self.range.upperBound)))
                .foregroundStyle(P.targetBand)
            ForEach(after, id: \.timeOfDay) { band in
                AreaMark(x: .value("Time", band.timeOfDay / 3600), yStart: .value("25%", v(band.p25)), yEnd: .value("75%", v(band.p75)), series: .value("Line", "band"))
                    .foregroundStyle(P.agpInner)
                    .interpolationMethod(.monotone)
            }
            ForEach(before, id: \.timeOfDay) { band in
                LineMark(x: .value("Time", band.timeOfDay / 3600), y: .value("Median", v(band.p50)), series: .value("Line", "before"))
                    .foregroundStyle(P.inkMuted)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    .interpolationMethod(.monotone)
            }
            ForEach(after, id: \.timeOfDay) { band in
                LineMark(x: .value("Time", band.timeOfDay / 3600), y: .value("Median", v(band.p50)), series: .value("Line", "since"))
                    .foregroundStyle(P.glucose)
                    .lineStyle(StrokeStyle(lineWidth: 2.5))
                    .interpolationMethod(.monotone)
            }
        }
        .chartXScale(domain: 0...24)
        .chartYScale(domain: unit.agpDomain)
        .chartXAxis {
            AxisMarks(values: Self.hourTicks) { value in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel {
                    if let hour = value.as(Int.self) { Text(Self.label(hour: hour)) }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: unit.agpTicks) { _ in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel().font(LoopDesign.Typeface.caption).foregroundStyle(P.inkMuted)
            }
        }
    }
}
