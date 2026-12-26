//
//  InAppModalAlertSchedulerTests.swift
//  LoopTests
//
//  Created by Rick Pasetto on 4/15/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import LoopKit
import XCTest
@testable import Loop

@MainActor
class InAppModalAlertSchedulerTests: XCTestCase {
    
    class MockAlertAction: UIAlertAction {
        typealias Handler = ((UIAlertAction) -> Void)
        var handler: Handler?
        var mockTitle: String?
        var mockStyle: Style
        convenience init(title: String?, style: Style, handler: Handler?) {
            self.init()
            
            mockTitle = title
            mockStyle = style
            self.handler = handler
        }
        override init() {
            mockStyle = .default
            super.init()
        }
        func callHandler() {
            handler?(self)
        }
    }
    
    class MockAlertManagerResponder: AlertManagerResponder {
        var alertAcknowledgedExectation: XCTestExpectation?
        var identifierAcknowledged: Alert.Identifier?
        func acknowledgeAlert(identifier: Alert.Identifier) {
            identifierAcknowledged = identifier
            alertAcknowledgedExectation?.fulfill()
        }
        func userDidSelectAction(alertIdentifier: LoopKit.Alert.Identifier, actionIdentifier: String) async throws { }
    }
    
    class MockViewController: UIViewController, AlertPresenter {

        var alertPresentedExpectation: XCTestExpectation?
        var alertDismissedExpectation: XCTestExpectation?


        var viewControllerPresented: UIViewController?
        var alertDismissed: UIAlertController?

        func present(_ viewControllerToPresent: UIViewController, animated flag: Bool) async {
            viewControllerPresented = viewControllerToPresent
            alertPresentedExpectation?.fulfill()
        }

        func dismissTopMost(animated: Bool) async { }
        func dismissAlert(_ alertToDismiss: UIAlertController, animated: Bool) async {
            alertDismissed = alertToDismiss
            alertDismissedExpectation?.fulfill()
        }
    }

