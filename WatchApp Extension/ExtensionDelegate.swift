//
//  ExtensionDelegate.swift
//  WatchApp Extension
//
//  Created by Nathan Racklyeft on 8/29/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved.
//

import WatchConnectivity
import WatchKit
import HealthKit
import Intents
import os
import os.log
import UserNotifications
import LoopKit
import LoopCore
import ClockKit

class ExtensionDelegate: NSObject, WKApplicationDelegate {

    let log = OSLog(category: "ExtensionDelegate")

    /// The Sport Mode stack — built and used by ExtensionDelegate+PodLoan.swift.
    var stockLoopSession: StockLoopSession?
    /// Guards a second build while the first is in flight — ExtensionDelegate+PodLoan.swift.
    var stockLoopSessionStarting = false
    /// Loan messages that arrived before the stack was ready, replayed once it is —
    /// ExtensionDelegate+PodLoan.swift.
    var earlyLoanMessages: [[String: Any]] = []
    let earlyLoanMessagesLock = NSLock()

    private var observers: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []

    // WKApplication.shared().delegate is nil under the SwiftUI app lifecycle.
    private static var instance: ExtensionDelegate!

    static func shared() -> ExtensionDelegate {
        return instance
    }

    let loopManager = LoopDataManager.shared

    let usageRecorder = WatchUsageRecorder { summary in
        guard WCSession.default.activationState == .activated else {
            return false
        }
        WCSession.default.transferUserInfo(WatchUsageSummaryUserInfo(summary: summary).rawValue)
        return true
    }

    override init() {
        super.init()

        Self.instance = self
        podLoanRegisterSharedInstance()

        let session = WCSession.default
        session.delegate = self

        // It seems, according to [this sample code](https://developer.apple.com/library/prerelease/content/samplecode/QuickSwitch/Listings/QuickSwitch_WatchKit_Extension_ExtensionDelegate_swift.html#//apple_ref/doc/uid/TP40016647-QuickSwitch_WatchKit_Extension_ExtensionDelegate_swift-DontLinkElementID_8)
        // that WCSession activation and delegation and WKWatchConnectivityRefreshBackgroundTask don't have any determinism,
        // and that KVO is the "recommended" way to deal with it.
        observers.append(session.observe(\WCSession.activationState) { [weak self] (session, change) in
            self?.log.default("WCSession.applicationState did change to %d", session.activationState.rawValue)

            self?.log.default("WCSession.applicationState did change rootInterfaceController = %{public}@", String(describing: WKApplication.shared().rootInterfaceController))
            self?.log.default("WCSession.applicationState did change visibleInterfaceController = %{public}@", String(describing: WKApplication.shared().visibleInterfaceController))

            DispatchQueue.main.async {
                self?.completePendingConnectivityTasksIfNeeded()
            }
        })
        observers.append(session.observe(\WCSession.hasContentPending) { [weak self] (session, change) in
            self?.log.default("WCSession.hasContentPending did change to %d", session.hasContentPending)

            DispatchQueue.main.async {
                self?.loopManager.sendDidUpdateContextNotificationIfNecessary()
                self?.completePendingConnectivityTasksIfNeeded()
            }
        })

        notifications.append(NotificationCenter.default.addObserver(forName: LoopDataManager.didUpdateContextNotification, object: loopManager, queue: nil) { [weak self] (_) in
            DispatchQueue.main.async {
                self?.loopManagerDidUpdateContext()
            }
        })

        // At launch, so a relaunch for the CGM's Bluetooth link finds its central.
        _ = WatchCGMHost.shared

        // During a loan the glance complication shows the WATCH's loop: the glance's data is
        // republished at every landed cycle.
        notifications.append(NotificationCenter.default.addObserver(forName: WatchLoopManager.glanceDataDidUpdate, object: nil, queue: nil) { [weak self] (_) in
            DispatchQueue.main.async {
                guard let self, self.stockLoopSession?.loanController.isLoanActive == true else { return }
                GlanceComplicationPublisher.publish(from: self)
            }
        })

        session.activate()
    }

