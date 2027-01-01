//
//  NowStatusCards.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKit
import LoopKitUI

private typealias P = LoopDesign.Palette

// MARK: - What Now shows

/// The one thing Loop's status row has to say, which Now shows as a card or a notice. StatusTableViewController
/// decides which applies, in the order the classic row uses, and sends it here as it happens.
enum NowStatus: Equatable {
    enum BolusPhase {
        case starting, running, stopping, stopped
    }

    case bolus(BolusPhase, BolusProgress?)
    case suspended(since: Date?, resuming: Bool)
    case setupIncomplete
    case noRecentGlucose

    var bolusProgress: BolusProgress? {
        if case .bolus(_, let progress) = self { return progress }
        return nil
    }
}

/// How much of a bolus has gone in.
struct BolusProgress: Equatable {
    /// Nil when the pump can't say yet.
    let delivered: Double?
    let programmed: Double
    let automatic: Bool
    /// The bolus that Stop is for.
    var dose: DoseEntry? = nil

    var fraction: Double {
        guard let delivered, programmed > 0 else { return 0 }
        return min(max(delivered / programmed, 0), 1)
    }

    var remaining: Double? {
        delivered.map { max(programmed - $0, 0) }
    }
}

/// Why an alarm might not be heard. Alarms being off outranks a mute, which ends by itself.
enum NowAlarms: Equatable {
    case off(AlertPermissionsChecker.UnsafeNotificationPermissionAlert)
    case muted(until: String)

    init?(permissions: NotificationCenterSettingsFlags, mutedUntil: String?) {
        if permissions.requiresRiskMitigation, let alert = AlertPermissionsChecker.UnsafeNotificationPermissionAlert(permissions: permissions) {
            self = .off(alert)
        } else if let mutedUntil {
            self = .muted(until: mutedUntil)
        } else {
            return nil
        }
    }
}

/// An error in words for the Loop status sheet: what happened, then what to do about it.
struct LoopProblem: Equatable {
    let summary: String
    let advice: String?

    init(_ error: Error) {
        let localized = error as? LocalizedError
        summary = localized?.errorDescription ?? error.localizedDescription
        let advice = [localized?.failureReason, localized?.recoverySuggestion ?? (error as NSError).localizedRecoverySuggestion]
        self.advice = advice.contains { $0 != nil } ? advice.compactMap { $0 }.joined(separator: "\n") : nil
    }
}

// MARK: - Bolus

