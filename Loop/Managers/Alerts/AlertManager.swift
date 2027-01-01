//
//  AlertManager.swift
//  Loop
//
//  Created by Rick Pasetto on 4/9/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import LoopKit
import UIKit
import Combine

protocol AlertManagerResponder: AnyObject {
    /// Method for our Handlers to call to kick off alert response.  Differs from AlertResponder because here we need the whole `Identifier`.
    @MainActor
    func acknowledgeAlert(identifier: Alert.Identifier) async throws
    func userDidSelectAction(alertIdentifier: Alert.Identifier, actionIdentifier: String) async throws
}

public enum AlertUserNotificationUserInfoKey: String {
    case alert, alertTimestamp
}

/// A sink that renders Loop's alerts somewhere beyond the phone — such as a
/// watch plugin that buzzes and shows them. Registered with `addAlertForwarder`
/// and called from the same fan-out as the modal and notification schedulers, so
/// it receives the `muted` determination Loop uses for notification sound. That
/// determination covers critical alerts too: Loop's mute delivers them at volume 0.
@MainActor
protocol AlertForwarder: AnyObject {
    func alertManager(_ manager: AlertManager, didIssueAlert alert: Alert, muted: Bool)
    func alertManager(_ manager: AlertManager, didRetractAlertWithIdentifier identifier: Alert.Identifier)
}

