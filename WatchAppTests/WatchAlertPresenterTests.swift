//
//  WatchAlertPresenterTests.swift
//  WatchAppTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//
//  Pump alerts reach the wrist's notification centre with their words, urgency and retraction.
//

import XCTest
import LoopKit
import UserNotifications
@testable import WatchApp
import LoopCore

final class WatchAlertPresenterTests: XCTestCase {

    private var scheduler: RecordingWristAlertScheduler!
    private var registered: Set<UNNotificationCategory> = []
    private let suite = "WatchAlertPresenterTests"

    override func setUp() {
        super.setUp()
        scheduler = RecordingWristAlertScheduler()
        WristAlerts.scheduler = scheduler
        registered = []
        WatchAlertPresenter.setCategories = { [unowned self] in self.registered = $0 }
        WatchAlertPresenter.defaults = UserDefaults(suiteName: suite)!
        WatchAlertPresenter.showsOwnButtons = true
    }

    override func tearDown() {
        WatchAlertPresenter.showsOwnButtons = FeatureFlags.sportModeEnabled
        WatchAlertPresenter.setCategories = { UNUserNotificationCenter.current().setNotificationCategories($0) }
        WatchAlertPresenter.defaults.removePersistentDomain(forName: suite)
        WatchAlertPresenter.defaults = .standard
        WristAlerts.scheduler = UNUserNotificationCenter.current()
        scheduler = nil
        super.tearDown()
    }

    private func alert(_ alertIdentifier: String = "podFault",
                       manager: String = "Omnipod",
                       title: String = "Pod Fault",
                       body: String = "Insulin delivery stopped. Change your pod now.",
                       level: LoopKit.Alert.InterruptionLevel = .critical,
                       trigger: LoopKit.Alert.Trigger = .immediate) -> LoopKit.Alert {
        let content = LoopKit.Alert.Content(title: title, body: body, acknowledgeActionButtonLabel: "OK")
        return LoopKit.Alert(identifier: .init(managerIdentifier: manager, alertIdentifier: alertIdentifier),
                             foregroundContent: content, backgroundContent: content,
                             trigger: trigger, interruptionLevel: level)
    }

    /// The whole point: an alert raised during a loan is presented, not merely logged.
    func testAPodAlertReachesTheWrist() {
        WatchAlertPresenter.present(alert())

        XCTAssertEqual(scheduler.pending.count, 1, "a pod fault during a loan must reach the wrist")
        let request = try? XCTUnwrap(scheduler.pending.first)
        XCTAssertEqual(request?.content.title, "Pod Fault", "the user is told what happened")
        XCTAssertEqual(request?.content.body, "Insulin delivery stopped. Change your pod now.",
                       "and what to do about it")
        XCTAssertNil(request?.trigger, "an immediate alert fires now, not on a timer")
    }

    /// A pod fault is not something to sleep through: the highest level the watch is entitled to.
    func testUrgencySurvivesTheTrip() {
        WatchAlertPresenter.present(alert(level: .critical))
        XCTAssertEqual(scheduler.pending.first?.content.interruptionLevel, .timeSensitive,
                       "no Critical Alerts entitlement on the watch; time-sensitive breaks through a Focus")
        XCTAssertNotNil(scheduler.pending.first?.content.sound, "a critical alert makes a noise")

        scheduler = RecordingWristAlertScheduler(); WristAlerts.scheduler = scheduler
        WatchAlertPresenter.present(alert("reservoirLow", level: .timeSensitive))
        XCTAssertEqual(scheduler.pending.first?.content.interruptionLevel, .timeSensitive,
                       "a low reservoir is urgent, not critical — it must not cry wolf")
    }

    // MARK: - The alert's own actions

    private func faultAlert(actions: [LoopKit.Alert.UserAlertAction]) -> LoopKit.Alert {
        let content = LoopKit.Alert.Content(title: "Pod Fault", body: "Insulin delivery stopped.", actions: actions)
        return LoopKit.Alert(identifier: .init(managerIdentifier: "Omnipod", alertIdentifier: "podFault"),
                             foregroundContent: content, backgroundContent: content, trigger: .immediate)
    }

