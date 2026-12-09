//
//  ExtensionDelegate+PodLoan.swift
//  WatchApp Extension
//
//  Sport Mode on the watch app's delegate: shared-instance registration, the loan stack, and
//  the WatchConnectivity callbacks loan traffic arrives on.
//

import Foundation
import LoopCore
import LoopKit
import UserNotifications
import WatchConnectivity
import WatchKit

extension ExtensionDelegate {

    // MARK: The delegate instance

    /// Registered by the delegate itself: under the SwiftUI lifecycle
    /// `WKApplication.shared().delegate` is always nil.
    private static var installed: ExtensionDelegate?

    /// nil before the delegate exists; `shared()` would trap.
    static func sharedIfAvailable() -> ExtensionDelegate? {
        return installed
    }

    /// Called as the first statement of `init()`.
    func podLoanRegisterSharedInstance() {
        // First, before SwiftUI can construct a view that asks for the delegate.
        Self.installed = self
    }

    // MARK: The Sport Mode stack

    /// Built at launch (opening the stores is async); a message landing before it is ready is logged.
    private func startStockLoopSession() {
        guard FeatureFlags.sportModeEnabled, stockLoopSession == nil, !stockLoopSessionStarting else { return }
        stockLoopSessionStarting = true
        // Off the main actor: opening stores and a BLE central is not main-thread work.
        Task.detached(priority: .userInitiated) {
            let session = await StockLoopSession()
            await MainActor.run {
                self.stockLoopSession = session
                self.stockLoopSessionStarting = false
                session?.stack.loopManager.noteCGMManager(WatchCGMHost.shared.cgmManager)
                if session == nil {
                    // Sport Mode is unavailable; the rest of the watch app is not affected.
                    SportLog.event("session", "the watch's stores did not open; Sport Mode is unavailable")
                } else {
                    // What arrived while the stores were opening (after a reboot, before first unlock,
                    // that can be minutes): a stop among it must not be lost.
                    self.earlyLoanMessagesLock.lock()
                    let early = self.earlyLoanMessages
                    self.earlyLoanMessages = []
                    self.earlyLoanMessagesLock.unlock()
                    if !early.isEmpty { SportLog.event("loan", "replaying \(early.count) loan message(s) that arrived before Sport Mode was ready") }
                    for message in early { _ = session?.handleIncomingIfLoanMessage(message) }
                    if WCSession.default.activationState == .activated {
                        // Activated before the session existed; otherwise the activation callback runs it.
                        session?.sessionDidActivate()
                    }
                }
            }
        }
    }

    // MARK: App lifecycle

    /// Called from `applicationDidFinishLaunching()`. With the flag off, nothing of Sport Mode starts.
    func podLoanDidFinishLaunching() {
        guard FeatureFlags.sportModeEnabled else { return }
        WatchCGMHost.shared.searchDidChange = { searching in
            if !searching {
                SensorSearchAlert.disarm()
            } else if WKApplication.shared().applicationState != .active {
                SensorSearchAlert.arm()
            }
        }
        // At launch, so the first loan message has somewhere to go; failure only disables Sport Mode.
        SportLog.event("session", "app launched; starting Sport Mode")
        startStockLoopSession()
    }

    /// A wrist alert's response stays on the wrist; acknowledging the loaned pump's reaches the pump.
    func podLoanHandleAlertResponse(_ response: UNNotificationResponse) async -> Bool {
        let request = response.notification.request
        guard FeatureFlags.sportModeEnabled, WatchAlertPresenter.isWatchAlert(request.identifier) else { return false }
        // One of the alert's own buttons: passed to the alert's manager, then acknowledged, as the phone's
        // `AlertManager.userDidSelectAction` does. The watch does not know what the action means.
        let deviceAction = WatchAlertPresenter.deviceActionIdentifier(for: response.actionIdentifier)
        guard deviceAction != nil || WatchAlertPresenter.acknowledges(response.actionIdentifier),
              let identifier = WatchAlertPresenter.alertIdentifier(in: request.content.userInfo) else { return true }
        let session = stockLoopSession
        let pumpResponder = await session?.loanController.pumpAlertResponder(for: identifier.managerIdentifier)
        let deviceResponder = pumpResponder ?? WatchCGMHost.shared.alertResponder(for: identifier.managerIdentifier)
        // Sport Mode still starting: whether a loan runs is not known yet, so it counts as running.
        let loanIsRunning = await session?.loanController.isLoanRunning() ?? true
        let response = WatchAlertPresenter.response(
            choseOwnButton: deviceAction != nil, hasOwnButtons: WatchAlertPresenter.hasOwnButtons(request.content),
            managerIsHere: deviceResponder != nil, loanIsRunning: loanIsRunning,
            isGlucoseAlert: identifier.managerIdentifier == GlucoseAlertManager.managerIdentifier)
        if response == .keep {
            SportLog.event("alert", deviceResponder == nil
                ? "alert \(identifier.value) answered on the watch before its manager is back; it stays, so its buttons come back"
                : "alert \(identifier.value) opened or dismissed on the watch; it has buttons of its own, so it stays")
            return true
        }
        if response == .passToManager, let deviceAction, let deviceResponder {
            // As issued, from the store; one not recorded here goes as the notification shows it.
            let issued = await stockLoopSession?.stack.loopManager.issuedAlert(identifier)
            let content = LoopKit.Alert.Content(title: request.content.title, body: request.content.body)
            let alert = issued ?? LoopKit.Alert(identifier: identifier, foregroundContent: content, backgroundContent: content, trigger: .immediate)
            SportLog.event("alert", "alert \(identifier.value): \(deviceAction) chosen on the watch, passed to its manager")
            do {
                try await deviceResponder.handleAlertAction(actionIdentifier: deviceAction, from: alert)
            } catch {
                SportLog.event("alert", "alert \(identifier.value): its manager could not handle \(deviceAction): \(error)")
            }
        }
        session?.stack.loopManager.recordAlertAcknowledgement(identifier)
        guard let responder = deviceResponder else {
            SportLog.event("alert", "alert \(identifier.value) acknowledged on the watch; not a device's here")
            if response == .acknowledgeAndWithdraw {
                session?.stack.loopManager.retractAlert(identifier: identifier)
            }
            return true
        }
        await WatchAlertPresenter.acknowledge(identifier, with: responder, content: request.content)
        return true
    }