    deinit {
        for notification in notifications {
            NotificationCenter.default.removeObserver(notification)
        }
    }

    func applicationDidFinishLaunching() {
        podLoanDidFinishLaunching()
        UNUserNotificationCenter.current().delegate = self
        WatchAlertPresenter.registerCategories()
        if #available(watchOSApplicationExtension 5.0, *) {
            INRelevantShortcutStore.default.registerShortcuts()
        }
    }

    func applicationDidBecomeActive() {
        usageRecorder.didBecomeActive()

        if WCSession.default.activationState != .activated {
            WCSession.default.activate()
        }

        // Catch up when the app comes to the foreground (e.g. tapping a stale
        // complication). Otherwise glucose is only fetched during background
        // refresh tasks, so opening the app could show just the current point
        // and forecast with no history. Pull the latest context and backfill any
        // glucose we're missing.
        loopManager.requestContextUpdate()
        loopManager.requestGlucoseBackfillIfNecessary()

        podLoanDidBecomeActive()
    }

    func applicationWillResignActive() {
        usageRecorder.willResignActive()
        podLoanWillResignActive()
    }

    func handleUserActivity(_ userInfo: [AnyHashable: Any]?) {
        if userInfo?[CLKLaunchedTimelineEntryDateKey] != nil {
            usageRecorder.didLaunchFromComplication()
        }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        // watchOS can deliver a Bluetooth wake on CoreBluetooth's queue; everything below is main-only.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.handle(backgroundTasks) }
            return
        }
        loopManager.requestGlucoseBackfillIfNecessary()
        finish(Array(backgroundTasks))
    }

    /// Every task is finished, or held to be finished later: watchOS ends the app when one it handed
    /// over is released unfinished, and one wake can hand over several (a refresh and a phone message).
    func finish(_ backgroundTasks: [WKRefreshBackgroundTask]) {
        for task in backgroundTasks {
            switch task {
            case is WKApplicationRefreshBackgroundTask:
                log.default("Processing WKApplicationRefreshBackgroundTask")
            case let task as WKBluetoothAlertRefreshBackgroundTask:
                // A connect the system held for the CGM relaunched or woke the app: keep it running
                // through the reading rather than completing the task at once.
                log.default("Processing WKBluetoothAlertRefreshBackgroundTask")
                holdBluetoothTask(task)
                continue
            case let task as WKSnapshotRefreshBackgroundTask:
                log.default("Processing WKSnapshotRefreshBackgroundTask")
                task.setTaskCompleted(restoredDefaultState: false, estimatedSnapshotExpiration: Date(timeIntervalSinceNow: TimeInterval(minutes: 5)), userInfo: nil)
                continue  // Don't call the standard setTaskCompleted handler
            case is WKURLSessionRefreshBackgroundTask:
                break
            case let task as WKWatchConnectivityRefreshBackgroundTask:
                log.default("Processing WKWatchConnectivityRefreshBackgroundTask")

                pendingConnectivityTasks.append(task)

                if WCSession.default.activationState != .activated {
                    WCSession.default.activate()
                }

                completePendingConnectivityTasksIfNeeded()
                continue // Defer calls to the setTaskCompleted handler
            default:
                break
            }

            if #available(watchOSApplicationExtension 4.0, *) {
                task.setTaskCompletedWithSnapshot(false)
            } else {
                task.setTaskCompleted()
            }
        }
    }

    private var pendingConnectivityTasks: [WKWatchConnectivityRefreshBackgroundTask] = []

    /// The one Bluetooth wake task held at a time, and every task completed, kept so a task handed over
    /// again (WatchKit does, even in a later wake) is never completed twice, which throws.
    private var heldBluetoothTask: WKBluetoothAlertRefreshBackgroundTask?
    private var completedBluetoothTasks: [WKBluetoothAlertRefreshBackgroundTask] = []

    /// Holds a Bluetooth wake 25 s, through the CGM's reading, or until the system expires it. Later
    /// deliveries while one is held are completed on arrival.
    private func holdBluetoothTask(_ task: WKBluetoothAlertRefreshBackgroundTask) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard task !== heldBluetoothTask else { return }
        guard heldBluetoothTask == nil else {
            completeBluetoothTask(task)
            return
        }
        heldBluetoothTask = task
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async { self?.completeBluetoothTask(task) }
        }
        // A timer is safe here: it runs inside the Bluetooth task watchOS gave the app, which has its own
        // expiration handler above, and only completes that task.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.completeBluetoothTask(task)
        }
    }

    private func completeBluetoothTask(_ task: WKBluetoothAlertRefreshBackgroundTask) {
        dispatchPrecondition(condition: .onQueue(.main))
        if task === heldBluetoothTask {
            heldBluetoothTask = nil
        }
        guard !completedBluetoothTasks.contains(where: { $0 === task }) else { return }
        completedBluetoothTasks.append(task)
        if completedBluetoothTasks.count > 256 {
            completedBluetoothTasks.removeFirst(64)
        }
        task.setTaskCompletedWithSnapshot(false)
    }

    private func completePendingConnectivityTasksIfNeeded() {
        if WCSession.default.activationState == .activated && !WCSession.default.hasContentPending {
            pendingConnectivityTasks.forEach { (task) in
                self.log.default("Completing WKWatchConnectivityRefreshBackgroundTask %{public}@", String(describing: task))
                if #available(watchOSApplicationExtension 4.0, *) {
                    task.setTaskCompletedWithSnapshot(false)
                } else {
                    task.setTaskCompleted()
                }
            }
            pendingConnectivityTasks.removeAll()
        }
    }

    func handle(_ userActivity: NSUserActivity) {
        switch userActivity.activityType {
        case NSUserActivity.newCarbEntryActivityType, NSUserActivity.didAddCarbEntryOnWatchActivityType:
            usageRecorder.didDisplayScreen("carbEntry")
            loopManager.bolusViewModel = CarbAndBolusFlowViewModel(configuration: .carbEntry(nil))
        default:
            break
        }
    }

    private func updateContext(_ data: [String: Any]) {
        guard let context = WatchContext(rawValue: data) else {
            log.error("Could not decode WatchContext: %{public}@", data)
            return
        }
        stockLoopSession?.loanController.notePhoneHeard()

        if context.displayGlucoseUnit == nil {
            let type = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!
            loopManager.healthStore.preferredUnits(for: [type]) { (units, error) in
                defer {
                    DispatchQueue.main.async {
                        self.loopManager.updateContext(context)
                    }
                }
                
                guard let unit = units[type] else {
                    context.displayGlucoseUnit = nil
                    return
                }
                
                context.displayGlucoseUnit = LoopUnit(from: unit)
            }
        } else {
            DispatchQueue.main.async {
                self.loopManager.updateContext(context)
            }
        }
    }

    private func loopManagerDidUpdateContext() {
        dispatchPrecondition(condition: .onQueue(.main))

        if WKApplication.shared().applicationState != .active {
            WKApplication.shared().scheduleSnapshotRefresh(withPreferredDate: Date(), userInfo: nil) { (error) in
                if let error = error {
                    self.log.error("scheduleSnapshotRefresh error: %{public}@", String(describing: error))
                }
            }
        }

        // When only the phone feeds the face, the glance complications are saved and asked for now: the wait below
        // is a timer, and watchOS suspends the app before it ends.
        if GlanceComplicationPublisher.phoneFeedsTheFace(self) {
            ComplicationPublisher.publish(from: loopManager)
            GlanceComplicationPublisher.publish(from: self)
        }

        // A reading the phone hasn't looped on yet waits briefly for the phone's context, so each reading costs one reload.
        if isAwaitingLoopCycle {
            if pendingComplicationReload == nil {
                let reload = DispatchWorkItem { [weak self] in self?.reloadComplications() }
                pendingComplicationReload = reload
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(30), execute: reload)
            }
        } else {
            reloadComplications()
        }
    }

    private var pendingComplicationReload: DispatchWorkItem?

    private var isAwaitingLoopCycle: Bool {
        // While the watch holds a lent pod, the loop to wait for is the watch's own, not the phone's.
        guard let context = loopManager.wristState ?? loopManager.activeContext, context.isClosedLoop == true,
              let glucoseDate = loopManager.displayContext?.glucoseDate else {
            return false
        }
        return glucoseDate > context.glucoseDate ?? .distantPast || glucoseDate > context.loopLastRunDate ?? .distantPast
    }

    /// The glucose time, loop time and unit the complication last showed.
    private var lastComplicationKey: String?

    private func reloadComplications() {
        pendingComplicationReload?.cancel()
        pendingComplicationReload = nil
        let context = loopManager.displayContext
        let key = "\(String(describing: context?.glucoseDate)) \(String(describing: context?.loopLastRunDate)) \(String(describing: context?.displayGlucoseUnit))"
        guard key != lastComplicationKey else {
            return
        }
        lastComplicationKey = key
        let server = CLKComplicationServer.sharedInstance()
        for complication in server.activeComplications ?? [] {
            log.default("Reloading complication timeline")
            usageRecorder.didReloadComplications()
            server.reloadTimeline(for: complication)
        }
        ComplicationPublisher.publish(from: loopManager)
        GlanceComplicationPublisher.publish(from: self)
    }
}