    private let ok = LoopKit.Alert.UserAlertAction(label: "OK", identifier: "acknowledge")
    private let deactivate = LoopKit.Alert.UserAlertAction(label: "Deactivate Pod", identifier: "deactivatePod", style: .destructive)

    /// An alert that only asks to be acknowledged keeps the watch's plain category: Open.
    func testAnAlertWithOnlyAnAcknowledgementHasNoButtonsOfItsOwn() {
        XCTAssertTrue(WatchAlertPresenter.deviceActions(of: faultAlert(actions: [ok]).backgroundContent).isEmpty)
        XCTAssertTrue(WatchAlertPresenter.deviceActions(of: faultAlert(actions: [.default]).backgroundContent).isEmpty)

        WatchAlertPresenter.present(faultAlert(actions: [ok]))
        XCTAssertEqual(scheduler.pending.first?.content.categoryIdentifier, WatchAlertPresenter.category)
        XCTAssertTrue(registered.isEmpty, "nothing new to register")
    }

    /// The alert's own actions become its notification's buttons, under the alert's labels, with no Open
    /// above them.
    func testAnAlertsOwnActionsBecomeItsButtons() throws {
        let category = WatchAlertPresenter.notificationCategory(for: [deactivate])

        XCTAssertEqual(category.actions.map(\.title), ["Deactivate Pod"])
        let button = try XCTUnwrap(category.actions.last)
        XCTAssertTrue(button.options.contains(.destructive))
        XCTAssertTrue(button.options.contains(.foreground), "the app comes to the front for what the action starts")
        XCTAssertEqual(WatchAlertPresenter.deviceActionIdentifier(for: button.identifier), "deactivatePod",
                       "the button gives back the alert's own action identifier")
    }

    /// Without Sport Mode nothing passes a button to the alert's manager, so the alert keeps the plain
    /// category: Open, which acknowledges it.
    func testWithoutSportModeAnAlertsOwnActionsAreNotShown() {
        WatchAlertPresenter.showsOwnButtons = false

        WatchAlertPresenter.present(faultAlert(actions: [ok, deactivate]))
        XCTAssertEqual(scheduler.pending.first?.content.categoryIdentifier, WatchAlertPresenter.category)
        XCTAssertTrue(registered.isEmpty, "nothing new to register")
    }

    /// Only an alert posted with buttons of its own is left in place by a tap or a dismissal.
    func testOnlyAnAlertWithButtonsOfItsOwnOutlastsATapOrADismissal() throws {
        WatchAlertPresenter.present(faultAlert(actions: [ok, deactivate]))
        XCTAssertTrue(WatchAlertPresenter.hasOwnButtons(try XCTUnwrap(scheduler.pending.first).content))

        // Issued again under the same identifier, it replaces the first.
        WatchAlertPresenter.present(faultAlert(actions: [ok]))
        XCTAssertFalse(WatchAlertPresenter.hasOwnButtons(try XCTUnwrap(scheduler.pending.first).content))
    }

    // MARK: - What a response does

    private func response(button: Bool = false, ownButtons: Bool = true, managerHere: Bool,
                          loan: Bool, glucose: Bool = false) -> WatchAlertPresenter.Response {
        WatchAlertPresenter.response(choseOwnButton: button, hasOwnButtons: ownButtons, managerIsHere: managerHere,
                                     loanIsRunning: loan, isGlucoseAlert: glucose)
    }

    /// With its manager here, a button goes to the manager, and a tap or a dismissal leaves an alert
    /// with buttons of its own in place.
    func testWithItsManagerHereOnlyAButtonAnswersAnAlertWithButtons() {
        XCTAssertEqual(response(button: true, managerHere: true, loan: true), .passToManager)
        XCTAssertEqual(response(managerHere: true, loan: true), .keep)
        XCTAssertEqual(response(ownButtons: false, managerHere: true, loan: true), .acknowledge)
    }

    /// After a relaunch during a loan the pump manager is rebuilt only once the phone has been asked:
    /// until then a Deactivate Pod tap finds no manager. The fault alert and its reminder stay: the
    /// pod driver raises them only when the pod first faults.
    func testAButtonChosenBeforeTheManagerIsRebuiltLeavesTheAlertInPlace() {
        XCTAssertEqual(response(button: true, managerHere: false, loan: true), .keep)
        XCTAssertEqual(response(managerHere: false, loan: true), .keep, "nor does a tap or a dismissal answer it")
    }

