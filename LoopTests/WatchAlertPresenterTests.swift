//
//  WatchAlertPresenterTests.swift
//  LoopTests
//
//  How the watch shows a device manager's alerts (the presenter is compiled into this target from the
//  watch app): the request each becomes, whose it is, and what acknowledges it.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import LoopCore
import LoopKit
import UserNotifications
import XCTest

final class WatchAlertPresenterTests: XCTestCase {

    private func alert(_ alertIdentifier: String = "sensorReady", trigger: LoopKit.Alert.Trigger = .immediate,
                       level: LoopKit.Alert.InterruptionLevel = .timeSensitive) -> LoopKit.Alert {
        LoopKit.Alert(identifier: .init(managerIdentifier: "TestCGM", alertIdentifier: alertIdentifier),
                      foregroundContent: nil,
                      backgroundContent: .init(title: "Sensor ready to pair", body: "Open Loop"),
                      trigger: trigger, interruptionLevel: level)
    }

    func testTheAlertsIdentifierSurvivesTheTripThroughANotification() {
        let request = WatchAlertPresenter.request(for: alert("sensor.ready"))
        XCTAssertEqual(request.content.title, "Sensor ready to pair")
        XCTAssertEqual(request.content.body, "Open Loop")
        XCTAssertEqual(WatchAlertPresenter.alertIdentifier(in: request.content.userInfo), alert("sensor.ready").identifier)
        XCTAssertNil(WatchAlertPresenter.alertIdentifier(in: [:]))
    }

    /// A manager's alerts are found by their identifiers alone, so one posted before a relaunch can be withdrawn.
    func testAManagersAlertsAreKnownByTheirIdentifiers() {
        let posted = WatchAlertPresenter.request(for: alert()).identifier
        XCTAssertTrue(WatchAlertPresenter.isWatchAlert(posted))
        XCTAssertTrue(WatchAlertPresenter.isWatchAlert(posted, from: "TestCGM"))
        XCTAssertFalse(WatchAlertPresenter.isWatchAlert(posted, from: "Test"))
        XCTAssertFalse(WatchAlertPresenter.isWatchAlert("TestCGM.sensorReady", from: "TestCGM"))
    }

    func testTriggers() throws {
        XCTAssertNil(WatchAlertPresenter.request(for: alert()).trigger)

        let delayed = try XCTUnwrap(WatchAlertPresenter.request(for: alert(trigger: .delayed(interval: 90))).trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(delayed.timeInterval, 90)
        XCTAssertFalse(delayed.repeats)

        // The system takes no repeating trigger under a minute.
        for (asked, set) in [(30.0, 60.0), (300.0, 300.0)] {
            let repeating = try XCTUnwrap(WatchAlertPresenter.request(for: alert(trigger: .repeating(repeatInterval: asked))).trigger as? UNTimeIntervalNotificationTrigger)
            XCTAssertEqual(repeating.timeInterval, set)
            XCTAssertTrue(repeating.repeats)
        }
    }

    /// The watch has no Critical Alerts entitlement: time-sensitive is its highest level.
    func testInterruptionLevels() {
        XCTAssertEqual(WatchAlertPresenter.request(for: alert(level: .critical)).content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(WatchAlertPresenter.request(for: alert(level: .timeSensitive)).content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(WatchAlertPresenter.request(for: alert(level: .active)).content.interruptionLevel, .active)
    }

    func testOpenATapAndADismissalAcknowledge() {
        XCTAssertTrue(WatchAlertPresenter.acknowledges(NotificationManager.Action.acknowledgeAlert.rawValue))
        XCTAssertTrue(WatchAlertPresenter.acknowledges(UNNotificationDefaultActionIdentifier))
        XCTAssertTrue(WatchAlertPresenter.acknowledges(UNNotificationDismissActionIdentifier))
        XCTAssertFalse(WatchAlertPresenter.acknowledges(NotificationManager.Action.startPreset.rawValue))
    }
}
