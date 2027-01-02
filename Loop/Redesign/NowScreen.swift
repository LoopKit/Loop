//
//  NowScreen.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import SwiftUI
import HealthKit
import LoopKit
import LoopKitUI
import LoopUI
import LoopCore
import LoopAlgorithm

private typealias P = LoopDesign.Palette

/// What the Now screen shows. StatusTableViewController owns it and asks it to refresh whenever Loop's data changes.
@MainActor
final class NowModel: ObservableObject {

    struct Reading: Equatable {
        let mgdl: Double
        let date: Date
        let trend: GlucoseTrend?
        /// Change since the previous reading, per 5 minutes.
        let delta: Double?
        /// Set when the sensor reports LOW or HIGH rather than a number it can stand by.
        let limit: SensorLimit?
    }

    enum SensorLimit: Equatable {
        case low, high

        init?(_ category: GlucoseRangeCategory?) {
            switch category {
            case .belowRange?: self = .low
            case .aboveRange?: self = .high
            default: return nil
            }
        }

        /// The classic HUD's own words, from its bundle, so their translations come too.
        var text: String {
            let bundle = Bundle(for: CGMStatusHUDView.self)
            switch self {
            case .low: return NSLocalizedString("LOW", bundle: bundle, comment: "String displayed instead of a glucose value below the CGM range")
            case .high: return NSLocalizedString("HIGH", bundle: bundle, comment: "String displayed instead of a glucose value above the CGM range")
            }
        }
    }

    struct Device: Equatable {
        let name: String
        let message: String?
        let state: DeviceStatusHighlightState?
        /// Set when the message is the device's own status highlight, which the Now screen spells out in a notice.
        var symbol: String? = nil
        /// The device's lifecycle (pod, sensor) is near its end; the pill says so.
        var endingSoon = false
    }

    enum LoopState: Equatable {
        case fresh
        case stale
        case failed
        case never
    }

    @Published private(set) var reading: Reading?
    @Published private(set) var lastLoopCompleted: Date?
    @Published private(set) var lastLoopFailed = false
    @Published private(set) var closedLoop = false
    /// Closed loop is switched on but Loop has paused it, for example while the CGM has no session or data.
    @Published private(set) var closedLoopPaused = false
    @Published private(set) var iob: Double?
    @Published private(set) var cob: Double?
    @Published private(set) var basalDeliveryState: PumpManagerStatus.BasalDeliveryState?
    @Published private(set) var programmedBasalRate: Double?
    @Published private(set) var scheduledBasalRate: Double?
    @Published private(set) var suspended = false
    @Published private(set) var targetRange: ClosedRange<Double>?
    @Published private(set) var predictionTargets: [TargetBand] = []
    @Published private(set) var todayTargets: [TargetBand] = []
    @Published private(set) var prediction: [GlucosePoint] = []
    @Published private(set) var recentGlucose: [GlucosePoint] = []
    @Published private(set) var historyError: String?
    @Published private(set) var glucoseHistoryError: String?
    @Published private(set) var today: DayHistory
    @Published private(set) var pump: Device?
    @Published private(set) var cgm: Device?
    @Published private(set) var dosingAvailable = true
    /// Units left in the pump, only once that is few enough to mention.
    @Published private(set) var lowReservoir: Double?
    @Published private(set) var pumpClockDiffers = false
    @Published private(set) var unit: GlucoseUnitStyle
    @Published var now = Date()
    // These follow the pump and the phone's settings as they change, so StatusTableViewController sets them itself
    // rather than waiting for a refresh.
    @Published var status: NowStatus?
    @Published var preset: TemporaryScheduleOverride?
    @Published var alarms: NowAlarms?
    /// Set by StatusTableViewController, which owns the onboarding state.
    var isOnboardingComplete: () -> Bool = { true }

    let provider: LoopHistoryProvider
    private let deviceManager: DeviceDataManager
    private let loopDataManager: LoopDataManager
    private let settingsManager: SettingsManager
    private let temporaryPresetsManager: TemporaryPresetsManager
    private var refreshTask: Task<Void, Never>?
    private var pendingRefresh = false

    init(deviceManager: DeviceDataManager, loopDataManager: LoopDataManager, settingsManager: SettingsManager, temporaryPresetsManager: TemporaryPresetsManager) {
        self.deviceManager = deviceManager
        self.loopDataManager = loopDataManager
        self.settingsManager = settingsManager
        self.temporaryPresetsManager = temporaryPresetsManager
        self.provider = LoopHistoryProvider(deviceManager: deviceManager, loopDataManager: loopDataManager, settingsManager: settingsManager, temporaryPresetsManager: temporaryPresetsManager)
        self.unit = provider.unitStyle
        let start = Calendar.current.startOfDay(for: Date())
        self.today = DayHistory(window: DateInterval(start: start, duration: 86400))
    }

    var basalRate: Double? {
        switch basalDeliveryState {
        case .tempBasal(let dose)?:
            return dose.startDate <= now && now < dose.endDate ? dose.unitsPerHour : programmedBasalRate
        case .active?: return programmedBasalRate
        case .suspended?, .suspending?: return 0
        default: return nil
        }
    }

    /// The time the Loop pill counts from. Loop only completes a run when it can dose automatically, so while
    /// closed loop is off or paused (for example by a manual temp basal) the pill follows the latest reading,
    /// as Loop's status HUD and Live Activity do.
    var loopStatusDate: Date? {
        closedLoop ? lastLoopCompleted : reading?.date ?? lastLoopCompleted
    }

    var loopState: LoopState {
        guard let loopStatusDate else { return .never }
        let age = now.timeIntervalSince(loopStatusDate)
        if age <= 5 * 60 + 30 { return .fresh }
        if age <= 15 * 60 || !closedLoop { return .stale }
        return .failed
    }

    var readingIsStale: Bool {
        guard let reading else { return true }
        return now.timeIntervalSince(reading.date) > LoopCoreConstants.inputDataRecencyInterval
    }

    /// Refreshes everything; calls made while a refresh runs are coalesced into one more.
    func refresh() {
        guard refreshTask == nil else {
            pendingRefresh = true
            return
        }
        refreshTask = Task { [weak self] in
            await self?.load()
            guard let self else { return }
            self.refreshTask = nil
            if self.pendingRefresh {
                self.pendingRefresh = false
                self.refresh()
            }
        }
    }