    /// With no loan running, the alert's manager is gone for good: a repeating alert would go on sounding.
    func testWithNoLoanAnAlertWhoseManagerIsGoneIsWithdrawn() {
        XCTAssertEqual(response(button: true, managerHere: false, loan: false), .acknowledgeAndWithdraw)
        XCTAssertEqual(response(managerHere: false, loan: false), .acknowledgeAndWithdraw)
        XCTAssertEqual(response(ownButtons: false, managerHere: false, loan: true), .acknowledgeAndWithdraw,
                       "an alert with no buttons of its own is answered by any response")
    }

    /// The watch's own glucose alerts are acknowledged here and not withdrawn.
    func testAGlucoseAlertIsAcknowledgedHere() {
        XCTAssertEqual(response(ownButtons: false, managerHere: false, loan: true, glucose: true), .acknowledgeHere)
    }

    /// Open, a tap and a dismissal are not actions of the alert.
    func testTheWatchsOwnResponsesAreNotAlertActions() {
        XCTAssertNil(WatchAlertPresenter.deviceActionIdentifier(for: NotificationManager.Action.acknowledgeAlert.rawValue))
        XCTAssertNil(WatchAlertPresenter.deviceActionIdentifier(for: UNNotificationDefaultActionIdentifier))
        XCTAssertNil(WatchAlertPresenter.deviceActionIdentifier(for: UNNotificationDismissActionIdentifier))
    }

    /// The category is registered before the notification is posted, with the plain one kept.
    func testAnAlertWithActionsIsPostedUnderItsRegisteredCategory() {
        WatchAlertPresenter.present(faultAlert(actions: [ok, deactivate]))

        let expected = WatchAlertPresenter.categoryIdentifier(for: [deactivate])
        XCTAssertEqual(scheduler.pending.first?.content.categoryIdentifier, expected)
        XCTAssertEqual(Set(registered.map(\.identifier)), [WatchAlertPresenter.category, expected])
    }

    /// Same identifier, another label (the pod's Try Again): a category of its own, and the first stays
    /// registered. A relaunch registers both again.
    func testEachSetOfActionsKeepsItsCategoryAcrossALaunch() {
        let tryAgain = LoopKit.Alert.UserAlertAction(label: "Try Again", identifier: "deactivatePod", style: .destructive)
        WatchAlertPresenter.present(faultAlert(actions: [ok, deactivate]))
        WatchAlertPresenter.present(faultAlert(actions: [ok, tryAgain]))
        XCTAssertEqual(registered.count, 3)

        registered = []
        WatchAlertPresenter.registerCategories()
        XCTAssertEqual(registered.count, 3, "as at launch")
    }

    /// Retracting is how a driver says the condition cleared. An alarm left standing after the
    /// pod recovered costs the next one its weight.
    func testRetractingTakesItBack() {
        let fault = alert()
        WatchAlertPresenter.present(fault)
        XCTAssertEqual(scheduler.pending.count, 1)

        WatchAlertPresenter.retract(fault.identifier)
        XCTAssertTrue(scheduler.pending.isEmpty, "the pending alert is withdrawn")
        XCTAssertEqual(scheduler.deliveredRemovals.count, 1,
                       "and so is one already on the wrist — the user must not be left staring at a stale alarm")
    }

    /// Two alerts must not be able to cancel each other, and re-issuing one must replace its own
    /// copy rather than stack a second.
    func testIdentifiersAreIndependentAndReIssuingReplaces() {
        WatchAlertPresenter.present(alert("podFault"))
        WatchAlertPresenter.present(alert("occlusion", title: "Occlusion", body: "Delivery is blocked."))
        XCTAssertEqual(scheduler.pending.count, 2, "distinct conditions are distinct alerts")

        WatchAlertPresenter.present(alert("podFault", body: "Insulin delivery stopped. Change your pod now."))
        XCTAssertEqual(scheduler.pending.count, 2, "re-issuing replaces its own copy, never stacks")

        WatchAlertPresenter.retract(LoopKit.Alert.Identifier(managerIdentifier: "Omnipod", alertIdentifier: "podFault"))
        XCTAssertEqual(scheduler.pending.count, 1, "retracting one leaves the other standing")
        XCTAssertEqual(scheduler.pending.first?.content.title, "Occlusion")
    }