/// Main (singleton-ish) class that is responsible for:
/// - managing the different targets (handlers) that will post alerts
/// - managing the different responders that might acknowledge the alert
/// - serializing alerts to storage
/// - etc.
@MainActor
public final class AlertManager {
    nonisolated
    private static let soundsDirectoryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).last!.appendingPathComponent("Sounds")

    private let log = DiagnosticLog(category: "AlertManager")

    static let managerIdentifier = "Loop"

    private var responders: [String: Weak<AlertResponder>] = [:]
    private var soundVendors: [String: Weak<AlertSoundVendor>] = [:]

    private struct WeakAlertForwarder { weak var value: AlertForwarder? }
    private var alertForwarders: [WeakAlertForwarder] = []

    private enum DeferredAction {
        case issue(Alert)
        case retract(Alert.Identifier)
    }

    // Defer issuance of new alerts until playback is done, in the order they arrive
    private var deferredActions: [DeferredAction] = []
    private var playbackFinished: Bool

    private let fileManager: FileManager
    private let alertPresenter: AlertPresenter

    private var modalAlertScheduler: InAppModalAlertScheduler!
    private var userNotificationAlertScheduler: UserNotificationAlertScheduler
    private var unsafeNotificationPermissionsAlertController: UIAlertController?
    private let criticalAlertAudioPlayer = CriticalAlertAudioPlayer()
    private let criticalAlertAlarmScheduler = CriticalAlertAlarmScheduler()
    var alertMuter: AlertMuter

    /// Non-critical alerts that should play their sound in-app, through the silent switch and Focus.
    var playsThroughSilent: (Alert) -> Bool = { _ in false }
    /// Non-critical alerts that ring as an AlarmKit alarm until acknowledged, when alarms are allowed.
    var soundsUntilAcknowledged: (Alert) -> Bool = { _ in false }

    let alertStore: AlertStore

    private let bluetoothPoweredOffIdentifier = Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: "bluetoothPoweredOff")
    static let bluetoothPoweredOffAlertDelay = TimeInterval(minutes: 10)

    var analyticsServicesManager: AnalyticsServicesManager

    lazy private var cancellables = Set<AnyCancellable>()

    // For testing
    var getCurrentDate = { return Date() }
    
    init(alertPresenter: AlertPresenter,
         modalAlertPresenter: AlertPresenter? = nil,
         modalAlertScheduler: InAppModalAlertScheduler? = nil,
         userNotificationAlertScheduler: UserNotificationAlertScheduler,
         fileManager: FileManager = FileManager.default,
         alertStore: AlertStore? = nil,
         expireAfter: TimeInterval = 24 /* hours */ * 60 /* minutes */ * 60 /* seconds */,
         bluetoothProvider: BluetoothProvider,
         analyticsServicesManager: AnalyticsServicesManager,
         preventIssuanceBeforePlayback: Bool = true
    ) {
        self.fileManager = fileManager
        self.analyticsServicesManager = analyticsServicesManager
        playbackFinished = !preventIssuanceBeforePlayback
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        let alertStoreDirectory = documentsDirectory?.appendingPathComponent("AlertStore")
        if let alertStoreDirectory = alertStoreDirectory {
            do {
                try fileManager.ensureDirectoryExists(at: alertStoreDirectory, with: FileProtectionType.completeUntilFirstUserAuthentication)
                log.debug("AlertStore directory ensured")
            } catch {
                log.error("Could not create AlertStore directory: %@", error.localizedDescription)
            }
        }
        self.alertStore = alertStore ?? AlertStore(storageDirectoryURL: alertStoreDirectory, expireAfter: expireAfter)
        self.alertPresenter = alertPresenter
        self.alertMuter = AlertMuter(configuration: UserDefaults.standard.alertMuterConfiguration)
        self.userNotificationAlertScheduler = userNotificationAlertScheduler
        self.modalAlertScheduler = modalAlertScheduler ?? InAppModalAlertScheduler(alertPresenter: modalAlertPresenter ?? alertPresenter, alertManagerResponder: self)

        bluetoothProvider.addBluetoothObserver(self, queue: .main)

        // Let the AlarmKit critical-alarm Stop button acknowledge the matching
        // Loop alert (CriticalAlertAlarmScheduler routes the tap through this).
        Task { @MainActor in
            CriticalAlertAcknowledgementBridge.shared.setHandler { [weak self] identifier in
                try? await self?.acknowledgeAlert(identifier: identifier)
            }
        }

        NotificationCenter.default.publisher(for: .LoopCycleCompleted)
            .sink { [weak self] publisher in
                if let loopDataManager = publisher.object as? LoopDataManager {
                    Task { @MainActor in
                        let manualTempBasalRunning = loopDataManager.deliveryDelegate?.isManualTempBasalRunning == true
                        await self?.loopDidComplete(manualTempBasalRunning ? nil : loopDataManager.lastLoopCompleted)
                    }
                }
            }
            .store(in: &cancellables)

        alertMuter.$configuration
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .dropFirst()
            .sink(receiveValue: rescheduleMutedAlerts)
            .store(in: &cancellables)
    }

    public func addAlertResponder(managerIdentifier: String, alertResponder: AlertResponder) {
        responders[managerIdentifier] = Weak(alertResponder)
    }

    public func removeAlertResponder(managerIdentifier: String) {
        responders.removeValue(forKey: managerIdentifier)
    }

    public func addAlertSoundVendor(managerIdentifier: String, soundVendor: AlertSoundVendor) {
        soundVendors[managerIdentifier] = Weak(soundVendor)
        initializeSoundVendor(managerIdentifier, soundVendor)
    }

    public func removeAlertSoundVendor(managerIdentifier: String) {
        soundVendors.removeValue(forKey: managerIdentifier)
    }

    func addAlertForwarder(_ forwarder: AlertForwarder) {
        alertForwarders.removeAll { $0.value == nil || $0.value === forwarder }
        alertForwarders.append(WeakAlertForwarder(value: forwarder))
    }

    // MARK: - Bluetooth alerts

    private func onBluetoothPermissionDenied() {
        log.default("Bluetooth permission denied")
        let title = NSLocalizedString("Bluetooth Unavailable Alert", comment: "Bluetooth unavailable alert title")
        let body = NSLocalizedString("Loop has detected an issue with your Bluetooth settings, and will not work successfully until Bluetooth is enabled. You will not receive glucose readings, or be able to bolus.", comment: "Bluetooth unavailable alert body.")
        let content = Alert.Content(title: title,
                                      body: body,
                                      acknowledgeActionButtonLabel: NSLocalizedString("Dismiss", comment: "Default alert dismissal"))
        Task {
            await issueAlert(Alert(identifier: bluetoothPoweredOffIdentifier, foregroundContent: content, backgroundContent: content, trigger: .immediate))
        }
    }

    private func onBluetoothPoweredOn() {
        log.default("Bluetooth powered on")
        Task {
            await retractAlert(identifier: bluetoothPoweredOffIdentifier)
        }
    }

    private func onBluetoothPoweredOff() {
        log.default("Bluetooth powered off")
        let title = NSLocalizedString("Bluetooth Off Alert", comment: "Bluetooth off alert title")
        let bgBody = NSLocalizedString("Loop will not work successfully until Bluetooth is enabled. You will not receive glucose readings, or be able to bolus.", comment: "Bluetooth off background alert body.")
        let bgcontent = Alert.Content(title: title,
                                      body: bgBody,
                                      acknowledgeActionButtonLabel: NSLocalizedString("Dismiss", comment: "Default alert dismissal"))
        let fgBody = NSLocalizedString("Turn on Bluetooth to receive alerts, alarms or sensor glucose readings.", comment: "Bluetooth off foreground alert body")
        let fgcontent = Alert.Content(title: title,
                                      body: fgBody,
                                      acknowledgeActionButtonLabel: NSLocalizedString("Dismiss", comment: "Default alert dismissal"))
        Task {
            await issueAlert(Alert(identifier: bluetoothPoweredOffIdentifier,
                             foregroundContent: fgcontent,
                             backgroundContent: bgcontent,
                             trigger: .delayed(interval: Self.bluetoothPoweredOffAlertDelay),
                             interruptionLevel: .timeSensitive))
        }
    }

    // MARK: - Loop Not Running alerts

    func loopDidComplete(_ lastLoopDate: Date? = nil) async {
        // use now if there is no lastLoopDate
        await rescheduleLoopNotRunningNotifications(lastLoopDate ?? Date())
        await reportDisplayedScheduledAlerts()
    }

    private func reportDisplayedScheduledAlerts() async {
        let now = getCurrentDate()
        let start = UserDefaults.standard.scheduledAlertsReportedThrough ?? now
        UserDefaults.standard.scheduledAlertsReportedThrough = now
        guard start < now, let alerts = try? await alertStore.lookupScheduledAlertsDue(after: start, through: now) else {
            return
        }
        for alert in alerts {
            analyticsServicesManager.didDisplayAlert(identifier: alert.identifier.value, interruptionLevel: alert.interruptionLevel, scheduled: true)
        }
    }

    private func rescheduleLoopNotRunningNotifications() {
        Task {
            guard let lastLoopDate = getLastLoopDate() else { return }
            await rescheduleLoopNotRunningNotifications(lastLoopDate)
        }
    }

    func rescheduleLoopNotRunningNotifications(_ lastLoopDate: Date) async {
        await clearLoopNotRunningNotifications()
        await scheduleLoopNotRunningNotifications(lastLoopDate)
    }

    func scheduleLoopNotRunningNotifications(_ lastLoopDate: Date) async {
        // Give a little extra time for a loop-in-progress to complete
        let gracePeriod = TimeInterval(minutes: 0.5)

        var scheduledNotifications: [StoredLoopNotRunningNotification] = []

        for (minutes, isCritical) in [(20.0, false), (40.0, false), (60.0, true), (120.0, true)] {
            let warningInterval = TimeInterval(minutes: minutes)
            let timeUntilNotification = lastLoopDate.addingTimeInterval(warningInterval).timeIntervalSinceNow
            guard timeUntilNotification >= 0 else { break }

            let formatter = DateComponentsFormatter()
            formatter.maximumUnitCount = 1
            formatter.allowedUnits = [.hour, .minute]
            formatter.unitsStyle = .full

            let notificationContent = UNMutableNotificationContent()
            if let failureIntervalString = formatter.string(from: warningInterval)?.localizedLowercase {
                notificationContent.body = String(format: NSLocalizedString("Loop has not completed successfully in %@", comment: "The notification alert describing a long-lasting loop failure. The substitution parameter is the time interval since the last loop"), failureIntervalString)
            }

            notificationContent.title = NSLocalizedString("Loop Failure", comment: "The notification title for a loop failure")
            let shouldMuteAlert = alertMuter.shouldMuteAlert(scheduledAt: timeUntilNotification)
            if isCritical, FeatureFlags.criticalAlertsEnabled {
                notificationContent.interruptionLevel = .critical
                notificationContent.sound = shouldMuteAlert ? .defaultCriticalSound(withAudioVolume: 0.0) : .defaultCritical
            } else {
                notificationContent.interruptionLevel = .timeSensitive
                notificationContent.sound = shouldMuteAlert ? nil : .default
            }
            notificationContent.categoryIdentifier = LoopNotificationCategory.loopNotRunning.rawValue
            notificationContent.threadIdentifier = LoopNotificationCategory.loopNotRunning.rawValue

            let trigger = UNTimeIntervalNotificationTrigger(
                timeInterval: timeUntilNotification + gracePeriod,
                repeats: false
            )


            let request = UNNotificationRequest(
                identifier: "\(LoopNotificationCategory.loopNotRunning.rawValue)\(warningInterval)",
                content: notificationContent,
                trigger: trigger
            )

            if let nextTriggerDate = trigger.nextTriggerDate() {
                let scheduledNotification = StoredLoopNotRunningNotification(
                    alertAt: nextTriggerDate,
                    title: notificationContent.title,
                    body: notificationContent.body,
                    isCritical: isCritical)
                scheduledNotifications.append(scheduledNotification)
            }
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                self.log.error("Error scheduling loop not running notification %{public}@", String(describing: error))
            }
        }
        UserDefaults.appGroup?.loopNotRunningNotifications = scheduledNotifications
    }

    func inferDeliveredLoopNotRunningNotifications() async {
        // Infer that any past alerts have been delivered at this point
        let now = getCurrentDate()
        var stillPendingNotifications = [StoredLoopNotRunningNotification]()
        for notification in UserDefaults.appGroup?.loopNotRunningNotifications ?? [] {
            if notification.alertAt < now {
                let alertIdentifier = Alert.Identifier(managerIdentifier: "Loop", alertIdentifier: "loopNotLooping")
                let content = Alert.Content(title: notification.title, body: notification.body, acknowledgeActionButtonLabel: "ios-notification-default")
                let interruptionLevel: Alert.InterruptionLevel = notification.isCritical ? .critical : .timeSensitive
                let alert = Alert(identifier: alertIdentifier, foregroundContent: nil, backgroundContent: content, trigger: .immediate, interruptionLevel: interruptionLevel)
                await recordIssued(alert: alert, at: notification.alertAt)
                analyticsServicesManager.didDisplayAlert(identifier: alertIdentifier.value, interruptionLevel: interruptionLevel, scheduled: true)
            } else {
                stillPendingNotifications.append(notification)
            }
        }
        UserDefaults.appGroup?.loopNotRunningNotifications = stillPendingNotifications
    }

    func clearLoopNotRunningNotifications() async {
        await inferDeliveredLoopNotRunningNotifications()

        // Clear out any existing not-running notifications
        let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
        let loopNotRunningIdentifiers = notifications.filter({
            $0.request.content.categoryIdentifier == LoopNotificationCategory.loopNotRunning.rawValue
        }).map({
            $0.request.identifier
        })

        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: loopNotRunningIdentifiers)
    }

    private func getLastLoopDate() -> Date? {
        ExtensionDataManager.lastLoopCompleted
    }

    // MARK: - Rescheduling Muted Alerts

    func rescheduleMutedAlerts(_ newValue: AlertMuter.Configuration) {
        UserDefaults.standard.alertMuterConfiguration = newValue
        rescheduleLoopNotRunningNotifications()

        Task {
            await rescheduleDelayedOrRepeatingAlerts()
        }
    }

    func rescheduleDelayedOrRepeatingAlerts() async {
        do {
            let persistedAlerts = try await lookupAllPendingDelayedOrRepeatingAlerts()
            // Triggers hold the time left from now. A delayed alert whose time has passed was already shown
            for persistedAlert in persistedAlerts where persistedAlert.alert.trigger != .immediate {
                await self.rescheduleAlertWithSchedulers(persistedAlert.alert, issuedDate: Date())
            }
        } catch {
            self.log.error("error looking up all delayed or repeating alerts: %{public}@", String(describing: error))
        }
    }

}