/// A bolus going in: how much so far, how much is still to come, and Stop, which stops it in one tap.
///
/// The bar is drawn as the charts draw the same bolus, solid when you gave it and hatched when Loop did. What's
/// filled is in the body for good; what's empty is what Stop can still keep out.
struct BolusCard: View {
    let phase: NowStatus.BolusPhase
    let progress: BolusProgress?
    let stop: () -> Void
    let showInfo: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LoopCard {
            AdaptiveRow(spacing: LoopDesign.Space.s3) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                    if let progress {
                        amount(progress)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .contentTransition(.numericText())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
                control
            }
            if let progress {
                BolusBar(fraction: progress.fraction, automatic: progress.automatic)
            }
            if let footnote {
                Text(footnote)
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
    }

    private var title: String {
        switch phase {
        case .starting: return NSLocalizedString("Starting Bolus", comment: "The title of the cell indicating a bolus is being sent")
        case .stopping: return NSLocalizedString("Canceling Bolus", comment: "The title of the cell indicating a bolus is being canceled")
        case .stopped: return NSLocalizedString("Bolus stopped", comment: "Title of the bolus card on the Now screen after a bolus was stopped part way")
        case .running:
            return progress?.automatic == true
                ? NSLocalizedString("Automatic bolus", comment: "Title of the bolus card on the Now screen while a bolus Loop gave automatically is going in")
                : NSLocalizedString("Bolus", comment: "Title of the bolus card on the Now screen while a bolus is going in")
        }
    }

    private var footnote: String? {
        switch phase {
        case .starting: return nil
        case .stopping: return NSLocalizedString("Waiting for your pump to stop", comment: "Under the bolus card on the Now screen after Stop was tapped, until the pump confirms")
        case .running:
            return progress?.remaining.map { String(format: NSLocalizedString("%1$@ still to go in", comment: "Under a running bolus on the Now screen: the part not delivered yet. (1: amount of insulin, e.g. 0.55 U)"), Self.units($0)) }
        case .stopped:
            guard let progress else { return nil }
            guard let remaining = progress.remaining else {
                return NSLocalizedString("Your pump hasn't said how much of it went in. Check before you bolus again.", comment: "Under a stopped bolus on the Now screen when the pump doesn't report the amount delivered")
            }
            return String(format: NSLocalizedString("%1$@ didn't go in", comment: "Under a stopped bolus on the Now screen: the part that was not delivered. (1: amount of insulin, e.g. 0.55 U)"), Self.units(remaining))
        }
    }

    /// "0.65 of 1.20 U", with what has gone in set large.
    private func amount(_ progress: BolusProgress) -> Text {
        let total = Self.units(progress.programmed)
        let large = Font.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit()
        guard let delivered = progress.delivered else {
            // Set small and named, so the whole bolus is never taken for what has gone in.
            return Text(String(format: NSLocalizedString("%1$@ in total", comment: "On the bolus card on the Now screen while the pump hasn't said how much has gone in. (1: the whole bolus, e.g. 1.20 U)"), total))
                .font(LoopDesign.Typeface.statValueSmall).foregroundStyle(P.insulinInk)
        }
        let number = Self.number(delivered)
        var text = AttributedString(String(format: NSLocalizedString("%1$@ of %2$@", comment: "How much of a bolus has gone in, on the Now screen. (1: delivered, e.g. 0.65; 2: the whole bolus with its unit, e.g. 1.20 U)"), number, total))
        text.font = LoopDesign.Typeface.statValueSmall
        text.foregroundColor = P.insulinInk
        if let range = text.range(of: number) {
            text[range].font = large
            text[range].foregroundColor = P.insulinHero
        }
        return Text(text)
    }

    @ViewBuilder
    private var control: some View {
        switch phase {
        case .starting, .stopping:
            ProgressView()
                .controlSize(.large)
                .frame(minWidth: 52, minHeight: 52)
        case .running:
            Button(action: stop) {
                HStack(spacing: LoopDesign.Space.s2) {
                    Image(systemName: "stop.fill")
                    Text(NSLocalizedString("Stop", comment: "Button on the Now screen that stops the bolus being given"))
                }
            }
            .buttonStyle(.loopAction(.destructive))
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
            .accessibilityLabel(NSLocalizedString("Stop bolus", comment: "VoiceOver label for the button on the Now screen that stops the bolus being given"))
            .accessibilityIdentifier("button_StopBolus")
            // A new button for a new bolus, so a tap that began on the last one doesn't end on it.
            .id(progress?.dose.map { $0.doseId.map(AnyHashable.init) ?? AnyHashable($0.startDate) })
        case .stopped:
            if progress?.automatic == true {
                Button(action: showInfo) {
                    Text(NSLocalizedString("Why?", comment: "Button on a stopped automatic bolus on the Now screen; explains why Loop gave it and offers an issue report"))
                }
                .buttonStyle(.loopAction(.quiet))
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
                .accessibilityLabel(NSLocalizedString("About this canceled bolus", comment: "Accessibility label for the info button on a canceled automatic bolus"))
                .accessibilityIdentifier("button_CanceledBolusInfo")
            }
        }
    }

    /// Two decimals, or three for pumps that deliver in steps of 0.025 U.
    private static func number(_ units: Double) -> String {
        units.formatted(.number.precision(.fractionLength(2...3)).grouping(.never))
    }

    private static func units(_ units: Double) -> String {
        String(format: NSLocalizedString("%1$@ U", comment: "Format string for an amount of insulin in units. (1: amount)"), number(units))
    }
}

private struct BolusBar: View {
    let fraction: Double
    let automatic: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            Group {
                if automatic {
                    Rectangle().fill(Hatch.paint(P.bolus, scheme: scheme))
                } else {
                    Rectangle().fill(P.bolus)
                }
            }
            .frame(width: geometry.size.width * fraction)
        }
        .frame(height: 14)
        .background(P.surfaceSunken)
        .clipShape(Capsule())
        .overlay { if automatic { Capsule().strokeBorder(P.bolus, lineWidth: 1.5) } }
        .accessibilityHidden(true)
    }
}