    static let managerIdentifier = "managerIdentifier"
    let alertIdentifier = Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: "bar")
    let foregroundContent = Alert.Content(title: "FOREGROUND", body: "foreground", acknowledgeActionButtonLabel: "")
    let backgroundContent = Alert.Content(title: "BACKGROUND", body: "background", acknowledgeActionButtonLabel: "")

    var timerCreatedExepctation: XCTestExpectation?

    var mockTimer: Timer?
    var mockTimerTimeInterval: TimeInterval?
    var mockTimerRepeats: Bool?
    var mockAlertManagerResponder: MockAlertManagerResponder!
    var mockViewController: MockViewController!
    var inAppModalAlertScheduler: InAppModalAlertScheduler!
    
    override func setUp() async throws {
        mockAlertManagerResponder = MockAlertManagerResponder()
        mockViewController = MockViewController()

        let newTimerFunc: InAppModalAlertScheduler.TimerFactoryFunction = { timeInterval, repeats, block in
            let timer = Timer(timeInterval: timeInterval, repeats: repeats) { _ in block?() }
            self.mockTimer = timer
            self.mockTimerTimeInterval = timeInterval
            self.mockTimerRepeats = repeats
            self.timerCreatedExepctation?.fulfill()
            return timer
        }
        inAppModalAlertScheduler = InAppModalAlertScheduler(alertPresenter: mockViewController,
                                                            alertManagerResponder: mockAlertManagerResponder,
                                                            newActionFunc: MockAlertAction.init,
                                                            newTimerFunc: newTimerFunc)
    }
    
    func testIssueImmediateAlert() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .immediate)
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        let alertController = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertController)
        XCTAssertEqual("FOREGROUND", alertController?.title)
    }
    
    func testIssueImmediateAlertWithSound() {
        let soundName = "soundName"
        let alert = Alert(identifier: alertIdentifier,
                          foregroundContent: foregroundContent,
                          backgroundContent: backgroundContent,
                          trigger: .immediate,
                          sound: .sound(name: soundName))
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        let alertController = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertController)
        XCTAssertEqual("FOREGROUND", alertController?.title)
    }
    
    func testIssueImmediateAlertWithVibrate() {
        let alert = Alert(identifier: alertIdentifier,
                          foregroundContent: foregroundContent,
                          backgroundContent: backgroundContent,
                          trigger: .immediate,
                          sound: .vibrate)
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        let alertController = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertController)
        XCTAssertEqual("FOREGROUND", alertController?.title)
    }

    @MainActor
    func testRemoveImmediateAlert() async {
        mockViewController.alertPresentedExpectation = expectation(description: "alert presented")
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .immediate)
        inAppModalAlertScheduler.scheduleAlert(alert)

        await fulfillment(of: [mockViewController.alertPresentedExpectation!])
        let alertControllerPresented = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertControllerPresented)

        mockViewController.alertDismissedExpectation = expectation(description: "alert dismissed")

        await inAppModalAlertScheduler.removePresentedAlert(identifier: alert.identifier)

        await fulfillment(of: [mockViewController.alertDismissedExpectation!])
        let alertDimissed = mockViewController.alertDismissed
        XCTAssertNotNil(alertDimissed)
    }
    
    func testIssueImmediateAlertTwiceOnlyOneShows() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger:
            .immediate)
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        mockViewController.viewControllerPresented = nil
        inAppModalAlertScheduler.scheduleAlert(alert)
        XCTAssertNil(mockViewController.viewControllerPresented)
    }
    
    func testIssueImmediateAlertWithoutForegroundContentDoesNothing() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: nil, backgroundContent: backgroundContent, trigger: .immediate)
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        XCTAssertNil(mockViewController.viewControllerPresented)
    }
    
    func testIssueImmediateAlertAcknowledgement() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .immediate)
        inAppModalAlertScheduler.scheduleAlert(alert)
        waitOnMain()
        let action = (mockViewController.viewControllerPresented as? UIAlertController)?.actions[0] as? MockAlertAction
        XCTAssertNotNil(action)
        mockAlertManagerResponder.alertAcknowledgedExectation = expectation(description: "alert acknowledged")
        XCTAssertNil(mockAlertManagerResponder.identifierAcknowledged)
        action?.callHandler()
        wait(for: [mockAlertManagerResponder.alertAcknowledgedExectation!])
        XCTAssertEqual(alertIdentifier, mockAlertManagerResponder.identifierAcknowledged)
    }
    
    func testIssueDelayedAlert() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .delayed(interval: 0.1))
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        // Timer should be created but won't fire yet
        XCTAssertNil(mockViewController.viewControllerPresented)
        XCTAssertNotNil(mockTimer)
        XCTAssertEqual(0.1, mockTimerTimeInterval)
        XCTAssert(mockTimerRepeats == false)
        mockTimer?.fire()
        
        waitOnMain()
        let alertController = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertController)
        XCTAssertEqual("FOREGROUND", alertController?.title)
    }
    
    func testIssueDelayedAlertAgainReplacesIt() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .delayed(interval: 0.1))
        inAppModalAlertScheduler.scheduleAlert(alert)

        waitOnMain()
        guard let firstTimer = mockTimer else { XCTFail(); return }
        mockTimer = nil
        let updated = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .delayed(interval: 0.2))
        inAppModalAlertScheduler.scheduleAlert(updated)

        waitOnMain()
        XCTAssertFalse(firstTimer.isValid)
        XCTAssertEqual(0.2, mockTimerTimeInterval)
        XCTAssertNil(mockViewController.viewControllerPresented)
        mockTimer?.fire()

        waitOnMain()
        XCTAssertNotNil(mockViewController.viewControllerPresented)
    }
    
    func testIssueDelayedAlertWithoutForegroundContentDoesNothing() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: nil, backgroundContent: backgroundContent, trigger: .delayed(interval: 0.1))
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        XCTAssertNil(mockViewController.viewControllerPresented)
    }
    
    func testRetractAlert() async {

        timerCreatedExepctation = expectation(description: "Timer created")

        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .delayed(interval: 0.1))
        inAppModalAlertScheduler.scheduleAlert(alert)

        await fulfillment(of: [timerCreatedExepctation!])
        XCTAssert(mockTimer?.isValid == true)

        await inAppModalAlertScheduler.unscheduleAlert(identifier: alert.identifier)
        XCTAssert(mockTimer?.isValid == false)
    }
    
    func testIssueRepeatingAlert() {
        let alert = Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: .repeating(repeatInterval: 0.1))
        inAppModalAlertScheduler.scheduleAlert(alert)
        
        waitOnMain()
        // Timer should be created but won't fire yet
        XCTAssertNil(mockViewController.viewControllerPresented)
        XCTAssertNotNil(mockTimer)
        XCTAssertEqual(0.1, mockTimerTimeInterval)
        XCTAssert(mockTimerRepeats == true)
        mockTimer?.fire()

        waitOnMain()
        let alertController = mockViewController.viewControllerPresented as? UIAlertController
        XCTAssertNotNil(alertController)
        XCTAssertEqual("FOREGROUND", alertController?.title)
    }

    // MARK: - Time asleep

    /// Runs the scheduler's timer an hour late, as when the phone sleeps for an hour
    private func scheduleAlertThenSleep(_ trigger: Alert.Trigger) async throws {
        timerCreatedExepctation = expectation(description: "Timer created")
        inAppModalAlertScheduler.scheduleAlert(Alert(identifier: alertIdentifier, foregroundContent: foregroundContent, backgroundContent: backgroundContent, trigger: trigger))
        await fulfillment(of: [timerCreatedExepctation!])
        let timer = try XCTUnwrap(mockTimer)
        timer.fireDate += .hours(1)
        RunLoop.main.add(timer, forMode: .common)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(mockViewController.viewControllerPresented)
    }

    func testResyncShowsAnOverdueDelayedAlert() async throws {
        try await scheduleAlertThenSleep(.delayed(interval: 0.1))
        inAppModalAlertScheduler.resyncPendingAlerts()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual("FOREGROUND", (mockViewController.viewControllerPresented as? UIAlertController)?.title)
    }

    func testResyncShowsAnOverdueRepeatingAlertAndKeepsItRepeating() async throws {
        try await scheduleAlertThenSleep(.repeating(repeatInterval: 0.2))
        inAppModalAlertScheduler.resyncPendingAlerts()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(mockViewController.viewControllerPresented)
        let timer = try XCTUnwrap(mockTimer)
        XCTAssertTrue(timer.isValid)
        XCTAssertLessThan(timer.fireDate.timeIntervalSinceNow, 0.3)
        timer.invalidate()
    }

    func testResyncRestoresTheTimeLeftOfAnAlertNotYetDue() async throws {
        let dueDate = Date() + .minutes(30)
        try await scheduleAlertThenSleep(.delayed(interval: .minutes(30)))
        inAppModalAlertScheduler.resyncPendingAlerts()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(mockViewController.viewControllerPresented)
        XCTAssertEqual(dueDate.timeIntervalSince1970, try XCTUnwrap(mockTimer).fireDate.timeIntervalSince1970, accuracy: 5)
    }

    func testOverdueAlertAcknowledgedFromItsNotificationDoesNotShow() async throws {
        try await scheduleAlertThenSleep(.delayed(interval: 0.1))
        inAppModalAlertScheduler.skipOverdueAlert(identifier: alertIdentifier)
        inAppModalAlertScheduler.resyncPendingAlerts()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(mockViewController.viewControllerPresented)
    }

    func testAcknowledgingKeepsAnAlertNotYetDue() async throws {
        try await scheduleAlertThenSleep(.delayed(interval: .minutes(30)))
        inAppModalAlertScheduler.skipOverdueAlert(identifier: alertIdentifier)
        XCTAssertEqual(true, mockTimer?.isValid)
    }

    func testAcknowledgingAnOverdueRepeatingAlertKeepsItRepeating() async throws {
        try await scheduleAlertThenSleep(.repeating(repeatInterval: 0.1))
        inAppModalAlertScheduler.skipOverdueAlert(identifier: alertIdentifier)
        XCTAssertNil(mockViewController.viewControllerPresented)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotNil(mockViewController.viewControllerPresented)
        mockTimer?.invalidate()
    }
}