// MARK: AlertManagerResponder implementation

extension AlertManager: AlertManagerResponder {
    func userDidSelectAction(alertIdentifier: Alert.Identifier, actionIdentifier: String) async throws {
        if let responder = responders[alertIdentifier.managerIdentifier]?.value {
            do {
                let storedAlert = try await alertStore.lookupAllMatching(identifier: alertIdentifier, limit: 1).first

                if let storedAlert,
                   let alert = try? Alert(from: storedAlert, adjustedForStorageTime: false)
                {
                    try await responder.handleAlertAction(actionIdentifier: actionIdentifier, from: alert)
                } else {
                    log.error("Unable to get preset name from stored alert: %{public}@", String(describing: storedAlert))
                }
            } catch {
                log.error("Unable to fetch alert for preset action: %{public}@, ${public}@", String(describing: alertIdentifier), String(describing: error))
            }
        }

        try await acknowledgeAlert(identifier: alertIdentifier);
    }
    
    func acknowledgeAlert(identifier: Alert.Identifier) async throws {
        self.log.default("acknowledgeAlert called for identifier %{public}@", String(describing: identifier))
        analyticsServicesManager.didAcknowledgeAlert()
        if let responder = responders[identifier.managerIdentifier]?.value {
            do {
                try await responder.acknowledgeAlert(alertIdentifier: identifier.alertIdentifier)
            } catch {
                await self.presentAcknowledgementFailedAlert(error: error)
            }
        }
        userNotificationAlertScheduler.alertWasAcknowledged(identifier: identifier)
        await modalAlertScheduler.removePresentedAlert(identifier: identifier)
        criticalAlertAlarmScheduler.cancelAlarm(for: identifier)
        criticalAlertAudioPlayer.stop(for: identifier)
        try await alertStore.recordAcknowledgement(of: identifier)
    }