    /// The dead-man ladder owns its own identifiers. Retracting a pod alert must never reach them.
    func testAPodRetractionCannotCancelTheDeadManLadder() {
        LoopStallWatchdog.refresh()
        let ladder = scheduler.identifiers
        XCTAssertFalse(ladder.isEmpty, "the ladder is armed")

        WatchAlertPresenter.present(alert())
        WatchAlertPresenter.retract(LoopKit.Alert.Identifier(managerIdentifier: "Omnipod", alertIdentifier: "podFault"))

        XCTAssertTrue(ladder.isSubset(of: scheduler.identifiers),
                      "every dead-man rung survives a pod alert being taken back")
    }

    /// Every Loop-Failure rung breaks through a Focus, the stock critical ones included.
    func testTheDeadManLadderIsTimeSensitive() {
        LoopStallWatchdog.refresh()
        XCTAssertEqual(scheduler.pending.count, LoopStallWatchdog.rungs.count)
        XCTAssertTrue(scheduler.pending.allSatisfy { $0.content.interruptionLevel == .timeSensitive })
    }

    /// The notification centre silently drops a repeating trigger under a minute, so a driver
    /// asking for something shorter must still get an alarm.
    func testARepeatingAlertIsNeverLostToTooShortAnInterval() {
        WatchAlertPresenter.present(alert(trigger: .repeating(repeatInterval: 5)))

        let trigger = scheduler.pending.first?.trigger as? UNTimeIntervalNotificationTrigger
        XCTAssertEqual(trigger?.timeInterval ?? 0, 60, accuracy: 0.001,
                       "raised to the centre's floor rather than dropped")
        XCTAssertEqual(trigger?.repeats, true)
    }

    /// A delayed alert keeps its delay.
    func testADelayedAlertKeepsItsDelay() {
        WatchAlertPresenter.present(alert(trigger: .delayed(interval: 900)))

        let trigger = scheduler.pending.first?.trigger as? UNTimeIntervalNotificationTrigger
        XCTAssertEqual(trigger?.timeInterval ?? 0, 900, accuracy: 0.001)
        XCTAssertEqual(trigger?.repeats, false)
    }
}

/// A wrist bolus that failed: "unconfirmed, wait" only when delivery is genuinely uncertain;
/// otherwise stock's "Bolus Issue", worded from the pump's error.
final class WristBolusFailureWordingTests: XCTestCase {

    private struct PodRefused: LocalizedError {
        var errorDescription: String? { "Pod refused the bolus" }
        var failureReason: String? { "A bolus is already in progress." }
        var recoverySuggestion: String? { "Wait for it to finish" }
    }

    func testAnUncertainDeliveryKeepsTheUnconfirmedWording() {
        let content = CarbAndBolusFlowViewModel.bolusFailureContent(units: 2, carbGrams: 30, error: PumpManagerError.uncertainDelivery)
        XCTAssertTrue(content.title.contains("Unconfirmed"), "got \(content.title)")
        XCTAssertTrue(content.body.contains("30 g saved"), "got \(content.body)")
    }

    func testAnyOtherPumpErrorIsWordedAsStockWordsIt() {
        let content = CarbAndBolusFlowViewModel.bolusFailureContent(units: 2, carbGrams: 30, error: PumpManagerError.deviceState(PodRefused()))
        XCTAssertEqual(content.title, "Bolus Issue")
        XCTAssertEqual(content.body, "Pod refused the bolus. A bolus is already in progress. Wait for it to finish.",
                       "the pump's own words, each a sentence")
        XCTAssertFalse(content.body.contains("wait to see if it resolves"))
    }

    func testAnErrorThatIsNotThePumpsIsWordedFromItsDescription() {
        let content = CarbAndBolusFlowViewModel.bolusFailureContent(units: 2, carbGrams: nil, error: LoopError.configurationError(.pumpManager))
        XCTAssertEqual(content.title, "Bolus Issue")
        XCTAssertEqual(content.body, "Configuration Error: Pump Manager.")
    }
}