// MARK: - Suspended

/// The pump isn't giving insulin: for how long, what that means, and the way to start it again.
struct SuspendedCard: View {
    let since: Date?
    let resuming: Bool
    let now: Date
    let resume: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            HStack(alignment: .center, spacing: LoopDesign.Space.s3) {
                Group {
                    if resuming {
                        ProgressView()
                    } else {
                        Image(systemName: "pause.circle.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(P.statusWarning)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(LoopDesign.Typeface.headline)
                    Text(detail)
                        .font(LoopDesign.Typeface.subhead)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(P.ink)
                .accessibilityElement(children: .combine)
            }
            if !resuming {
                Button(action: resume) {
                    Text(NSLocalizedString("Resume insulin", comment: "Button on the Now screen that starts insulin delivery again after it was suspended"))
                }
                .buttonStyle(.loopAction(.insulin))
                .accessibilityIdentifier("button_ResumeInsulin")
            }
        }
        .noticeGround(.warning)
    }

    private var title: String {
        if resuming {
            return NSLocalizedString("Resuming insulin", comment: "Title on the Now screen while the pump is being told to start insulin again")
        }
        guard let since, now.timeIntervalSince(since) >= 60 else {
            return NSLocalizedString("Insulin Suspended", comment: "The title of the cell indicating the pump is suspended")
        }
        return String(format: NSLocalizedString("Insulin suspended for %1$@", comment: "Title on the Now screen while insulin is suspended. (1: duration, e.g. 12m)"), LoopFormat.ago(since, now: now))
    }

    private var detail: String {
        resuming
            ? NSLocalizedString("Waiting for your pump to confirm.", comment: "Detail on the Now screen while the pump is being told to start insulin again")
            : NSLocalizedString("No basal is going in, and Loop can't adjust insulin.", comment: "Detail on the Now screen while insulin is suspended")
    }
}

// MARK: - Preset

/// The preset that is on, or about to start: its symbol, its name and when it ends. Shared by Now, Bolus and Add carbs.
struct ActivePresetRow: View {
    let override: TemporaryScheduleOverride
    /// On Now the row opens the preset, so it ends in a chevron.
    var opensPreset = false

    var body: some View {
        let preset = override.createPreset()
        HStack(spacing: LoopDesign.Space.s3) {
            if let symbol = preset.icon, !symbol.isEmpty {
                PresetSymbolView(symbol)
                    .frame(minWidth: 24)
                    .accessibilityHidden(true)
            }
            AdaptiveRow(spacing: LoopDesign.Space.s1) {
                Text(preset.name)
                    .fontWeight(.semibold)
                    .foregroundStyle(P.accentInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(Self.timing(of: override))
                    .foregroundStyle(P.ink)
            }
            if opensPreset {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(P.inkMuted)
                    .accessibilityHidden(true)
            }
        }
        .font(LoopDesign.Typeface.subhead)
        .padding(.horizontal, LoopDesign.Space.s3)
        .padding(.vertical, LoopDesign.Space.s2)
        .frame(minHeight: 44)
        .background(P.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    static func timing(of override: TemporaryScheduleOverride, now: Date = Date()) -> String {
        guard override.startDate <= now else {
            return String(format: NSLocalizedString("starting at %@", comment: "The format for the description of a custom preset start date"), LoopFormat.time(override.startDate))
        }
        switch override.expectedEndTime {
        case .untilCarbsEntered?:
            return NSLocalizedString("on until carbs added", comment: "The format for the description of a premeal preset end date")
        case .scheduled(let end)?:
            return String(format: NSLocalizedString("on until %@", comment: "The format for the description of a finite custom preset end date"), LoopFormat.time(end))
        case .indefinite?, nil:
            return NSLocalizedString("on until turned off", comment: "The format for the description of an indefinite custom preset end date")
        }
    }
}