extension ExtensionDelegate: WCSessionDelegate {
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        log.default("activationDidCompleteWith %{public}@", String(describing: activationState))

        log.default("activationDidCompleteWith rootInterfaceController = %{public}@", String(describing: WKApplication.shared().rootInterfaceController))
        log.default("activationDidCompleteWith visibleInterfaceController = %{public}@", String(describing: WKApplication.shared().visibleInterfaceController))

        if activationState == .activated {
            updateContext(session.receivedApplicationContext)
            Task { @MainActor in
                self.usageRecorder.sendCompletedDays()
            }
            podLoanSessionDidActivate()
            Task {
                await loopManager.requestSettingsUpdate()
            }
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String : Any]) {
        log.default("didReceiveApplicationContext")
        updateContext(applicationContext)
    }

    // This method is called on a background thread of your app
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String : Any] = [:]) {
        if podLoanRoutesUserInfo(userInfo) { return }

        let name = userInfo["name"] as? String ?? "WatchContext"

        log.default("didReceiveUserInfo: %{public}@", name)

        switch name {
        case LoopSettingsUserInfo.name:
            if let loopSettings = LoopSettingsUserInfo(rawValue: userInfo) {
                DispatchQueue.main.async {
                    self.loopManager.watchInfo = loopSettings
                }
            } else {
                log.error("Could not decode LoopSettingsUserInfo: %{public}@", userInfo)
            }
        case SupportedBolusVolumesUserInfo.name:
            guard let volumes = SupportedBolusVolumesUserInfo(rawValue: userInfo)?.supportedBolusVolumes else {
                log.error("Could not decode SupportedBolusVolumesUserInfo: %{public}@", userInfo)
                return
            }

            DispatchQueue.main.async {
                self.loopManager.supportedBolusVolumes = volumes
            }
        case "WatchContext":
            // WatchContext is the only userInfo type without a "name" key. This isn't a great heuristic.
            updateContext(userInfo)
        default:
            break
        }
    }
}

