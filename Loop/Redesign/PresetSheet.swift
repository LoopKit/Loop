//
//  PresetSheet.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import Charts
import LoopAlgorithm
import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

/// One preset: what starting it will do and until when, or, once it is on, how it is going and how to end it.
/// PresetControl, which the classic sheet also uses, decides what can be done.
struct PresetSheet: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    let preset: SelectablePreset
    let roundBasalRate: ((Double) -> Double)?
    let glucoseStore: GlucoseStoreProtocol
    /// Nil where the preset can't be edited, which leaves the button out.
    var didTapEdit: (() -> Void)?

    @State private var contentHeight: CGFloat = 0
    @State private var actionHeight: CGFloat = 0
    /// Starting a preset changes what this sheet is for, so it keeps what it showed while it slides away.
    @State private var isClosing = false

    private var control: PresetControl {
        PresetControl(preset: preset, activeOverride: temporaryPresetsManager.activeOverride, settings: settingsManager.settings)
    }

    private var operation: PresetControl.Operation? { isClosing ? .start : control.operation }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                    header
                    switch operation {
                    case .start:
                        // "Until 11:52" has to keep up while the sheet is open.
                        TimelineView(.everyMinute) { _ in plan(now: Date()) }
                    case .end:
                        if let override = temporaryPresetsManager.activeOverride {
                            let actions = RunningPresetActions(override: override) { dismiss() }.id(override.syncIdentifier)
                            RunningPresetHeadline(override: override)
                            if typeSize.isAccessibilitySize { actions }
                            LoopCard {
                                RunningPreset(override: override, roundBasalRate: roundBasalRate, glucoseStore: glucoseStore)
                            }
                            if !typeSize.isAccessibilitySize { actions }
                        }
                    case nil:
                        Text(NSLocalizedString("This preset has ended.", comment: "On a preset's sheet when a one-off preset ended while the sheet was open"))
                            .font(LoopDesign.Typeface.body)
                            .foregroundStyle(P.ink)
                    }
                }
                .padding(LoopDesign.Space.s4)
                .padding(.top, LoopDesign.Space.s2)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            if operation == .start {
                Button(NSLocalizedString("Start preset", comment: "Button on a preset's sheet that turns the preset on")) {
                    isClosing = true
                    temporaryPresetsManager.startPreset(preset)
                    dismiss()
                }
                .buttonStyle(.loopAction())
                .disabled(isClosing || control.startBlocker != nil)
                .accessibilityIdentifier("button_startPreset")
                .padding(.horizontal, LoopDesign.Space.s4)
                .padding(.vertical, LoopDesign.Space.s2)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionHeight = $0 }
            }
        }
        .background(P.surface.ignoresSafeArea())
        .sheetDetent(height: contentHeight + (operation == .start ? actionHeight : 0))
    }

    private var header: some View {
        HStack(spacing: LoopDesign.Space.s3) {
            PresetIcon(symbol: preset.icon)
            Text(preset.name)
                .font(.title2.bold())
                .foregroundStyle(P.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if operation == .start, let didTapEdit {
                Button(action: didTapEdit) {
                    Text(NSLocalizedString("Edit", comment: "Button on a preset's sheet that opens the preset for editing"))
                        .font(LoopDesign.Typeface.subhead.weight(.semibold))
                        .foregroundStyle(P.accentInk)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("Edit preset", comment: "VoiceOver label for the button that opens a preset for editing"))
                .accessibilityIdentifier("button_EditPreset")
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(P.ink)
                    .frame(width: 30, height: 30)
                    .background(P.surfaceSunken, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NSLocalizedString("Close", comment: "Button that closes a preset's sheet"))
            .accessibilityIdentifier("button_close")
        }
    }

    // MARK: Before it starts

    private func plan(now: Date) -> some View {
        let unit = GlucoseUnitStyle(unit: displayGlucosePreference.unit)
        let override = preset.createOverride(beginningAt: now)
        let end = PresetEnd(override)
        let effect = PresetEffect(override, usualTarget: settingsManager.scheduledCorrectionRange, guardrail: settingsManager.correctionRangeGuardrailForPreset(preset))
        return VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
            LoopCard {
                VStack(alignment: .leading, spacing: 2) {
                    Text(end.title(isOn: false, now: now))
                        .font(LoopDesign.Typeface.statValue)
                        .foregroundStyle(P.ink)
                    Text(end.detail(startDate: now, isOn: false, now: now))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.inkMuted)
                }
                .accessibilityElement(children: .combine)
                PresetLanes(effect: effect, scale: PresetScale([effect]), unit: unit)
                    .padding(.vertical, LoopDesign.Space.s1)
                if let plan = effect.plan(unit: unit) {
                    Text(plan)
                        .font(LoopDesign.Typeface.body)
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let footnote = startFootnote(now: now) {
                    Text(footnote)
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
            }
            if preset.veryHighInsulinNeeds {
                HighInsulinNotice(operation: .start)
            }
            if let blocker = control.startBlocker, !isClosing {
                PresetNotice(text: reason(blocker))
            }
        }
    }

    private func startFootnote(now: Date) -> String? {
        let recommended: String? = if case .activity(let activity) = preset, !activity.isModifiedFromDefault {
            NSLocalizedString("These are the recommended starting values.", comment: "On a preset's sheet when an activity preset still has its built-in settings")
        } else {
            nil
        }
        let reminder = preset.nextScheduledStartAfter(now).map {
            String(format: NSLocalizedString("Loop reminds you to start it: %1$@.", comment: "On a preset's sheet when the preset has a reminder set. (1: day and time, e.g. Tue 18:00)"), PresetEnd.clock($0, now: now))
        }
        let lines = [recommended, reminder].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    private func reason(_ blocker: PresetControl.StartBlocker) -> String {
        switch blocker {
        case .anotherPresetIsOn:
            return String(format: NSLocalizedString("%1$@ is on. End it before you start this one.", comment: "On a preset's sheet when it can't be started because another preset is running. (1: name of the running preset)"), temporaryPresetsManager.activePreset?.name ?? "")
        case .closedLoopIsOff:
            return String(format: NSLocalizedString("%1$@ needs closed loop, which is off.", comment: "On the pre-meal preset's sheet when it can't be started in open loop. (1: preset name)"), preset.name)
        }
    }
}

// MARK: - A preset that is on

/// When the preset that is on ends, and how long that is.
struct RunningPresetHeadline: View {
    let override: TemporaryScheduleOverride

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let end = PresetEnd(override), now = Date()
            VStack(alignment: .leading, spacing: 2) {
                Text(end.title(isOn: true, now: now))
                    .font(LoopDesign.Typeface.statValue)
                    .foregroundStyle(P.ink)
                Text(end.detail(startDate: override.startDate, isOn: true, now: now))
                    .font(LoopDesign.Typeface.subhead.monospacedDigit())
                    .foregroundStyle(P.inkMuted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("text_PresetActionSheetActiveOn")
        }
    }
}

/// How the preset that is on is going: glucose since it started against what Loop is aiming for, and what it changes.
struct RunningPreset: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager

    let override: TemporaryScheduleOverride
    let roundBasalRate: ((Double) -> Double)?
    let glucoseStore: GlucoseStoreProtocol

    @State private var now = Date()
    @State private var readings: [GlucosePoint] = []

    var body: some View {
        let unit = GlucoseUnitStyle(unit: displayGlucosePreference.unit)
        let window = PresetRunChart.window(whileOn: override, now: now)
        let effect = PresetEffect(override, usualTarget: settingsManager.scheduledCorrectionRange, guardrail: settingsManager.correctionRangeGuardrailForPreset(override.createPreset()))
        VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
            PresetRunChart(readings: readings, run: override, window: window,
                           targetBands: PresetRunChart.targetBands(for: override, schedule: settingsManager.therapySettings.glucoseTargetRangeSchedule, in: window),
                           unit: unit, now: now, height: 150)
            PresetLanes(effect: effect, scale: PresetScale([effect]), unit: unit, isCaptioned: true)
            if effect.changesInsulin {
                PresetImpactRow(impact: PresetControl.impact(insulinNeedsScaleFactor: effect.insulin, therapySettings: settingsManager.therapySettings, roundBasalRate: roundBasalRate))
            }
            if override.veryHighInsulinNeeds {
                HighInsulinNotice(operation: .end)
            }
        }
        .task(id: override.syncIdentifier) {
            while !Task.isCancelled {
                now = Date()
                let start = PresetRunChart.window(whileOn: override, now: now).start
                if let samples = try? await glucoseStore.getGlucoseSamples(start: start, end: now) {
                    readings = PresetRunChart.points(samples)
                }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }
}

/// Changing when the running preset ends, or ending it.
struct RunningPresetActions: View {
    @Environment(\.settingsManager) private var settingsManager
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager

    let override: TemporaryScheduleOverride
    /// On the Presets screen nothing was tapped first to get here, so ending asks once more.
    var confirmsEnding = false
    var didEnd: () -> Void = {}

    @State private var isConfirmingEnd = false
    @State private var isChangingEnd = false

    private var canChangeEndTime: Bool {
        PresetControl(preset: override.createPreset(), activeOverride: temporaryPresetsManager.activeOverride, settings: settingsManager.settings).canChangeEndTime
    }

    var body: some View {
        if isChangingEnd {
            PresetEndTimeEditor(override: override, canSave: { canChangeEndTime && temporaryPresetsManager.isRunning(override) }) { isChangingEnd = false }
        } else {
            AdaptiveRow(spacing: LoopDesign.Space.s2) {
                if canChangeEndTime {
                    Button(NSLocalizedString("Change end time", comment: "Button that changes when the running preset ends")) { isChangingEnd = true }
                        .buttonStyle(.loopAction(.quiet))
                        .accessibilityIdentifier("button_adjustPresetDuration")
                }
                Button(NSLocalizedString("End preset", comment: "Button that ends the running preset")) {
                    if confirmsEnding { isConfirmingEnd = true } else { endPreset() }
                }
                .buttonStyle(.loopAction(.destructive))
                .accessibilityIdentifier("button_endPreset")
                .confirmationDialog(String(format: NSLocalizedString("End %1$@ now?", comment: "Title of the question before the running preset is ended. (1: preset name)"), override.createPreset().name),
                                    isPresented: $isConfirmingEnd, titleVisibility: .visible) {
                    Button(NSLocalizedString("End preset", comment: "Button that ends the running preset"), role: .destructive, action: endPreset)
                } message: {
                    Text(NSLocalizedString("Loop goes back to your usual insulin and target.", comment: "Under the question before the running preset is ended"))
                }
            }
        }
    }

    private func endPreset() {
        // Another preset, started by Siri say, can have replaced the one this was asked about.
        guard temporaryPresetsManager.isRunning(override) else { return }
        temporaryPresetsManager.clearOverride()
        didEnd()
    }
}

extension TemporaryPresetsManager {
    /// Whether this very run of a preset is the one that is on.
    func isRunning(_ override: TemporaryScheduleOverride) -> Bool {
        activeOverride?.syncIdentifier == override.syncIdentifier
    }
}

/// The numbers Loop works with while the preset is on, which are what change a bolus recommendation.
private struct PresetImpactRow: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference

    let impact: TherapySettings.InsulinMultiplierImpact

    var body: some View {
        AdaptiveRow(spacing: LoopDesign.Space.s2) {
            item(NSLocalizedString("Basal", comment: "Label of the basal rate while a preset is on"),
                 impact.basalRate.map { LoopFormat.rate($0.doubleValue(for: .internationalUnitsPerHour)) })
            item(NSLocalizedString("Carb ratio", comment: "Label of the carb ratio while a preset is on"),
                 impact.carbRatio.flatMap { QuantityFormatter(for: .gramsPerUnit).string(from: $0) })
            item(NSLocalizedString("Sensitivity", comment: "Label of the insulin sensitivity while a preset is on"),
                 impact.isf.flatMap { QuantityFormatter(for: displayGlucosePreference.unitRate).string(from: $0) })
        }
    }

    @ViewBuilder
    private func item(_ label: String, _ value: String?) -> some View {
        if let value {
            VStack(alignment: .leading, spacing: 0) {
                Text(label).foregroundStyle(P.inkMuted)
                Text(value).foregroundStyle(P.ink)
                    .monospacedDigit()
                    .minimumScaleFactor(0.8)
            }
            .font(LoopDesign.Typeface.footnote)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

/// A new time for the running preset to end, in place of its buttons.
private struct PresetEndTimeEditor: View {
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager

    let override: TemporaryScheduleOverride
    /// Asked at the tap, since the preset can have ended or been replaced while this was open.
    let canSave: () -> Bool
    let close: () -> Void

    @State private var original: Date
    @State private var selection: Date
    /// Redraws the button when the time on it has passed.
    @State private var redraws = 0

    init(override: TemporaryScheduleOverride, canSave: @escaping () -> Bool, close: @escaping () -> Void) {
        self.override = override
        self.canSave = canSave
        self.close = close
        // A preset with no end starts an hour from now, and any time is then a change.
        let start = override.duration.isFinite ? override.scheduledEndDate : Date().addingTimeInterval(.hours(1))
        _original = State(initialValue: start)
        _selection = State(initialValue: start)
    }

    private var isUnchanged: Bool { override.duration.isFinite && selection == original }

    var body: some View {
        // Kept up to date, because a time that has just passed means the same time tomorrow.
        TimelineView(.everyMinute) { _ in
            let _ = redraws
            let now = Date()
            let newEnd = isUnchanged ? original : PresetEnd.nextTime(like: selection, after: now)
            VStack(spacing: LoopDesign.Space.s2) {
                DatePicker(NSLocalizedString("New end time", comment: "VoiceOver label for the wheel that sets when the running preset ends"), selection: $selection, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, maxHeight: 150)
                    .clipped()
                AdaptiveRow(spacing: LoopDesign.Space.s2) {
                    Button(NSLocalizedString("Cancel", comment: "Button that leaves the running preset's end time as it was"), action: close)
                        .buttonStyle(.loopAction(.quiet))
                    Button {
                        guard canSave() else { return close() }
                        // If the time has passed since it was drawn, it would mean tomorrow, which has to be seen first.
                        guard newEnd > Date() else { redraws += 1; return }
                        temporaryPresetsManager.updateActivePresetDuration(newEndDate: newEnd)
                        close()
                    } label: {
                        VStack(spacing: 0) {
                            Text(String(format: NSLocalizedString("End at %1$@", comment: "Button that saves a new end time for the running preset. (1: time, with the day if it isn't today)"), PresetEnd.clock(newEnd, now: now)))
                            Text(String(format: NSLocalizedString("in %1$@", comment: "Under the new end time for the running preset. (1: duration, e.g. 1h 30m)"), LoopFormat.duration(newEnd.timeIntervalSince(now))))
                                .font(LoopDesign.Typeface.footnote)
                        }
                    }
                    .buttonStyle(.loopAction())
                    .disabled(isUnchanged)
                    .accessibilityIdentifier("button_Save")
                }
            }
        }
    }
}

// MARK: - Notices

/// Loop raises the target by itself for a preset that raises insulin this much.
private struct HighInsulinNotice: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.appName) private var appName

    let operation: PresetControl.Operation

    var body: some View {
        PresetNotice(text: PresetControl.highInsulinNeedsWarning(for: operation, appName: appName, limit: displayGlucosePreference.format(TemporaryScheduleOverride.highInsulinNeedsMitigationCorrectionRangeLimit)))
    }
}

struct PresetNotice: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s2) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(P.statusWarning)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(LoopDesign.Typeface.subhead)
        .padding(LoopDesign.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(P.statusWarning.opacity(0.16), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

enum PresetGrey {
    /// For a tile or a line on a card in a sheet. In the dark, `surfaceSunken` and `grid` are the colour of that card.
    static let quiet = LoopDesign.Palette.inkMuted.opacity(0.2)
    /// What is usual, behind a preset's own colour.
    static let usual = Color(uiColor: .systemGray2)
}

/// A preset's own symbol, without its tint: in this interface a green icon would mean carbs.
struct PresetIcon: View {
    let symbol: PresetSymbol?
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 30

    var body: some View {
        PresetSymbolView(symbol.flatMap { $0.isEmpty ? nil : PresetSymbol(symbolType: $0.symbolType, value: $0.value) } ?? .systemImage("slider.horizontal.3"), iconSize: 15)
            .frame(width: size, height: size)
            .background(PresetGrey.quiet, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - When it ends

/// When a preset stops, in words.
enum PresetEnd: Equatable {
    case at(Date)
    case whenTurnedOff
    /// Pre-meal stops when carbs are added, and by itself if none are.
    case carbs(latest: Date)

    init(_ override: TemporaryScheduleOverride) {
        if override.context == .preMeal {
            self = .carbs(latest: override.scheduledEndDate)
        } else if override.duration.isInfinite {
            self = .whenTurnedOff
        } else {
            self = .at(override.scheduledEndDate)
        }
    }

    func title(isOn: Bool, now: Date) -> String {
        switch self {
        case .at(let date):
            return String(format: isOn
                          ? NSLocalizedString("On until %1$@", comment: "When the running preset ends. (1: time, with the day if it isn't today)")
                          : NSLocalizedString("Until %1$@", comment: "When a preset will end if it is started now. (1: time, with the day if it isn't today)"), Self.clock(date, now: now))
        case .whenTurnedOff:
            return isOn
                ? NSLocalizedString("On until you end it", comment: "When the running preset ends, if it has no end time")
                : NSLocalizedString("Until you end it", comment: "When a preset will end if it is started now and has no end time")
        case .carbs:
            return isOn
                ? NSLocalizedString("On until you add carbs", comment: "When the running pre-meal preset ends")
                : NSLocalizedString("Until you add carbs", comment: "When the pre-meal preset will end if it is started now")
        }
    }

    func detail(startDate: Date, isOn: Bool, now: Date) -> String {
        switch self {
        case .at(let date):
            let length = LoopFormat.duration(max(0, date.timeIntervalSince(now)))
            return String(format: isOn
                          ? NSLocalizedString("%1$@ left", comment: "How long the running preset has to go. (1: duration, e.g. 48m)")
                          : NSLocalizedString("%1$@ from now", comment: "How long a preset will last if it is started now. (1: duration, e.g. 1h 30m)"), length)
        case .whenTurnedOff:
            return isOn
                ? String(format: NSLocalizedString("On for %1$@ so far", comment: "How long a preset with no end time has been running. (1: duration, e.g. 3h 10m)"), LoopFormat.duration(max(0, now.timeIntervalSince(startDate))))
                : NSLocalizedString("Loop reminds you after 24 hours", comment: "On a preset's sheet when the preset has no end time")
        case .carbs(let latest):
            return String(format: NSLocalizedString("or %1$@ at the latest", comment: "Follows 'Until you add carbs': the pre-meal preset also ends by itself. (1: time)"), Self.clock(latest, now: now))
        }
    }

    /// A time, with its day when that isn't today.
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        calendar.isDate(date, inSameDayAs: now) ? LoopFormat.time(date) : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    /// The next time the clock shows the same hour and minute, because the wheel that sets it has no day on it.
    static func nextTime(like date: Date, after now: Date, calendar: Calendar = .current) -> Date {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime) ?? now.addingTimeInterval(.days(1))
    }
}

// MARK: - What it changes

/// What a preset changes, against what is usual. Glucose is in mg/dL.
struct PresetEffect {
    enum Warning {
        case caution
        case critical
    }

    /// A fraction of the usual insulin, so 1 is no change.
    let insulin: Double
    /// What Loop aims for while it is on. For a preset that raises insulin a lot, that can be higher than its own range.
    let target: ClosedRange<Double>?
    let usualTarget: ClosedRange<Double>?
    let insulinWarning: Warning?
    let lowerWarning: Warning?
    let upperWarning: Warning?

    init(_ override: TemporaryScheduleOverride, usualTarget: ClosedRange<LoopQuantity>?, guardrail: Guardrail<LoopQuantity>) {
        let range = override.settings.targetRange
        insulin = override.settings.effectiveInsulinNeedsScaleFactor
        target = (usualTarget.map { override.effectiveCorrectionRangeDuring(scheduledRange: $0) } ?? range)?.mgdl
        self.usualTarget = usualTarget?.mgdl
        insulinWarning = Warning(Guardrail.presetInsulinNeeds.classification(for: LoopQuantity(unit: .percent, doubleValue: insulin * 100)))
        // The range the person chose is what gets a warning, even where Loop raises it.
        lowerWarning = range.flatMap { Warning(guardrail.classification(for: $0.lowerBound)) }
        upperWarning = range.flatMap { Warning(guardrail.classification(for: $0.upperBound)) }
    }

    var changesInsulin: Bool { abs(insulin - 1) > 0.004 }

    var changesTarget: Bool {
        guard let target, let usualTarget else { return target != nil }
        return abs(target.lowerBound - usualTarget.lowerBound) > 0.5 || abs(target.upperBound - usualTarget.upperBound) > 0.5
    }

    var hasWarning: Bool { insulinWarning != nil || lowerWarning != nil || upperWarning != nil }

    var insulinText: String { insulin.formatted(.percent.precision(.fractionLength(0))) }

    static func text(_ range: ClosedRange<Double>, _ unit: GlucoseUnitStyle) -> String {
        let lower = unit.format(range.lowerBound), upper = unit.format(range.upperBound)
        return lower == upper ? lower : lower + "–" + upper
    }

    /// What Loop will do once the preset is started. Nil before there is a correction range to compare with.
    func plan(unit: GlucoseUnitStyle) -> String? {
        guard let target, let usualTarget else { return nil }
        // Word joiners and a no-break space, so a range never splits across two lines.
        func unbroken(_ range: ClosedRange<Double>) -> String { Self.text(range, unit).replacingOccurrences(of: "–", with: "\u{2060}–\u{2060}") }
        let aim = unbroken(target) + "\u{00a0}" + unit.unitName
        let usual = unbroken(usualTarget)
        switch (changesInsulin, changesTarget) {
        case (true, true):
            return String(format: NSLocalizedString("Loop will plan for %1$@ of your usual insulin and aim for %2$@ instead of %3$@.", comment: "What a preset will do once started. (1: percentage; 2: target range with unit; 3: usual target range)"), insulinText, aim, usual)
        case (true, false):
            return String(format: NSLocalizedString("Loop will plan for %1$@ of your usual insulin. Your target stays the same.", comment: "What a preset that changes only insulin will do once started. (1: percentage)"), insulinText)
        case (false, true):
            return String(format: NSLocalizedString("Loop will aim for %1$@ instead of %2$@. Your insulin settings stay the same.", comment: "What a preset that changes only the target will do once started. (1: target range with unit; 2: usual target range)"), aim, usual)
        case (false, false):
            return NSLocalizedString("Your insulin and target stay as they usually are.", comment: "What a preset does when its settings are the same as the person's usual ones")
        }
    }

    /// For VoiceOver, where a row of the list is only numbers and bars.
    func spoken(unit: GlucoseUnitStyle) -> String {
        var parts = [String(format: NSLocalizedString("%1$@ of your usual insulin", comment: "VoiceOver: how much insulin a preset plans for. (1: percentage)"), insulinText)]
        if let target {
            parts.append(String(format: NSLocalizedString("target %1$@ %2$@", comment: "VoiceOver: what a preset aims for. (1: glucose range; 2: glucose unit)"), Self.text(target, unit), unit.unitName))
        }
        if hasWarning {
            parts.append(NSLocalizedString("outside the recommended range", comment: "VoiceOver: one of a preset's settings has a warning"))
        }
        return parts.joined(separator: ", ")
    }
}

extension PresetEffect.Warning {
    init?(_ classification: SafetyClassification) {
        guard case .outsideRecommendedRange(let threshold) = classification else { return nil }
        self = threshold.severity > .default ? .critical : .caution
    }

    var color: Color { self == .critical ? P.criticalInk : P.statusWarning }
}

private extension ClosedRange where Bound == LoopQuantity {
    var mgdl: ClosedRange<Double> {
        lowerBound.doubleValue(for: .milligramsPerDeciliter)...upperBound.doubleValue(for: .milligramsPerDeciliter)
    }
}

/// One scale for every preset on screen, so their bars can be compared with each other.
struct PresetScale: Equatable {
    /// The fraction of usual insulin at the far end of the lane.
    let insulinTop: Double
    /// Glucose across the lane, in mg/dL.
    let glucose: ClosedRange<Double>

    init(_ effects: [PresetEffect]) {
        insulinTop = max(1, effects.map(\.insulin).max() ?? 1)
        let ranges = effects.flatMap { [$0.target, $0.usualTarget] }.compactMap { $0 }
        glucose = min(72, (ranges.map(\.lowerBound).min() ?? 72) - 6)...max(180, (ranges.map(\.upperBound).max() ?? 180) + 6)
    }

    func insulin(_ value: Double) -> ClosedRange<Double> { 0...min(max(value, 0) / insulinTop, 1) }

    func target(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
        func position(_ mgdl: Double) -> Double { (mgdl - glucose.lowerBound) / (glucose.upperBound - glucose.lowerBound) }
        return position(range.lowerBound)...position(range.upperBound)
    }
}

/// A preset's insulin and target drawn against the usual ones: grey is usual, colour is the preset.
struct PresetLanes: View {
    let effect: PresetEffect
    let scale: PresetScale
    let unit: GlucoseUnitStyle
    /// Names the numbers, for a preset shown on its own. In the list one key does it for every row.
    var isCaptioned = false

    var body: some View {
        AdaptiveRow(spacing: LoopDesign.Space.s6) {
            lane(caption: NSLocalizedString("of your usual insulin", comment: "Under a percentage on a preset's sheet, e.g. 22% of your usual insulin"),
                 usual: scale.insulin(1), preset: scale.insulin(effect.insulin), color: P.insulin) {
                number(effect.insulinText, warning: effect.insulinWarning, color: effect.changesInsulin ? P.insulinInk : P.inkMuted)
            }
            lane(caption: targetCaption, showsScale: true,
                 usual: effect.usualTarget.map(scale.target), preset: effect.target.map(scale.target), color: P.glucose) {
                if let target = effect.target {
                    let color = effect.changesTarget ? P.ink : P.inkMuted
                    let lower = unit.format(target.lowerBound), upper = unit.format(target.upperBound)
                    HStack(spacing: 0) {
                        if lower != upper || effect.upperWarning == nil {
                            number(lower, warning: effect.lowerWarning, color: color)
                        }
                        if lower != upper {
                            Text("–").foregroundStyle(color)
                        }
                        if lower != upper || effect.upperWarning != nil {
                            number(upper, warning: effect.upperWarning, color: color)
                        }
                    }
                } else {
                    Text("–").foregroundStyle(P.inkMuted)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effect.spoken(unit: unit))
    }

    private var targetCaption: String {
        guard effect.changesTarget, let usual = effect.usualTarget else {
            return String(format: NSLocalizedString("%1$@, your usual target", comment: "Under a target range on a preset's sheet when the preset doesn't change it. (1: glucose unit)"), unit.unitName)
        }
        return String(format: NSLocalizedString("%1$@, usually %2$@", comment: "Under a target range on a preset's sheet. (1: glucose unit; 2: usual target range)"), unit.unitName, PresetEffect.text(usual, unit))
    }

    private func number(_ text: String, warning: PresetEffect.Warning?, color: Color) -> some View {
        HStack(spacing: 2) {
            if let warning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(warning.color)
            }
            Text(text).foregroundStyle(color)
        }
    }

    /// Insulin starts from nothing, so its bars need no scale behind them. A target is a place on one.
    private func lane(caption: String, showsScale: Bool = false, usual: ClosedRange<Double>?, preset: ClosedRange<Double>?, color: Color, @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s1) {
            value()
                .font(LoopDesign.Typeface.statValueSmall)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    if showsScale { Capsule().fill(PresetGrey.quiet).frame(height: 2) }
                    if let usual { bar(usual, color: PresetGrey.usual, height: 14, in: geometry.size.width) }
                    if let preset { bar(preset, color: color, height: 6, in: geometry.size.width) }
                }
            }
            .frame(height: 14)
            if isCaptioned {
                Text(caption)
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func bar(_ range: ClosedRange<Double>, color: Color, height: CGFloat, in width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(color)
            .frame(width: max(6, (range.upperBound - range.lowerBound) * width), height: height)
            .padding(.leading, min(range.lowerBound * width, width - 6))
    }
}

// MARK: - Chart

/// Glucose from just before a preset started, over what Loop was aiming for. The target steps when the preset starts
/// and ends, so the chart also shows when it is on.
struct PresetRunChart: View {
    let readings: [GlucosePoint]
    let run: TemporaryScheduleOverride
    let window: DateInterval
    let targetBands: [TargetBand]
    let unit: GlucoseUnitStyle
    var now = Date()
    var height: CGFloat = 180

    @State private var selection: Date?

    /// Before the start, so the chart shows where glucose was coming from.
    static let lead: TimeInterval = .minutes(30)

    static func points(_ samples: [StoredGlucoseSample]) -> [GlucosePoint] {
        samples.map { GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter), userEntered: $0.wasUserEntered) }
    }

    /// While a preset is on: from just before it started, or the last six hours of a long one, to its end.
    static func window(whileOn run: TemporaryScheduleOverride, now: Date) -> DateInterval {
        let start = max(run.startDate.addingTimeInterval(-lead), now.addingTimeInterval(.hours(-6)))
        let end = run.duration.isFinite ? run.scheduledEndDate.addingTimeInterval(.minutes(10)) : now.addingTimeInterval(.hours(1))
        return DateInterval(start: start, end: max(now, min(end, now.addingTimeInterval(.hours(6)))))
    }

    /// The schedule's targets, with the preset's own while it was on.
    static func targetBands(for run: TemporaryScheduleOverride, schedule: GlucoseRangeSchedule?, in window: DateInterval) -> [TargetBand] {
        guard let schedule else { return [] }
        let edges = [window.start, min(max(run.startDate, window.start), window.end), min(max(run.actualEndDate, window.start), window.end), window.end]
        return zip(edges, edges.dropFirst()).enumerated().flatMap { index, edge -> [TargetBand] in
            guard edge.1 > edge.0 else { return [] }
            return schedule.quantityBetween(start: edge.0, end: edge.1).compactMap { piece in
                let start = max(piece.startDate, edge.0), end = min(piece.endDate, edge.1)
                guard end > start else { return nil }
                let range = index == 1 ? run.effectiveCorrectionRangeDuring(scheduledRange: piece.value) : piece.value
                return TargetBand(start: start, end: end, range: range.mgdl)
            }
        }
    }

    private var shown: [GlucosePoint] { readings.filter { window.contains($0.date) } }

    private var domain: ClosedRange<Double> {
        let highest = (shown.map(\.mgdl) + targetBands.map(\.range.upperBound)).max() ?? 180
        return unit.dayDomain.lowerBound...unit.value(max(highest + 18, 216))
    }

    private func clamp(_ mgdl: Double) -> Double {
        min(max(unit.value(mgdl), domain.lowerBound), domain.upperBound)
    }

    /// The start, the end and now, leaving out any that would print over a more important one.
    private var marks: [Date] {
        let wanted = [now, run.actualEndDate, run.startDate, window.end].filter { window.contains($0) }
        return wanted.reduce(into: []) { kept, date in
            if kept.allSatisfy({ abs($0.timeIntervalSince(date)) > window.duration * 0.16 }) { kept.append(date) }
        }
    }

    private func label(_ date: Date) -> String {
        if date == now { return NSLocalizedString("now", comment: "Prediction chart x-axis label marking the current time") }
        return window.duration > .hours(24) ? date.formatted(.dateTime.weekday(.abbreviated).hour()) : LoopFormat.time(date)
    }

    var body: some View {
        Chart {
            ForEach(Array(targetBands.enumerated()), id: \.offset) { _, band in
                RectangleMark(xStart: .value("Start", band.start), xEnd: .value("End", band.end),
                              yStart: .value("Low", clamp(band.range.lowerBound)), yEnd: .value("High", clamp(band.range.upperBound)))
                    .foregroundStyle(P.targetBand)
            }
            ForEach([run.startDate, run.actualEndDate].filter { $0 > window.start && $0 < window.end }, id: \.self) { edge in
                RuleMark(x: .value("Preset", edge))
                    .foregroundStyle(P.inkMuted)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, point in
                PointMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)))
                    .symbolSize(window.duration > .hours(5) ? 10 : 18)
                    .foregroundStyle(P.glucose)
                    .annotation(position: .topLeading, spacing: 2) {
                        if point == shown.last, window.contains(now) {
                            Text(unit.format(point.mgdl))
                                .font(.system(.footnote, design: .rounded).weight(.bold).monospacedDigit())
                                .foregroundStyle(P.ink)
                        }
                    }
            }
            if window.contains(now) {
                RuleMark(x: .value("Now", now))
                    .foregroundStyle(P.inkMuted)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
            if let selection {
                RuleMark(x: .value("Selected", selection))
                    .foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: height)
        .chartXScale(domain: window.start...window.end, range: .plotDimension(startPadding: 0, endPadding: 20))
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: marks) { value in
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -28) {
                    if let date = value.as(Date.self) { Text(label(date)).frame(width: 56) }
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
        .chartOverlay { proxy in
            ScrubOverlay(proxy: proxy, selection: $selection, clampTo: window)
        }
        .overlay {
            if shown.isEmpty {
                Text(NSLocalizedString("No CGM readings", comment: "On a preset's chart when there are no glucose readings in that time"))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
            }
        }
        .overlay(alignment: .top) {
            if let selection {
                ScrubCallout(rows: scrubRows(at: selection)).allowsHitTesting(false)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        if let value = nearest(shown.map { ($0.date, $0.mgdl) }, to: date, within: .minutes(10)) {
            rows.append(.init(label: nil, value: "\(unit.format(value)) \(unit.unitName)", color: P.glucoseInk))
        }
        return rows
    }

    private var accessibilitySummary: String {
        guard let first = shown.first, let last = shown.last else {
            return NSLocalizedString("No CGM readings", comment: "On a preset's chart when there are no glucose readings in that time")
        }
        return String(format: NSLocalizedString("Glucose from %1$@ at %2$@ to %3$@ %4$@ at %5$@", comment: "VoiceOver summary of a preset's chart. (1: first glucose; 2: its time; 3: last glucose; 4: glucose unit; 5: its time)"),
                      unit.format(first.mgdl), LoopFormat.time(first.date), unit.format(last.mgdl), unit.unitName, LoopFormat.time(last.date))
    }
}