    func presentAcknowledgementFailedAlert(error: Error) async {
        let message: String
        if let localizedError = error as? LocalizedError {
            message = [localizedError.localizedDescription, localizedError.recoverySuggestion].compactMap({$0}).joined(separator: "\n\n")
        } else {
            message = String(format: NSLocalizedString("%1$@ is unable to clear the alert from your device", comment: "Message for alert shown when alert acknowledgement fails for a device, and the device does not provide a LocalizedError. (1: app name)"), Bundle.main.bundleDisplayName)
        }
        self.log.info("Alert acknowledgement failed: %{public}@", message)

        let alert = UIAlertController(
            title: NSLocalizedString("Unable To Clear Alert", comment: "Title for alert shown when alert acknowledgement fails"),
            message: message,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "Default action for alert when alert acknowledgment fails"), style: .default))

        await self.alertPresenter.present(alert, animated: true)
    }
}

// MARK: AlertIssuer implementation

extension AlertManager: AlertIssuer {

    public func issueAlert(_ alert: Alert) async {
        guard playbackFinished else {
            deferredActions.append(.issue(alert))
            return
        }
        await issueNow(alert)
    }

    private func issueNow(_ alert: Alert) async {
        if alert.trigger == .immediate {
            analyticsServicesManager.didDisplayAlert(identifier: alert.identifier.value, interruptionLevel: alert.interruptionLevel, scheduled: false)
        }
        scheduleAlertWithSchedulers(alert)
        await alertStore.recordIssued(alert: alert)
    }

    public func retractAlert(identifier: Alert.Identifier) async {
        log.default("retractAlert: %{public}@", String(describing: identifier))
        guard playbackFinished else {
            deferredActions.append(.retract(identifier))
            return
        }
        await retractNow(identifier: identifier)
    }

    private func retractNow(identifier: Alert.Identifier) async {
        await unscheduleAlertWithSchedulers(identifier: identifier)
        do {
            try await alertStore.recordRetraction(of: identifier)
        } catch {
            log.error("Unable to recordRetraction of %@: %@", String(describing: identifier), String(describing: error))
        }
    }