extension ExtensionDelegate: UNUserNotificationCenterDelegate {
    /// A device alert the watch raised itself: answered here, not on the phone.
    private func handleWatchAlertResponse(_ response: UNNotificationResponse) async {
        let content = response.notification.request.content
        guard WatchAlertPresenter.acknowledges(response.actionIdentifier),
              let identifier = WatchAlertPresenter.alertIdentifier(in: content.userInfo) else { return }
        guard let responder = WatchCGMHost.shared.alertResponder(for: identifier.managerIdentifier) else {
            // Its manager is gone, so nothing else would withdraw it.
            WatchAlertPresenter.retract(identifier)
            return
        }
        await WatchAlertPresenter.acknowledge(identifier, with: responder, content: content)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if await podLoanHandleAlertResponse(response) { return }
        if WatchAlertPresenter.isWatchAlert(response.notification.request.identifier) {
            await handleWatchAlertResponse(response)
            return
        }

        log.default("UNNotificationResponse rootInterfaceController = %{public}@", String(describing: WKApplication.shared().rootInterfaceController))
        log.default("UNNotificationResponse visibleInterfaceController = %{public}@", String(describing: WKApplication.shared().visibleInterfaceController))

        usageRecorder.didRespondToNotification()

        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            guard response.notification.request.identifier == LoopNotificationCategory.missedMeal.rawValue else {
                break
            }

            let userInfo = response.notification.request.content.userInfo
            // If we have info about a meal, the carb entry UI should reflect it
            if
                let mealTime = userInfo[LoopNotificationUserInfoKey.missedMealTime.rawValue] as? Date,
                let carbAmount = userInfo[LoopNotificationUserInfoKey.missedMealCarbAmount.rawValue] as? Double
            {
                let missedEntry = NewCarbEntry(syncIdentifier: UUID().uuidString, quantity: LoopQuantity(unit: .gram,
                                                                         doubleValue: carbAmount),
                                                    startDate: mealTime,
                                                    foodType: nil,
                                                    absorptionTime: nil)
                loopManager.bolusViewModel = CarbAndBolusFlowViewModel(configuration: .carbEntry(missedEntry))
            // Otherwise, just provide the ability to add carbs
            } else {
                loopManager.bolusViewModel = CarbAndBolusFlowViewModel(configuration: .carbEntry(nil))
            }
        case NotificationManager.Action.startPreset.rawValue:
            // Response contains the preset id and alert id
            let userInfo = response.notification.request.content.userInfo
            guard let presetIdentifier = userInfo[LoopNotificationUserInfoKey.presetId.rawValue] as? String,
                  let alertIdentifier = userInfo[LoopNotificationUserInfoKey.alertTypeID.rawValue] as? LoopKit.Alert.AlertIdentifier,
                  let managerIdentifier = userInfo[LoopNotificationUserInfoKey.managerIDForAlert.rawValue] as? String
            else {
                log.default("Unable to find keys in userInfo: %{public}@", String(describing: userInfo))
                return
            }
            log.default("Setting up PendingPresetReminder(presetIdentifier: %{public}@, alertIdentifier: %{public}@), managerIdentifier: %{public}@", presetIdentifier, alertIdentifier, managerIdentifier)

            loopManager.pendingPresetReminder = PendingPresetReminder(
                presetIdentifier: presetIdentifier,
                alertIdentifier: alertIdentifier,
                managerIdentifier: managerIdentifier
            )

            guard let visibleVC = WKApplication.shared().visibleInterfaceController else {
                log.error("no visible interface controller for presenting preset reminder!")
                return
            }

            guard let preset = loopManager.selectablePresets.first(where: { $0.id == presetIdentifier }) else {
                log.error("Unable to find preset %{public}@", presetIdentifier)
                return
            }

            visibleVC.presentController(withName: "PresetConfirmHostingController", context: preset)

        default:
            let userInfo = response.notification.request.content.userInfo
            if let alertIdentifier = userInfo[LoopNotificationUserInfoKey.alertTypeID.rawValue] as? LoopKit.Alert.AlertIdentifier,
               let managerIdentifier = userInfo[LoopNotificationUserInfoKey.managerIDForAlert.rawValue] as? String
            {
                await loopManager.sendUserSelectedNotificationActionMessage(alertIdentifier: alertIdentifier, managerIdentifier: managerIdentifier, actionIdentifier: response.actionIdentifier)
            }
            break
        }
    }
    
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.badge, .sound, .list, .banner])
    }
}


extension ExtensionDelegate {
    /// Global shortcut to present an alert for a specific error out-of-context with a specific interface controller.
    ///
    /// - parameter error: The error whose contents to display
    func present(_ error: Error) {
        dispatchPrecondition(condition: .onQueue(.main))

        WKApplication.shared().rootInterfaceController?.presentAlert(withTitle: error.localizedDescription, message: (error as NSError).localizedRecoverySuggestion ?? (error as NSError).localizedFailureReason, preferredStyle: .alert, actions: [WKAlertAction.dismissAction()])
    }
}