    /// Called from `applicationDidBecomeActive()`.
    func podLoanDidBecomeActive() {
        guard FeatureFlags.sportModeEnabled else { return }
        startStockLoopSession()
        NotificationCenter.default.post(name: Self.didBecomeActiveNotification, object: self)
        SensorSearchAlert.disarm()
        // In front, a complication reload costs no budget: refresh it on every open, so the face matches
        // the app after any look at it, even when an earlier budgeted request was never carried out.
        GlanceComplicationPublisher.publish(from: self, onOpen: true)
    }

    /// Called from `applicationWillResignActive()`.
    func podLoanWillResignActive() {
        guard FeatureFlags.sportModeEnabled else { return }
        NotificationCenter.default.post(name: Self.willResignActiveNotification, object: self)
        if watchCGMIsSearching(WatchCGMHost.shared.cgmManager) {
            SensorSearchAlert.arm()
        }
    }

    /// Foreground transitions for SwiftUI pages.
    static let didBecomeActiveNotification = Notification.Name("com.loopkit.Loop.LoopWatch.didBecomeActive")
    static let willResignActiveNotification = Notification.Name("com.loopkit.Loop.LoopWatch.willResignActive")

    // MARK: WatchConnectivity

    /// Called from `session(_:activationDidCompleteWith:error:)`.
    func podLoanSessionDidActivate() {
        stockLoopSession?.sessionDidActivate()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        guard FeatureFlags.sportModeEnabled else { return }
        // A seized loan prompts when the phone genuinely returns.
        stockLoopSession?.loanController.noteReachabilityChanged(session.isReachable)
    }

    /// The immediate channel, which the grant arrives on. Without this method WatchConnectivity drops
    /// `sendMessage(_:replyHandler: nil)` silently. Mirrors the phone-side method in WatchDataManager.
    func session(_ session: WCSession, didReceiveMessage message: [String : Any]) {
        if let stockLoopSession {
            if stockLoopSession.handleIncomingIfLoanMessage(message) { return }
        } else if FeatureFlags.sportModeEnabled, LoanProtocol.isLoanTransport(message) {
            // Held for the stack, and the stack started.
            holdEarlyLoanMessage(message)
            startStockLoopSession()
            return
        }
        log.default("Ignoring unexpected sendMessage: %{public}@", String(describing: Array(message.keys)))
    }

    /// Loan traffic first: it is addressed to the loan controller, not to the context machinery in
    /// `didReceiveUserInfo`, whose switch's default arm would otherwise swallow it.
    func podLoanRoutesUserInfo(_ userInfo: [String: Any]) -> Bool {
        if let session = stockLoopSession {
            return session.handleIncomingIfLoanMessage(userInfo)
        }
        guard LoanProtocol.isLoanTransport(userInfo) else { return false }
        holdEarlyLoanMessage(userInfo)
        podLoanNoteEarlyPayload()
        return true
    }

    /// A loan message that arrives before the stack is ready is held and replayed when it is.
    func holdEarlyLoanMessage(_ message: [String: Any]) {
        guard FeatureFlags.sportModeEnabled else { return }
        earlyLoanMessagesLock.lock()
        earlyLoanMessages.append(message)
        earlyLoanMessagesLock.unlock()
    }

    /// The queued channel's half of the same recovery, called from `didReceiveUserInfo`.
    func podLoanNoteEarlyPayload() {
        guard FeatureFlags.sportModeEnabled else {
            log.default("Ignoring a loan payload: Sport Mode is off in this build")
            return
        }
        log.error("Loan payload arrived before the Sport Mode stack finished starting")
        startStockLoopSession()
    }
}