    private func replayAlert(_ alert: Alert) {

        if let unsafeNotificationPermissionsAlert = AlertPermissionsChecker.UnsafeNotificationPermissionAlert.allCases.first(where: { $0.alertIdentifier == alert.identifier }) {
            presentUnsafeNotificationPermissionsInAppAlert(unsafeNotificationPermissionsAlert)
        } else if alert.foregroundContent != nil {
            log.default("Scheduling modal alert during replay: %{public}@", String(describing: alert))
            modalAlertScheduler.scheduleAlert(alert)
        }
    }

    private func scheduleAlertWithSchedulers(_ alert: Alert, issuedDate: Date = Date()) {
        modalAlertScheduler.scheduleAlert(alert)
        let muted = alertMuter.shouldMuteAlert(alert, issuedDate: issuedDate)
        let ringsAsAlarm = !muted && ringsAsAlarm(alert)
        let inAppSound = muted || ringsAsAlarm ? nil : inAppSoundThroughSilent(for: alert)
        // The notification stays silent when the app plays the sound, so it isn't heard twice
        userNotificationAlertScheduler.scheduleAlert(alert, muted: muted || ringsAsAlarm || inAppSound != nil)
        if ringsAsAlarm {
            log.default("Ringing alarm until acknowledged for %{public}@", String(describing: alert.identifier))
            let soundName = alert.sound?.filename ?? "critical.caf"
            criticalAlertAlarmScheduler.scheduleAlarm(for: alert, onScheduleFailure: { [weak self] in
                self?.criticalAlertAudioPlayer.play(soundNamed: soundName, boostVolume: false, for: alert.identifier)
            })
        }
        if let inAppSound {
            log.default("Playing %{public}@ through silent mode for %{public}@", inAppSound, String(describing: alert.identifier))
            criticalAlertAudioPlayer.play(soundNamed: inAppSound, boostVolume: false, for: alert.identifier)
        }
        playCriticalAlertAudioFallbackIfNeeded(for: alert, muted: muted, issuedDate: issuedDate)
        for forwarder in alertForwarders.compactMap(\.value) {
            forwarder.alertManager(self, didIssueAlert: alert, muted: muted)
        }
    }

    private func ringsAsAlarm(_ alert: Alert) -> Bool {
        guard alert.interruptionLevel != .critical, case .immediate = alert.trigger, alert.sound != nil else {
            return false
        }
        return soundsUntilAcknowledged(alert) && criticalAlertAlarmScheduler.isAuthorizedAndAvailable
    }

    private func inAppSoundThroughSilent(for alert: Alert) -> String? {
        guard alert.interruptionLevel != .critical, case .immediate = alert.trigger, playsThroughSilent(alert) else {
            return nil
        }
        guard case .sound(let name) = alert.sound else {
            return nil
        }
        return name
    }

    private func unscheduleAlertWithSchedulers(identifier: Alert.Identifier) async {
        await modalAlertScheduler.unscheduleAlert(identifier: identifier)
        userNotificationAlertScheduler.unscheduleAlert(identifier: identifier)
        criticalAlertAlarmScheduler.cancelAlarm(for: identifier)
        criticalAlertAudioPlayer.stop(for: identifier)
        for forwarder in alertForwarders.compactMap(\.value) {
            forwarder.alertManager(self, didRetractAlertWithIdentifier: identifier)
        }
    }

    /// When the system can't deliver a true Critical Alert (no
    /// entitlement at build time, or the user disabled the permission),
    /// fall back to playing the alert sound through AVAudioPlayer so the
    /// silent switch / Focus / DND don't suppress it. The UNNotification
    /// is still scheduled in parallel for the visual.
    private func playCriticalAlertAudioFallbackIfNeeded(for alert: Alert, muted: Bool, issuedDate: Date) {
        guard alert.interruptionLevel == .critical else { return }
        guard !muted else { return }
        // Only relevant when the trigger is immediate. Delayed/repeating
        // alerts go through the UNNotification system at fire time; the
        // audio fallback would be too eager to play here.
        switch alert.trigger {
        case .immediate: break
        case .delayed, .repeating: return
        }
        // Compile-time gate is enough for the DIY case (no entitlement
        // in the binary at all). For builds that DO ship with the
        // entitlement, the system delivers a true Critical Alert and
        // this fallback never runs — even if the user has disabled the
        // permission at runtime, the visual notification still surfaces
        // and audio handling is the user's choice via Settings.
        guard !FeatureFlags.criticalAlertsEnabled else { return }
        // Prefer AlarmKit on iOS 26+ (authorized): a system-rendered alarm
        // that breaks through silent/Focus/DND far more reliably than driving
        // the system volume ourselves. Fall back to the AVAudioPlayer + volume
        // hack when AlarmKit is unavailable (iOS < 26) or unauthorized.
        let soundName = alert.sound?.filename ?? "critical.caf"
        if criticalAlertAlarmScheduler.scheduleAlarm(for: alert, onScheduleFailure: { [weak self] in
            self?.log.default("AlarmKit scheduling failed for %@; playing audio fallback", String(describing: alert.identifier))
            self?.criticalAlertAudioPlayer.play(soundNamed: soundName, for: alert.identifier)
        }) {
            log.default("Scheduled AlarmKit alarm for critical alert %@ (no entitlement or user-disabled)", String(describing: alert.identifier))
            return
        }
        log.default("Playing audio fallback for critical alert %@ with sound %@ (no entitlement or user-disabled)", String(describing: alert.identifier), soundName)
        criticalAlertAudioPlayer.play(soundNamed: soundName, for: alert.identifier)
    }