    private func load() async {
        let now = Date()
        self.now = now
        unit = provider.unitStyle

        let displayState = await loopDataManager.algorithmDisplayState
        let predicted = (displayState.output?.predictedGlucose ?? []).map(\.loopKit).map {
            GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter))
        }
        var failed = false
        if let output = displayState.output, case .failure = output.recommendationResult {
            failed = true
        }

        let start = Calendar.current.startOfDay(for: now)
        let window = DateInterval(start: start, end: Calendar.current.date(byAdding: .day, value: 1, to: start)!)
        async let dayFetch = provider.dayHistory(window)
        async let recentFetch = provider.glucose(DateInterval(start: now.addingTimeInterval(-3 * 3600), end: now))
        do {
            let targets = try await provider.glucoseTargetBands(in: window)
            today = try await dayFetch
            todayTargets = targets
            historyError = nil
        } catch {
            historyError = error.localizedDescription
        }
        do {
            let predictionWindow = DateInterval(start: now.addingTimeInterval(-3 * 3600), end: now.addingTimeInterval(3 * 3600))
            predictionTargets = try await provider.glucoseTargetBands(in: predictionWindow)
            recentGlucose = try await recentFetch
            glucoseHistoryError = nil
        } catch {
            recentGlucose = []
            glucoseHistoryError = error.localizedDescription
        }

        prediction = predicted
        iob = loopDataManager.activeInsulin?.value
        cob = loopDataManager.activeCarbs?.quantity.doubleValue(for: .gram)
        lastLoopFailed = failed
        lastLoopCompleted = loopDataManager.lastLoopCompleted
        // Closed loop is on but paused while the CGM session or a manual temp basal rules out automation.
        closedLoopPaused = settingsManager.dosingEnabled && deviceManager.closedLoopDisallowedLocalizedDescription != nil
        closedLoop = settingsManager.dosingEnabled && !closedLoopPaused
        targetRange = provider.glucoseTargetRange

        if let latest = loopDataManager.latestGlucose {
            let mgdl = latest.quantity.doubleValue(for: .milligramsPerDeciliter)
            let previous = recentGlucose.last { $0.date < latest.startDate.addingTimeInterval(-60) }
            var delta: Double? = nil
            if let previous, latest.startDate.timeIntervalSince(previous.date) <= 15 * 60 {
                delta = (mgdl - previous.mgdl) / latest.startDate.timeIntervalSince(previous.date) * 300
            }
            // The CGM's own trend and limits, as the classic HUD shows them.
            let display = deviceManager.glucoseDisplay(for: latest)
            reading = Reading(mgdl: mgdl, date: latest.startDate, trend: display?.trendType, delta: delta, limit: SensorLimit(display?.glucoseRangeCategory))
        } else {
            reading = nil
        }

        let scheduled = temporaryPresetsManager.basalRateScheduleApplyingOverrideHistory?.value(at: now)
        scheduledBasalRate = scheduled
        // Presets change Loop's plan; without a temp basal the pump still delivers its programmed profile.
        programmedBasalRate = settingsManager.settings.basalRateSchedule?.value(at: now)
        basalDeliveryState = deviceManager.pumpManagerStatus?.basalDeliveryState
        switch basalDeliveryState {
        case .suspended?, .suspending?: suspended = true
        default: suspended = false
        }

        pump = deviceManager.pumpManager.map { manager in
            device(name: manager.localizedTitle, highlight: deviceManager.pumpStatusHighlight, progress: deviceManager.pumpLifecycleProgress)
        }
        cgm = deviceManager.cgmManager.map { manager in
            device(name: manager.localizedTitle, highlight: deviceManager.cgmStatusHighlight, progress: deviceManager.cgmLifecycleProgress)
        }

        lowReservoir = Self.lowReservoir(deviceManager.pumpManagerStatus?.reservoirLevel)
        // Every pump Loop supports uses its badge for one thing: its clock doesn't match the phone's.
        pumpClockDiffers = deviceManager.pumpStatusBadge != nil

        dosingAvailable = isOnboardingComplete() || deviceManager.pumpManager?.isOnboarded == true
    }

    /// The pumps' own warnings start at 30, 20 or 10 U. Not every pump reports its level; those that don't show nothing.
    nonisolated static func lowReservoir(_ level: ReservoirLevel?) -> Double? {
        guard case .measured(let units)? = level, units <= 20 else { return nil }
        return units
    }

    private func device(name: String, highlight: DeviceStatusHighlight?, progress: DeviceLifecycleProgress?) -> Device {
        if let highlight {
            // Plugins wrap highlights onto two lines for the classic HUD ("Signal\nLoss").
            let message = highlight.localizedMessage.replacingOccurrences(of: "\n", with: " ")
            return Device(name: name, message: message, state: highlight.state, symbol: highlight.imageName)
        }
        if let progress, progress.progressState == .warning || progress.progressState == .critical {
            return Device(name: name, message: nil, state: progress.progressState == .critical ? .critical : .warning, endingSoon: true)
        }
        return Device(name: name, message: nil, state: nil)
    }
}

/// The buttons on the Now screen, wired to StatusTableViewController's existing flows.
struct NowActions {
    var addCarbs: () -> Void = {}
    var bolus: () -> Void = {}
    var presets: () -> Void = {}
    var showPrediction: () -> Void = {}
    var showToday: () -> Void = {}
    var showInsulin: () -> Void = {}
    var showCarbs: () -> Void = {}
    var pumpTapped: () -> Void = {}
    var cgmTapped: () -> Void = {}
    var loopStatusTapped: () -> Void = {}
    /// Whatever the status card or notice offers: resume insulin, finish setup or enter a reading.
    var statusTapped: () -> Void = {}
    var stopBolus: (DoseEntry) -> Void = { _ in }
    var canceledBolusInfo: () -> Void = {}
    var presetTapped: () -> Void = {}
    var alarmsTapped: () -> Void = {}
}

// MARK: - Header: title, status, hero, actions

struct NowHeaderView: View {
    @ObservedObject var model: NowModel
    let actions: NowActions