    private func rescheduleAlertWithSchedulers(_ alert: Alert, issuedDate: Date) async {
        await unscheduleAlertWithSchedulers(identifier: alert.identifier)
        scheduleAlertWithSchedulers(alert, issuedDate: issuedDate)
    }
}

// MARK: Sound Support

extension AlertManager {

    nonisolated
    public static func soundURL(for alert: Alert) -> URL? {
        return soundURL(managerIdentifier: alert.identifier.managerIdentifier, sound: alert.sound)
    }

    nonisolated
    private static func soundURL(managerIdentifier: String, sound: Alert.Sound?) -> URL? {
        guard let soundFileName = sound?.filename else { return nil }

        // Seems all the sound files need to be in the sounds directory, so we namespace the filenames
        return soundsDirectoryURL.appendingPathComponent("\(managerIdentifier)-\(soundFileName)")
    }

    private func initializeSoundVendor(_ managerIdentifier: String, _ soundVendor: AlertSoundVendor) {
        let sounds = soundVendor.getSounds()
        guard let baseURL = soundVendor.getSoundBaseURL(), !sounds.isEmpty else {
            return
        }
        do {
            try fileManager.createDirectory(at: AlertManager.soundsDirectoryURL, withIntermediateDirectories: true, attributes: nil)
            for sound in sounds {
                if let fromFilename = sound.filename,
                    let toURL = AlertManager.soundURL(managerIdentifier: managerIdentifier, sound: sound) {
                    try fileManager.copyIfNewer(from: baseURL.appendingPathComponent(fromFilename), to: toURL)
                }
            }
        } catch {
            log.error("Unable to copy sound files from soundVendor %@: %@", managerIdentifier, String(describing: error))
        }
    }

}

// MARK: Alert Playback

extension AlertManager {

    func playbackAlertsFromPersistence() async {
        guard !playbackFinished else { return }
        await playbackAlertsFromAlertStore()
    }

    private func playbackAlertsFromAlertStore() async {
        do {
            let alerts = try await alertStore.lookupAllUnacknowledgedUnretracted()
            alerts.forEach { alert in
                do {
                    if let alert = try Alert(from: alert, adjustedForStorageTime: true) {
                        self.replayAlert(alert)
                    }
                } catch {
                    self.log.error("Error decoding alert from persistent storage: %@", error.localizedDescription)
                }
            }
        } catch {
            self.log.error("Could not fetch unacknowledged alerts: %@", error.localizedDescription)
        }
        do {
            let alerts = try await alertStore.lookupAllAcknowledgedUnretractedRepeatingAlerts()
            alerts.forEach { alert in
                do {
                    if let alert = try Alert(from: alert, adjustedForStorageTime: true) {
                        self.replayAlert(alert)
                    }
                } catch {
                    self.log.error("Error decoding alert from persistent storage: %@", error.localizedDescription)
                }
            }
        } catch {
            self.log.error("Could not fetch acknowledged unretracted repeating alerts: %@", error.localizedDescription)
        }
        // Alerts issued or retracted while this runs join the end of the queue
        while !deferredActions.isEmpty {
            switch deferredActions.removeFirst() {
            case .issue(let alert):
                await issueNow(alert)
            case .retract(let identifier):
                await retractNow(identifier: identifier)
            }
        }
        playbackFinished = true
    }
}

// MARK: Alert storage access
extension AlertManager {

    func generateDiagnosticReport() async -> String {
        let startDate = Date() - .days(3.5) // Report the last 3 and half days of alerts
        let header = "## Alerts\n"
        do {
            let (_, objects) = try await alertStore.executeQuery(since: startDate, limit: 100, ascending: false)
            let encoder = JSONEncoder()
            let report = header + objects.map { object in
                return """
                **\(object.title ?? "??")**

                * identifier: \(object.identifier.value)
                * issued: \(object.issuedDate)
                * acknowledged: \(object.acknowledgedDate?.description ?? "n/a")
                * retracted: \(object.retractedDate?.description ?? "n/a")
                * trigger: \(object.trigger)
                * interruptionLevel: \(object.interruptionLevel)
                * foregroundContent: \((try? encoder.encodeToStringIfPresent(object.foregroundContent)) ?? "n/a")
                * backgroundContent: \((try? encoder.encodeToStringIfPresent(object.backgroundContent)) ?? "n/a")
                * sound: \((try? encoder.encodeToStringIfPresent(object.sound)) ?? "n/a")
                * metadata: \((try? encoder.encodeToStringIfPresent(object.metadata)) ?? "n/a")

                """
            }.joined(separator: "\n")
            return report
        } catch {
            return header
        }
    }
}

// MARK: PersistedAlertStore
extension AlertManager: PersistedAlertStore {
    public func doesIssuedAlertExist(identifier: LoopKit.Alert.Identifier) async throws -> Bool {
        let storedAlerts = try await alertStore.lookupAllMatching(identifier: identifier)
        return !storedAlerts.isEmpty
    }
    
    public func lookupAllUnretracted(managerIdentifier: String) async throws -> [LoopKit.PersistedAlert] {
        let alerts = try await alertStore.lookupAllUnretracted(managerIdentifier: managerIdentifier)
        return try alerts.compactMap {
            if let alert = try Alert(from: $0, adjustedForStorageTime: false) {
                return PersistedAlert(
                    alert: alert,
                    issuedDate: $0.issuedDate,
                    retractedDate: $0.retractedDate,
                    acknowledgedDate: $0.acknowledgedDate
                )
            } else {
                return nil
            }
        }
    }
    
    public func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [LoopKit.PersistedAlert] {
        let alerts = try await alertStore.lookupAllUnacknowledgedUnretracted(managerIdentifier: managerIdentifier)
        let result = try alerts.compactMap {
            if let alert = try Alert(from: $0, adjustedForStorageTime: false) {
                return PersistedAlert(
                    alert: alert,
                    issuedDate: $0.issuedDate,
                    retractedDate: $0.retractedDate,
                    acknowledgedDate: $0.acknowledgedDate
                )
            } else {
                return nil
            }
        }
        return result
    }

    private func lookupAllPendingDelayedOrRepeatingAlerts() async throws -> [PersistedAlert] {
        // the interval provided is not used in the search. Just the trigger stored type value
        let alerts = try await alertStore.lookupAllUnacknowledgedUnretracted(filteredByTriggers: [Alert.Trigger.delayed(interval: 0).storedType, Alert.Trigger.repeating(repeatInterval: 0).storedType])
        return try alerts.compactMap {
            if let alert = try Alert(from: $0, adjustedForStorageTime: true) {
                return PersistedAlert(
                    alert: alert,
                    issuedDate: $0.issuedDate,
                    retractedDate: $0.retractedDate,
                    acknowledgedDate: $0.acknowledgedDate
                )
            } else {
                return nil
            }
        }
    }

    public func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {
        try await alertStore.recordRetractedAlert(alert, at: date)
    }

    private func recordIssued(alert: Alert, at date: Date = Date()) async {
        await alertStore.recordIssued(alert: alert, at: date)
    }
}

// MARK: Extensions

fileprivate extension SyncAlertObject {
    var title: String? {
        return foregroundContent?.title ?? backgroundContent?.title
    }
}

extension FileManager {
    
    func ensureDirectoryExists(at url: URL, with protectionType: FileProtectionType? = nil) throws {
        try createDirectory(at: url, withIntermediateDirectories: true, attributes: protectionType.map { [FileAttributeKey.protectionKey: $0 ] })
        guard let protectionType = protectionType else {
            return
        }
        // double check protection type
        var attrs = try attributesOfItem(atPath: url.path)
        if attrs[FileAttributeKey.protectionKey] as? FileProtectionType != protectionType {
            attrs[FileAttributeKey.protectionKey] = protectionType
            try setAttributes(attrs, ofItemAtPath: url.path)
        }
    }
 
    func copyIfNewer(from fromURL: URL, to toURL: URL) throws {
        if fileExists(atPath: toURL.path) {
            // If the source file is newer, remove the old one, otherwise skip it.
            let toCreationDate = try toURL.fileCreationDate(self)
            let fromCreationDate = try fromURL.fileCreationDate(self)
            if fromCreationDate > toCreationDate {
                try removeItem(at: toURL)
            } else {
                return
            }
        }
        try copyItem(at: fromURL, to: toURL)
    }
}

fileprivate extension URL {

    func fileCreationDate(_ fileManager: FileManager) throws -> Date {
        return try fileManager.attributesOfItem(atPath: self.path)[.creationDate] as! Date
    }
}


// MARK: - BluetoothObserver
extension AlertManager: BluetoothObserver {
    public func bluetoothDidUpdateState(_ state: BluetoothState) {
        switch state {
        case .poweredOn:
            onBluetoothPoweredOn()
        case .poweredOff:
            onBluetoothPoweredOff()
        case .unauthorized:
            onBluetoothPermissionDenied()
        default:
            return
        }
    }
}