    var body: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            Text(NSLocalizedString("Now", comment: "Title at the top of the Now screen, showing current glucose and Loop status"))
                .font(LoopDesign.Typeface.title)
                .foregroundStyle(P.ink)
                .accessibilityAddTraits(.isHeader)
            // What needs a tap comes before the pills, and a running bolus before everything, so Stop is on the first
            // screen at any text size.
            if case .bolus(let phase, let progress)? = model.status {
                BolusCard(phase: phase, progress: progress, stop: { progress?.dose.map(actions.stopBolus) }, showInfo: actions.canceledBolusInfo)
            }
            if let alarms = model.alarms {
                notice(alarmsItem(alarms))
            }
            if case .suspended(let since, let resuming)? = model.status {
                SuspendedCard(since: since, resuming: resuming, now: model.now, resume: actions.statusTapped)
            }
            statusRow
            if !noticeItems.isEmpty {
                notices
            }
            if let preset = model.preset {
                Button(action: actions.presetTapped) {
                    ActivePresetRow(override: preset, opensPreset: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint(NSLocalizedString("Opens the preset", comment: "VoiceOver hint for the active preset row on the Now screen"))
            }
            hero
            actionRow
        }
        // With several notices up, the table cell would otherwise make room by shrinking the glucose value.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, LoopDesign.Space.s4)
        .padding(.top, LoopDesign.Space.s2)
        .padding(.bottom, LoopDesign.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(P.surface)
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { model.now = $0 }
    }

    // Status pills replace Loop's HUD icons with words. They wrap rather than scroll, so a device is never off-screen.
    private var statusRow: some View {
        FlowRow(spacing: LoopDesign.Space.s2) {
            Button(action: actions.loopStatusTapped) {
                StatusPill(text: loopText, dot: loopColor)
            }
            .accessibilityHint(NSLocalizedString("Shows when Loop last ran", comment: "VoiceOver hint for the Loop status pill and the Loop notice on the Now screen"))
            Button(action: actions.pumpTapped) {
                if let pump = model.pump {
                    StatusPill(text: pillText(pump), dot: pillColor(pump))
                } else {
                    StatusPill(text: NSLocalizedString("Add pump", comment: "Status pill on the Now screen when no pump is set up; tapping it starts pump setup"), dot: P.statusCritical)
                }
            }
            .accessibilityHint(model.pump == nil
                ? NSLocalizedString("Sets up a pump", comment: "VoiceOver hint for the Add pump status pill on the Now screen")
                : NSLocalizedString("Opens pump settings", comment: "VoiceOver hint for the pump status pill and pump notice on the Now screen"))
            Button(action: actions.cgmTapped) {
                if let cgm = model.cgm {
                    StatusPill(text: pillText(cgm), dot: pillColor(cgm))
                } else {
                    StatusPill(text: NSLocalizedString("Add CGM", comment: "Status pill on the Now screen when no CGM is set up; tapping it starts CGM setup"), dot: P.statusCritical)
                }
            }
            .accessibilityHint(model.cgm == nil
                ? NSLocalizedString("Sets up a CGM", comment: "VoiceOver hint for the Add CGM status pill on the Now screen")
                : NSLocalizedString("Opens CGM settings", comment: "VoiceOver hint for the CGM status pill and CGM notice on the Now screen"))
        }
        .buttonStyle(.plain)
    }

    // A device problem or a stalled loop gets a notice in words under the pills, most serious first.
    private var notices: some View {
        let items = noticeItems
        return VStack(spacing: LoopDesign.Space.s2) {
            ForEach(items) { notice($0) }
        }
    }

    private func notice(_ item: DeviceNotice.Item) -> some View {
        Button(action: item.action) {
            DeviceNotice(item: item)
        }
        .buttonStyle(.plain)
        .accessibilityHint(item.hint)
    }

    private func alarmsItem(_ alarms: NowAlarms) -> DeviceNotice.Item {
        switch alarms {
        case .off(let alert):
            return DeviceNotice.Item(
                id: "alarms",
                severity: .alarmsOff,
                symbol: "exclamationmark.triangle.fill",
                title: alert.bannerTitle,
                detail: alert.bannerBody,
                hint: NSLocalizedString("Opens iPhone Settings", comment: "VoiceOver hint for the notice on the Now screen saying alarms or notifications are off"),
                action: actions.alarmsTapped)
        case .muted(let end):
            return DeviceNotice.Item(
                id: "alarms",
                severity: .warning,
                symbol: "speaker.slash.fill",
                title: NSLocalizedString("All App Sounds Muted", comment: "Warning text for when alerts are muted"),
                detail: String(format: NSLocalizedString("Until %1$@", comment: "indication of when alerts will be unmuted (1: time when alerts unmute)"), end),
                hint: NSLocalizedString("Asks whether to unmute", comment: "VoiceOver hint for the notice on the Now screen saying app sounds are muted"),
                action: actions.alarmsTapped)
        }
    }

    private var noticeItems: [DeviceNotice.Item] {
        var items: [DeviceNotice.Item] = []
        if model.loopState == .failed, let last = model.lastLoopCompleted {
            items.append(DeviceNotice.Item(
                id: "loop",
                severity: .critical,
                symbol: "exclamationmark.arrow.circlepath",
                title: String(format: NSLocalizedString("Loop hasn't run for %1$@", comment: "Notice title on the Now screen when Loop hasn't completed recently. (1: duration since Loop last ran, e.g. 16m)"), LoopFormat.ago(last, now: model.now)),
                detail: NSLocalizedString("Insulin isn't being adjusted. Tap for details.", comment: "Notice detail on the Now screen when Loop hasn't completed recently"),
                hint: NSLocalizedString("Shows when Loop last ran", comment: "VoiceOver hint for the Loop status pill and the Loop notice on the Now screen"),
                action: actions.loopStatusTapped))
        }
        // While suspended, the card above says so and offers Resume, so only a critical pump problem adds a notice.
        if let pump = model.pump, let symbol = pump.symbol, let message = pump.message,
           !model.suspended || pump.state == .critical {
            let severity = DeviceNotice.Severity(pump.state)
            items.append(DeviceNotice.Item(
                id: "pump",
                severity: severity,
                symbol: symbol,
                title: message,
                detail: severity == .critical ? NSLocalizedString("Loop may not be giving insulin.", comment: "Notice detail on the Now screen under a critical pump problem reported by the pump") : nil,
                hint: NSLocalizedString("Opens pump settings", comment: "VoiceOver hint for the pump status pill and pump notice on the Now screen"),
                action: actions.pumpTapped))
        }
        if let cgm = model.cgm, let symbol = cgm.symbol, let message = cgm.message {
            let severity = DeviceNotice.Severity(cgm.state)
            items.append(DeviceNotice.Item(
                id: "cgm",
                severity: severity,
                symbol: symbol,
                title: message,
                detail: model.readingIsStale ? NSLocalizedString("Loop can't adjust insulin without readings.", comment: "Notice detail on the Now screen under a CGM problem when there is no recent glucose reading") : nil,
                hint: NSLocalizedString("Opens CGM settings", comment: "VoiceOver hint for the CGM status pill and CGM notice on the Now screen"),
                action: actions.cgmTapped))
        }
        if model.pumpClockDiffers {
            items.append(DeviceNotice.Item(
                id: "clock",
                severity: .warning,
                symbol: "clock.badge.exclamationmark.fill",
                title: NSLocalizedString("Pump time doesn't match your iPhone", comment: "Notice title on the Now screen when the pump's clock differs from the phone's"),
                detail: NSLocalizedString("Your basal schedule follows the pump's time.", comment: "Notice detail on the Now screen when the pump's clock differs from the phone's"),
                hint: NSLocalizedString("Opens pump settings", comment: "VoiceOver hint for the pump status pill and pump notice on the Now screen"),
                action: actions.pumpTapped))
        }
        if let units = model.lowReservoir {
            items.append(DeviceNotice.Item(
                id: "reservoir",
                severity: units <= 10 ? .warning : .info,
                symbol: "cross.vial.fill",
                title: NSLocalizedString("Pump Reservoir Low", comment: "The notification title for a low pump reservoir"),
                detail: String(format: NSLocalizedString("%1$@ U left", comment: "Low reservoir alert format string. (1: Number of units remaining)"), LoopFormat.number(units, decimals: 0)),
                hint: NSLocalizedString("Opens pump settings", comment: "VoiceOver hint for the pump status pill and pump notice on the Now screen"),
                action: actions.pumpTapped))
        }
        if model.status == .setupIncomplete {
            items.append(DeviceNotice.Item(
                id: "setup",
                severity: .warning,
                symbol: "exclamationmark.circle.fill",
                title: NSLocalizedString("Setup Incomplete", comment: "The title of the cell indicating that onboarding is suspended"),
                detail: NSLocalizedString("Tap to Resume", comment: "The subtitle of the cell displaying an action to resume onboarding"),
                hint: NSLocalizedString("Continues setting up Loop", comment: "VoiceOver hint for the setup incomplete notice on the Now screen"),
                action: actions.statusTapped))
        }
        if model.status == .noRecentGlucose {
            items.append(DeviceNotice.Item(
                id: "glucose",
                severity: .info,
                symbol: "drop.fill",
                title: NSLocalizedString("No Recent Glucose", comment: "The title of the cell indicating that there is no recent glucose"),
                detail: NSLocalizedString("Enter a fingerstick reading to work out a bolus.", comment: "Notice detail on the Now screen when there is no recent glucose; tapping it opens the bolus screen with a field for a reading"),
                hint: NSLocalizedString("Opens the bolus screen", comment: "VoiceOver hint for the no recent glucose notice on the Now screen"),
                action: actions.statusTapped))
        }
        return items.sorted { $0.severity > $1.severity }
    }

    private var loopText: String {
        guard let last = model.loopStatusDate else {
            if model.closedLoop {
                return NSLocalizedString("Closed loop · not run yet", comment: "Status pill on the Now screen: closed loop is on but Loop has never completed")
            } else if model.closedLoopPaused {
                return NSLocalizedString("Closed loop paused · not run yet", comment: "Status pill on the Now screen: closed loop is switched on but paused (e.g. no CGM data), and Loop has never completed")
            } else {
                return NSLocalizedString("Open loop · not run yet", comment: "Status pill on the Now screen: closed loop is off and Loop has never completed")
            }
        }
        let ago = LoopFormat.ago(last, now: model.now)
        if model.loopState == .failed {
            return String(format: NSLocalizedString("Loop failed · %1$@", comment: "Status pill on the Now screen: Loop hasn't completed for over 15 minutes. (1: duration since Loop last ran, e.g. 16m)"), ago)
        } else if model.closedLoop {
            return String(format: NSLocalizedString("Closed loop · %1$@", comment: "Status pill on the Now screen: closed loop is on and Loop last ran this long ago. (1: duration, e.g. 3m)"), ago)
        } else if model.closedLoopPaused {
            return String(format: NSLocalizedString("Closed loop paused · %1$@", comment: "Status pill on the Now screen: closed loop is switched on but paused (e.g. no CGM data), and Loop last ran this long ago. (1: duration, e.g. 3m)"), ago)
        } else {
            return String(format: NSLocalizedString("Open loop · %1$@", comment: "Status pill on the Now screen: closed loop is off (Loop recommends only) and Loop last ran this long ago. (1: duration, e.g. 3m)"), ago)
        }
    }

    /// Green only while closed loop is running; open loop that ran on time is neutral.
    private var loopColor: Color {
        switch model.loopState {
        case .fresh: return model.closedLoop ? P.statusAutomated : model.closedLoopPaused ? P.statusWarning : P.inkMuted
        case .stale: return P.statusWarning
        case .failed, .never: return P.statusCritical
        }
    }

    /// A highlight (always a plugin message with a symbol) is spelled out in its notice, so its pill keeps to the device name.
    private func pillText(_ device: NowModel.Device) -> String {
        guard device.symbol == nil else { return device.name }
        if device.endingSoon {
            return String(format: NSLocalizedString("%1$@ · ending soon", comment: "Status pill on the Now screen when a pump pod or CGM sensor is near the end of its life. (1: device name from the pump or CGM plugin, e.g. Omnipod 5)"), device.name)
        }
        return device.name
    }

    private func pillColor(_ device: NowModel.Device) -> Color? {
        switch device.state {
        case .critical?: return P.statusCritical
        case .warning?: return P.statusWarning
        default: return device.symbol == nil ? nil : P.inkMuted
        }
    }

    /// The reading and where Loop expects it to go are one object: the number, then its last three hours and
    /// Loop's next three, then what's on board.
    private var hero: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: LoopDesign.Space.s2) {
                        if let reading = model.reading, !model.readingIsStale {
                            Text(reading.limit?.text ?? model.unit.format(reading.mgdl))
                                .font(LoopDesign.Typeface.glucoseHero)
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .contentTransition(.numericText())
                            if let trend = reading.trend {
                                Image(systemName: Self.symbol(for: trend))
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundStyle(P.glucose)
                                    .accessibilityLabel(trend.localizedDescription)
                            }
                        } else {
                            Text(NSLocalizedString("No reading", comment: "Shown on the Now screen in place of the glucose value when there is no recent CGM reading"))
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .foregroundStyle(P.inkMuted)
                        }
                    }
                    Text(readingDetail)
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.inkMuted)
                    if let rangePill {
                        StatusPill(text: rangePill.0, dot: rangePill.1)
                            .padding(.top, LoopDesign.Space.s1)
                    }
                }
                Spacer(minLength: LoopDesign.Space.s2)
                eventually
                    .padding(.top, LoopDesign.Space.s3)
            }
            .accessibilityElement(children: .combine)
            .padding([.horizontal, .top], LoopDesign.Space.s4)

            Button(action: actions.showPrediction) {
                Group {
                    if recentReadings.isEmpty && model.prediction.isEmpty {
                        ChartPlaceholder(message: model.glucoseHistoryError == nil
                                         ? NSLocalizedString("No CGM data in the last 3 hours", comment: "Empty prediction chart on the Now screen")
                                         : NSLocalizedString("Couldn't load recent CGM readings", comment: "Prediction chart on the Now screen when recent glucose couldn't be read"),
                                         height: 120)
                    } else {
                        PredictionChartView(readings: recentReadings, prediction: model.prediction, unit: model.unit,
                                            targetBands: model.predictionTargets, now: model.now, height: 132)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(NSLocalizedString("Opens Loop's prediction breakdown", comment: "VoiceOver hint for the prediction card on the Now screen"))
            .padding(.horizontal, LoopDesign.Space.s4)
            .padding(.top, LoopDesign.Space.s3)
            if let error = model.glucoseHistoryError {
                Text(String(format: NSLocalizedString("Recent readings unavailable: %1$@", comment: "Error under the prediction chart on the Now screen. (1: system error description)"), error))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.criticalInk)
                    .padding(.horizontal, LoopDesign.Space.s4)
                    .padding(.top, LoopDesign.Space.s2)
            }

            Rectangle().fill(P.separator.opacity(0.5)).frame(height: 0.5)
                .padding(.top, LoopDesign.Space.s3)
            onBoard
        }
        .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .opacity(model.readingIsStale && model.reading != nil ? 0.7 : 1)
    }

    private var recentReadings: [GlucosePoint] {
        model.recentGlucose.filter { $0.date >= model.now.addingTimeInterval(-3 * 3600) }
    }

    /// Where Loop expects glucose to end up, with the target it's aiming for under it.
    private var eventually: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if let last = model.prediction.last {
                Text(NSLocalizedString("Eventually", comment: "Label over Loop's eventual predicted glucose on the Now screen"))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
                Text(model.unit.formatPrediction(last.mgdl))
                    .font(.system(size: 24, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(P.ink)
            }
            if let target = model.targetRange {
                Text(targetText(target))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
            }
        }
        .multilineTextAlignment(.trailing)
    }

    private func targetText(_ target: ClosedRange<Double>) -> String {
        let low = model.unit.format(target.lowerBound), high = model.unit.format(target.upperBound)
        return low == high
            ? String(format: NSLocalizedString("Target %1$@", comment: "Glucose target on the Now screen hero card when the target range is a single value. (1: glucose value)"), low)
            : String(format: NSLocalizedString("Target %1$@–%2$@", comment: "Glucose target range on the Now screen hero card. (1: lower bound; 2: upper bound)"), low, high)
    }

    /// IOB, COB and basal as one strip under the chart. Insulin and carbs open their history, as on the classic charts.
    private var onBoard: some View {
        AdaptiveRow(spacing: 0) {
            Button(action: actions.showInsulin) {
                stat(NSLocalizedString("IOB", comment: "Abbreviation for insulin on board; label of a tile on the Now screen"),
                     value: model.iob.map(LoopFormat.doseUnits) ?? "–", color: P.insulinInk)
            }
            .buttonStyle(.plain)
            .accessibilityHint(NSLocalizedString("Opens insulin delivery history", comment: "VoiceOver hint for the IOB tile on the Now screen"))
            statDivider
            Button(action: actions.showCarbs) {
                stat(NSLocalizedString("COB", comment: "Abbreviation for carbs on board; label of a tile on the Now screen"),
                     value: model.cob.map(LoopFormat.grams) ?? "–", color: P.carbsInk)
            }
            .buttonStyle(.plain)
            .accessibilityHint(NSLocalizedString("Opens carb absorption", comment: "VoiceOver hint for the COB tile on the Now screen"))
            statDivider
            stat(NSLocalizedString("Basal", comment: "Label of a tile showing the current basal rate (Now screen) or the day's basal insulin total (Today so far totals)"),
                 value: model.basalRate.map { LoopFormat.number($0, decimals: 2) } ?? "–", unit: NSLocalizedString("U/h", comment: "Abbreviation for insulin units per hour"),
                 color: P.ink, detail: basalDetail)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var basalDetail: (String, Color)? {
        if model.suspended {
            return (NSLocalizedString("Suspended", comment: "Shown in the Basal tile on the Now screen when insulin delivery is suspended"), P.criticalInk)
        }
        if let rate = model.basalRate, let scheduled = model.scheduledBasalRate {
            return (String(format: NSLocalizedString("%1$@ vs plan", comment: "Basal tile on the Now screen: how the current basal rate differs from the scheduled rate. (1: signed difference in U/h, e.g. +0.25)"), LoopFormat.signed(rate - scheduled)), P.inkMuted)
        }
        return nil
    }

    private var statDivider: some View {
        Rectangle().fill(P.separator.opacity(0.5)).frame(width: 0.5).padding(.vertical, LoopDesign.Space.s3)
    }

    private func stat(_ label: String, value: String, unit: String? = nil, color: Color, detail: (String, Color)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(color)
                if let unit {
                    Text(unit)
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            if let detail {
                Text(detail.0)
                    .font(LoopDesign.Typeface.caption.weight(.medium))
                    .foregroundStyle(detail.1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, LoopDesign.Space.s4)
        .padding(.vertical, LoopDesign.Space.s3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var readingDetail: String {
        guard let reading = model.reading else { return model.unit.unitName }
        if model.readingIsStale {
            return String(format: NSLocalizedString("Last reading %1$@ ago", comment: "Shown on the Now screen under No reading when the latest CGM reading is too old. (1: duration, e.g. 25m)"), LoopFormat.ago(reading.date, now: model.now))
        }
        switch reading.limit {
        case .low?: return NSLocalizedString("Below what your sensor can read", comment: "Under LOW on the Now screen, in place of the change in glucose")
        case .high?: return NSLocalizedString("Above what your sensor can read", comment: "Under HIGH on the Now screen, in place of the change in glucose")
        case nil: break
        }
        guard let delta = reading.delta else { return model.unit.unitName }
        let change = model.unit.isMmol ? LoopFormat.signed(delta / GlucoseUnitStyle.mgdlPerMmol, decimals: 1) : LoopFormat.signed(delta, decimals: 0)
        return String(format: NSLocalizedString("%1$@ · %2$@ in 5 min", comment: "Under the glucose value on the Now screen: the glucose unit and how much glucose changed over 5 minutes. (1: glucose unit, e.g. mmol/L; 2: signed change, e.g. +0.3)"), model.unit.unitName, change)
    }

    /// Low and high get a pill with words; the number itself is never tinted.
    private var rangePill: (String, Color)? {
        guard let reading = model.reading, !model.readingIsStale else { return nil }
        if reading.mgdl < 54 { return (NSLocalizedString("Urgent low", comment: "Pill under the glucose value on the Now screen when glucose is below 54 mg/dL (3.0 mmol/L)"), P.statusCritical) }
        if reading.mgdl < 70 { return (NSLocalizedString("Low", comment: "Pill under the glucose value on the Now screen when glucose is below 70 mg/dL (3.9 mmol/L)"), P.statusCritical) }
        // HIGH already says so in the largest type on the screen.
        if reading.mgdl > 250, reading.limit != .high { return (NSLocalizedString("High", comment: "Pill under the glucose value on the Now screen when glucose is above 250 mg/dL (13.9 mmol/L)"), P.statusWarning) }
        return nil
    }

    static func symbol(for trend: GlucoseTrend) -> String {
        switch trend {
        case .upUpUp: return "arrow.up.to.line"
        case .upUp: return "chevron.up.2"
        case .up: return "arrow.up"
        case .flat: return "arrow.right"
        case .down: return "arrow.down"
        case .downDown: return "chevron.down.2"
        case .downDownDown: return "arrow.down.to.line"
        }
    }

    /// Tinted rather than solid, so the reading stays the loudest thing on the screen.
    private var actionRow: some View {
        AdaptiveRow {
            Button(action: actions.addCarbs) {
                actionLabel(NSLocalizedString("Add carbs", comment: "Button on the Now screen that opens carb entry"), systemImage: "fork.knife", tint: P.carbs, ink: P.carbsInk)
            }
            .buttonStyle(.plain)
            .disabled(!model.dosingAvailable)
            .opacity(model.dosingAvailable ? 1 : 0.4)
            Button(action: actions.bolus) {
                actionLabel(NSLocalizedString("Bolus", comment: "Button on the Now screen that opens the bolus screen"), systemImage: "syringe.fill", tint: P.insulin, ink: P.insulinInk)
            }
            .buttonStyle(.plain)
            .disabled(!model.dosingAvailable)
            .opacity(model.dosingAvailable ? 1 : 0.4)
            // Pre-meal and the other presets share Loop's Presets screen.
            Button(action: actions.presets) {
                actionLabel(NSLocalizedString("Presets", comment: "Button on the Now screen that opens override presets (and pre-meal); also its VoiceOver label and menu item"),
                            systemImage: "slider.horizontal.3", tint: P.inkMuted, ink: P.ink)
            }
            .buttonStyle(.plain)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func actionLabel(_ title: String, systemImage: String, tint: Color, ink: Color) -> some View {
        // Longer languages ("Agregar carbohidratos") wrap onto a second line rather than truncate.
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .accessibilityHidden(true)
            Text(title)
                .font(LoopDesign.Typeface.subhead.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.8)
                .allowsTightening(true)
        }
        .foregroundStyle(ink)
        .padding(.horizontal, LoopDesign.Space.s1)
        .padding(.vertical, LoopDesign.Space.s3)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
    }
}

// MARK: - Charts: next 3 hours and today so far

struct NowChartsView: View {
    @ObservedObject var model: NowModel
    let actions: NowActions

    var body: some View {
        VStack(spacing: LoopDesign.Space.s4) {
            todayCard
        }
        .padding(.horizontal, LoopDesign.Space.s4)
        .padding(.top, LoopDesign.Space.s2)
        .padding(.bottom, LoopDesign.Space.s6)
        .frame(maxWidth: .infinity)
        .background(P.surface)
    }

    private var todayCard: some View {
        Button(action: actions.showToday) {
            if let error = model.historyError {
                LoopCard {
                    CardHeader(title: DayTimelineCard.todayTitle)
                    ChartPlaceholder(message: String(format: NSLocalizedString("Couldn't load today's history: %1$@", comment: "Shown on the Now screen's Today so far card when history couldn't be read. (1: system error description)"), error))
                }
            } else {
                DayTimelineCard(title: DayTimelineCard.todayTitle, history: model.today, unit: model.unit, targetBands: model.todayTargets,
                                now: model.now, height: 230)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(NSLocalizedString("Opens the full day", comment: "VoiceOver hint for the Today so far card on the Now screen"))
    }
}

/// A day on one timeline with its totals: Today so far on Now, and a one-day period on Trends.
struct DayTimelineCard: View {
    let title: String
    let history: DayHistory
    let unit: GlucoseUnitStyle
    let targetBands: [TargetBand]
    var now: Date = Date()
    var height: CGFloat = 230
    /// The bolus, basal and carb tiles; off where a Basal and bolus card follows.
    var showsTotals = true

    static var todayTitle: String {
        NSLocalizedString("Today so far", comment: "Title of the card on the Now screen showing today's insulin and carbs")
    }

    var body: some View {
        LoopCard {
            CardHeader(title: title) {
                HStack(spacing: 4) {
                    Text(LoopFormat.totalUnits(history.totalUnits)).foregroundStyle(P.insulinInk)
                    Text(verbatim: "·")
                    Text(LoopFormat.grams(history.carbGrams)).foregroundStyle(P.carbsInk)
                }
            }
            InsulinTimelineView(history: history, unit: unit, targetBands: targetBands, now: now, height: height)
            if showsTotals {
                DayTotalsTiles(history: history)
            }
            ChartLegend(items: DayTotalsTiles.legend)
        }
    }
}

/// Bolus, basal and carb totals under a timeline.
struct DayTotalsTiles: View {
    let history: DayHistory

    static let legend: [LegendItem] = [
        LegendItem(swatch: .solid(P.bolus), label: NSLocalizedString("Bolus", comment: "Chart legend: solid bars are manual boluses")),
        LegendItem(swatch: .hatch(P.bolus), label: NSLocalizedString("Automatic", comment: "Chart legend: hatched bars are automatic boluses given by Loop")),
        LegendItem(swatch: .basal, label: NSLocalizedString("Basal given", comment: "Chart legend: filled area is basal insulin actually delivered")),
        LegendItem(swatch: .dash(P.basalScheduled), label: NSLocalizedString("Scheduled", comment: "Chart legend: dashed line is the scheduled basal rate")),
    ]

    var body: some View {
        AdaptiveRow {
            ValueTile(label: NSLocalizedString("Bolus", comment: "Label of a tile showing the day's total bolus insulin")) {
                Text(LoopFormat.totalUnits(history.bolusUnits))
                    .font(LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(P.insulinInk)
            }
            ValueTile(label: NSLocalizedString("Basal", comment: "Label of a tile showing the current basal rate (Now screen) or the day's basal insulin total (Today so far totals)")) {
                // Plain ink: basal is the pale fill on the chart, and orange here read as bolus.
                Text(LoopFormat.totalUnits(history.basalUnits))
                    .font(LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(P.ink)
            }
            ValueTile(label: NSLocalizedString("Carbs", comment: "Label of a tile showing the day's total carbohydrate")) {
                Text(LoopFormat.grams(history.carbGrams))
                    .font(LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(P.carbsInk)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Notices

/// One problem in words: what the device or Loop reports, what it means, and where to go.
struct DeviceNotice: View {
    enum Severity: Int, Comparable {
        case info, warning, critical
        /// Nothing else on Now has a solid red ground, so this one can't be taken for just another notice.
        case alarmsOff

        init(_ state: DeviceStatusHighlightState?) {
            switch state {
            case .critical?: self = .critical
            case .warning?: self = .warning
            default: self = .info
            }
        }

        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Item: Identifiable {
        let id: String
        let severity: Severity
        let symbol: String
        let title: String
        let detail: String?
        let hint: String
        let action: () -> Void
    }

    let item: Item

    private var ink: Color { item.severity == .alarmsOff ? P.onFill : P.ink }
    private var titleInk: Color { item.severity == .critical ? P.criticalInk : ink }

    var body: some View {
        HStack(alignment: .center, spacing: LoopDesign.Space.s3) {
            Image(systemName: item.symbol)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(item.severity < .critical ? item.severity.tint : titleInk)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(titleInk)
                if let detail = item.detail {
                    Text(detail)
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(item.severity == .alarmsOff ? P.onFill : P.inkMuted)
                .accessibilityHidden(true)
        }
        .noticeGround(item.severity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension DeviceNotice.Severity {
    var tint: Color {
        switch self {
        case .alarmsOff, .critical: return P.statusCritical
        case .warning: return P.statusWarning
        case .info: return P.inkMuted
        }
    }

    fileprivate var fill: Color {
        switch self {
        case .alarmsOff: return tint
        case .critical, .warning: return tint.opacity(0.16)
        case .info: return tint.opacity(0.12)
        }
    }
}

extension View {
    /// The tinted ground every notice on Now shares.
    func noticeGround(_ severity: DeviceNotice.Severity) -> some View {
        let shape = RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous)
        return padding(LoopDesign.Space.s3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(severity.fill, in: shape)
            .overlay(shape.strokeBorder(severity.tint.opacity(severity == .info ? 0 : 0.45), lineWidth: 1))
    }
}

/// Lays its children out left to right and starts a new line when the next one won't fit.
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map { $0.height }.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
                x += min(size.width, bounds.width) + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let itemWidth = min(size.width, width)
            if !row.indices.isEmpty && row.width + spacing + itemWidth > width {
                rows.append(row)
                row = Row()
            }
            row.width += (row.indices.isEmpty ? 0 : spacing) + itemWidth
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: - Loop status sheet

/// What the Loop pill opens: whether Loop is adjusting insulin, when it last ran, what went wrong if the last run
/// failed, and each of its runs over the last two hours, so a gap or a run of failures shows at a glance. The words
/// are Loop's own status copy.
struct LoopStatusSheet: View {
    let viewModel: LoopStatusModalViewModel
    let provider: LoopHistoryProvider
    /// What has gone wrong since Loop last completed, if anything.
    let lastError: () async -> Error?
    let retry: () async -> Void
    let openSettings: () -> Void
    let done: () -> Void

    @Environment(\.appName) private var appName
    @Environment(\.loopStatusColorPalette) private var loopStatusColors
    @State private var runs: [LoopHistoryMath.LoopRun]?
    @State private var problem: LoopProblem?
    @State private var retrying = false
    @State private var now = Date()

    private static let slot: TimeInterval = 5 * 60
    private static let slots = 24

    private var deviceIssue: Bool {
        viewModel.isCGMInoperable || viewModel.isPumpInoperable || viewModel.hasBluetoothIssue
    }

    var body: some View {
        let copy = viewModel.copy(appName: appName)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LoopDesign.Space.s6) {
                    HStack(alignment: .center, spacing: LoopDesign.Space.s4) {
                        LoopCircleView(closedLoop: viewModel.loopIconClosed, freshness: viewModel.freshness, deviceIssue: deviceIssue)
                            .environment(\.loopStatusColorPalette, loopStatusColors)
                            .frame(width: 56, height: 56)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(copy.title)
                                .font(LoopDesign.Typeface.headline)
                                .foregroundStyle(P.ink)
                                .accessibilityAddTraits(.isHeader)
                            if let last = viewModel.lastLoopCompleted {
                                Text(lastRunText(last))
                                    .font(LoopDesign.Typeface.subhead)
                                    .foregroundStyle(viewModel.freshness == .fresh ? P.inkMuted : P.criticalInk)
                            }
                        }
                    }
                    if let problem {
                        problemCard(problem)
                    }
                    runStrip
                    Text(copy.message)
                        .font(LoopDesign.Typeface.body)
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if copy.message.contains(viewModel.localizedSettingsWord) {
                        Button(action: openSettings) {
                            Text(NSLocalizedString("Open Settings", comment: "Loop status sheet button that opens Loop's settings"))
                                .font(LoopDesign.Typeface.subhead.weight(.semibold))
                                .foregroundStyle(P.accentInk)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(P.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(LoopDesign.Space.s4)
            }
            .background(P.surface)
            .navigationTitle(NSLocalizedString("Loop", comment: "Title of the Loop status sheet opened from the Loop pill on the Now screen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("Done", comment: "Button to close the Loop status sheet"), action: done)
                }
            }
        }
        .task { await load() }
        // A retry only asks the devices for new data. Loop runs when it arrives, so the sheet follows along.
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated)) { _ in
            Task { await load() }
        }
    }

    private func load() async {
        now = Date()
        viewModel.ago = viewModel.lastLoopCompleted.map { now.timeIntervalSince($0) }
        problem = await lastError().map(LoopProblem.init)
        let start = now.addingTimeInterval(-Double(Self.slots) * Self.slot)
        runs = (try? await provider.loopRuns().runs.filter { $0.date >= start }) ?? []
    }

    private func problemCard(_ problem: LoopProblem) -> some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s1) {
                Text(NSLocalizedString("The last run failed", comment: "Loop status sheet: title over the error from Loop's last run"))
                    .font(LoopDesign.Typeface.headline)
                Text(problem.summary)
                    .font(LoopDesign.Typeface.body)
                if let advice = problem.advice {
                    Text(advice)
                        .font(LoopDesign.Typeface.subhead)
                }
            }
            .foregroundStyle(P.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Button {
                Task {
                    retrying = true
                    await retry()
                    await load()
                    retrying = false
                }
            } label: {
                if retrying {
                    ProgressView()
                } else {
                    Text(NSLocalizedString("Retry", comment: "The button text for attempting a manual loop"))
                }
            }
            .buttonStyle(.loopAction())
            .disabled(retrying)
        }
        .noticeGround(viewModel.freshness == .stale ? .critical : .warning)
    }

    private func lastRunText(_ last: Date) -> String {
        guard let ago = viewModel.lastLoopCompletedFormattedTime, (viewModel.ago ?? 0) >= 60 else {
            return String(format: NSLocalizedString("Last ran at %1$@", comment: "Loop status sheet: when Loop last completed a run, under a minute ago. (1: time of day)"), LoopFormat.time(last))
        }
        return String(format: NSLocalizedString("Last ran at %1$@, %2$@", comment: "Loop status sheet: when Loop last completed a run. (1: time of day; 2: how long ago, e.g. 3 min ago)"), LoopFormat.time(last), ago)
    }

    /// One mark per five minutes: green where a run completed, red where one failed, empty where none ran.
    private var runStrip: some View {
        let start = now.addingTimeInterval(-Double(Self.slots) * Self.slot)
        let marks: [Bool?] = (0..<Self.slots).map { index in
            let from = start.addingTimeInterval(Double(index) * Self.slot)
            let inSlot = (runs ?? []).filter { $0.date >= from && $0.date < from.addingTimeInterval(Self.slot) }
            if inSlot.isEmpty { return nil }
            return inSlot.contains { $0.succeeded }
        }
        let completed = marks.filter { $0 == true }.count
        return VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            HStack(alignment: .firstTextBaseline) {
                Text(NSLocalizedString("Last 2 hours", comment: "Loop status sheet: title over the strip of Loop's runs in the last two hours"))
                    .font(LoopDesign.Typeface.subhead.weight(.semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                if runs != nil {
                    Text(String(format: NSLocalizedString("%1$lld of %2$lld runs completed", comment: "Loop status sheet: how many five-minute slots in the last two hours had a completed Loop run. (1: completed; 2: slots, 24)"), completed, Self.slots))
                        .font(LoopDesign.Typeface.footnote.monospacedDigit())
                        .foregroundStyle(P.inkMuted)
                }
            }
            HStack(spacing: 3) {
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    Capsule()
                        .fill(mark == true ? P.statusAutomated : mark == false ? P.statusCritical : P.inkMuted.opacity(0.3))
                        .frame(height: mark == nil ? 6 : 28)
                        .frame(maxWidth: .infinity, maxHeight: 28, alignment: .bottom)
                }
            }
            .redacted(reason: runs == nil ? .placeholder : [])
            HStack {
                Text(LoopFormat.time(start))
                Spacer()
                Text(NSLocalizedString("now", comment: "Prediction chart x-axis label marking the current time"))
            }
            .font(LoopDesign.Typeface.caption)
            .foregroundStyle(P.inkMuted)
        }
        .padding(LoopDesign.Space.s4)
        .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: NSLocalizedString("%1$lld of %2$lld runs completed", comment: "Loop status sheet: how many five-minute slots in the last two hours had a completed Loop run. (1: completed; 2: slots, 24)"), completed, Self.slots))
    }
}