// MARK: - Issue/Retract Alert Permissions Warning
extension AlertManager: AlertPermissionsCheckerDelegate {
    func notificationsPermissions(requiresRiskMitigation: Bool, scheduledDeliveryEnabled: Bool, permissions: NotificationCenterSettingsFlags) {
        guard let unsafeNotificationAlert = AlertPermissionsChecker.UnsafeNotificationPermissionAlert(permissions: permissions) else {
            _ = issueOrRetract(
                alert: AlertPermissionsChecker.scheduledDeliveryEnabledAlert,
                condition: scheduledDeliveryEnabled,
                alreadyIssued: UserDefaults.standard.hasIssuedScheduledDeliveryEnabledAlert,
                setAlreadyIssued: {
                    UserDefaults.standard.hasIssuedScheduledDeliveryEnabledAlert = $0
                },
                issueHandler: { alert in
                    Task {
                        await self.issueAlert(alert)
                    }
                },
                retractionHandler: { alert in
                    Task {
                        await self.retractAlert(identifier: alert.identifier)
                    }
                }
            )
            
            return
        }
        
        _ = issueOrRetract(
            alert: unsafeNotificationAlert.alert,
            condition: requiresRiskMitigation,
            alreadyIssued: UserDefaults.standard.hasIssuedNotificationPermissionsAlert,
            setAlreadyIssued: {
                UserDefaults.standard.hasIssuedNotificationPermissionsAlert = $0
            },
            issueHandler: { alert in
                // in-app modal is presented with a button to navigate to settings
                self.presentUnsafeNotificationPermissionsInAppAlert(unsafeNotificationAlert)
                self.userNotificationAlertScheduler.scheduleAlert(
                    alert,
                    muted: self.alertMuter.shouldMuteAlert(alert)
                )
                Task {
                    await self.recordIssued(alert: alert)
                }
            },
            retractionHandler: { alert in
                // need to dismiss the in-app alert outside of the alert system
                Task {
                    do {
                        try await self.recordRetractedAlert(alert, at: Date())
                    } catch {
                        self.log.error("Error recording retracted alert: %{public}@", String(describing: error))
                    }
                    await self.dismissUnsafeNotificationPermissionsInAppAlert()
                }
            }
        )
    }

    private func issueOrRetract(alert: LoopKit.Alert,
                                condition: Bool,
                                alreadyIssued: Bool,
                                setAlreadyIssued: (Bool) -> Void,
                                issueHandler: @escaping (LoopKit.Alert) -> Void,
                                retractionHandler: @escaping (LoopKit.Alert) -> Void) -> Bool {

        if condition {
            if !alreadyIssued {
                issueHandler(alert)
                setAlreadyIssued(true)
            }
            return true
        } else {
            if alreadyIssued {
                setAlreadyIssued(false)
                retractionHandler(alert)
            }
            return false
        }
    }

    private func presentUnsafeNotificationPermissionsInAppAlert(_ alert: AlertPermissionsChecker.UnsafeNotificationPermissionAlert) {
        Task { @MainActor in
            let alertController = AlertPermissionsChecker.constructUnsafeNotificationPermissionsInAppAlert(alert: alert) { [weak self] alert in
                UserDefaults.standard.hasIssuedNotificationPermissionsAlert = false
                Task {
                    do {
                        try await self?.acknowledgeAlert(identifier: alert.alertIdentifier)
                    } catch {
                        self?.log.error("Error acknowledging alert: %{public}@", String(describing: error))
                    }
                }
            }

            await self.alertPresenter.present(alertController, animated: true)
            // this is called after the alert is presented
            unsafeNotificationPermissionsAlertController = alertController
        }
    }

    private func dismissUnsafeNotificationPermissionsInAppAlert() async {
        guard let alertController = unsafeNotificationPermissionsAlertController else { return }
        await alertPresenter.dismissAlert(alertController, animated: true)
        unsafeNotificationPermissionsAlertController = nil
    }
}

extension AlertManager {
    func presentLoopResetConfirmationAlert(confirmAction: @escaping (@escaping () -> Void) -> Void, cancelAction: @escaping () -> Void) async {
        let alert = UIAlertController(title: "Loop Reset Requested", message: "We've detected a Loop reset may be needed. Tapping confirm will reset Loop and quit the app.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Confirm", style: .default, handler: { _ in
            confirmAction() {
                fatalError("DEBUG: Resetting Loop")
            }
        }))
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel, handler: { _ in
            cancelAction()
        }))
        
        await alertPresenter.present(alert, animated: true)
    }
}

fileprivate extension UserDefaults {
    private enum Key: String {
        case hasIssuedNotificationPermissionsAlert = "com.loopkit.Loop.HasIssuedNotificationPermissionsAlert"
        case hasIssuedScheduledDeliveryEnabledAlert = "com.loopkit.Loop.HasIssuedScheduledDeliveryEnabledAlert"
        case alertMuterConfiguration = "com.loopkit.Loop.alertMuterConfiguration"
    }

    var hasIssuedNotificationPermissionsAlert: Bool {
        get {
            return object(forKey: Key.hasIssuedNotificationPermissionsAlert.rawValue) as? Bool ?? false
        }
        set {
            set(newValue, forKey: Key.hasIssuedNotificationPermissionsAlert.rawValue)
        }
    }

    var hasIssuedScheduledDeliveryEnabledAlert: Bool {
        get {
            return object(forKey: Key.hasIssuedScheduledDeliveryEnabledAlert.rawValue) as? Bool ?? false
        }
        set {
            set(newValue, forKey: Key.hasIssuedScheduledDeliveryEnabledAlert.rawValue)
        }
    }

    var alertMuterConfiguration: AlertMuter.Configuration {
        get {
            if let alertMuterConfigurationRawValue = object(forKey: Key.alertMuterConfiguration.rawValue) as? AlertMuter.Configuration.RawValue,
               let alertMuterConfiguration = AlertMuter.Configuration(rawValue: alertMuterConfigurationRawValue)
            {
                return alertMuterConfiguration
            } else {
                return AlertMuter().configuration
            }
        }
        set {
            set(newValue.rawValue, forKey: Key.alertMuterConfiguration.rawValue)
        }
    }
}
