//
//  SettingsScreenTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopAlgorithm
import LoopCore
import LoopKit
@testable import Loop

final class ClosedLoopStatusTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 820_000_000)

    private func notes(isSetUp: Bool = true, isOn: Bool = true, unavailableReason: String? = nil, isSuspended: Bool = false, minutesAgo: Double? = 2) -> [SettingsNote] {
        ClosedLoopStatus.notes(isSetUp: isSetUp, isOn: isOn, unavailableReason: unavailableReason, isSuspended: isSuspended,
                               lastRun: minutesAgo.map { now.addingTimeInterval(-$0 * 60) }, now: now)
    }

    func testOnlyALoopThatRanOnTimeIsReportedWithoutAWarning() {
        XCTAssertEqual(notes().map(\.severity), [.info])
        XCTAssertEqual(notes(minutesAgo: 10).map(\.severity), [.warning])
        XCTAssertEqual(notes(minutesAgo: 25).map(\.severity), [.critical])
        XCTAssertEqual(notes(minutesAgo: nil).map(\.severity), [.warning])
        XCTAssertEqual(notes(isSuspended: true).map(\.severity), [.warning])
    }

    func testUnfinishedSetupIsTheOnlyReasonGiven() {
        let unfinished = notes(isSetUp: false, unavailableReason: "No sensor", isSuspended: true)
        XCTAssertEqual(unfinished, notes(isSetUp: false, isOn: false, minutesAgo: nil))
        XCTAssertEqual(unfinished.count, 1)
    }

    func testTheReasonLoopIsUnavailableShowsWhetherOrNotItIsOn() {
        XCTAssertEqual(notes(unavailableReason: "No sensor").map(\.text), ["No sensor"])
        XCTAssertEqual(notes(isOn: false, unavailableReason: "No sensor").last?.text, "No sensor")
    }
}

final class DeviceStateTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 820_000_000)

    func testADeviceProblemComesBeforeItsLevels() {
        let device = NowModel.Device(name: "Pump", message: "Pump Occlusion", state: .critical, symbol: "exclamationmark.circle.fill")
        let notes = DeviceState.pump(device, reservoir: .measured(units: 120), battery: 0.8)
        XCTAssertEqual(notes.first, SettingsNote(text: "Pump Occlusion", severity: .critical))
        XCTAssertEqual(notes.count, 2)
    }

    func testAnUnknownReservoirIsLeftOutRatherThanShownAsEmpty() {
        let device = NowModel.Device(name: "Pump", message: nil, state: nil)
        XCTAssertTrue(DeviceState.pump(device, reservoir: nil, battery: nil).isEmpty)
        XCTAssertEqual(DeviceState.pump(device, reservoir: .measured(units: 0), battery: nil).count, 1)
    }

    func testASensorNearItsEndSaysSoBesideItsLastReading() {
        let device = NowModel.Device(name: "CGM", message: nil, state: .warning, endingSoon: true)
        XCTAssertEqual(DeviceState.cgm(device, lastReading: now.addingTimeInterval(-180), now: now).map(\.severity), [.warning, .info])
    }
}

final class AlertStateTests: XCTestCase {
    /// The classic list shows a warning symbol for exactly these permissions; the words must appear whenever it would.
    func testEveryPermissionThatWarnedInTheClassicListIsNamed() {
        for rawValue in 0..<32 {
            let permissions = NotificationCenterSettingsFlags(rawValue: rawValue)
            let notes = AlertState.notes(mutedUntil: nil, permissions: permissions)
            XCTAssertEqual(!notes.isEmpty, permissions.requiresRiskMitigation || permissions.scheduledDeliveryEnabled, "\(rawValue)")
            XCTAssertEqual(notes.count, rawValue.nonzeroBitCount)
            XCTAssertTrue(notes.allSatisfy { $0.severity == .critical })
        }
    }

    func testMutingIsShownAlongsidePermissionsThatAreOff() {
        let notes = AlertState.notes(mutedUntil: "14:30", permissions: .notificationsDisabled)
        XCTAssertEqual(notes.map(\.severity), [.critical, .critical])
        XCTAssertTrue(notes[0].text.contains("14:30"))
    }

    func testGlucoseAlertsThatAreOffAreNamed() {
        var configuration = GlucoseAlertConfiguration.default
        XCTAssertTrue(AlertState.glucoseNotes(configuration, isFromCGM: false).isEmpty)
        configuration.highEnabled = false
        XCTAssertEqual(AlertState.glucoseNotes(configuration, isFromCGM: false).map(\.severity), [.info])
        configuration.urgentLowEnabled = false
        XCTAssertEqual(AlertState.glucoseNotes(configuration, isFromCGM: false).map(\.severity), [.warning])
    }
}

final class ExperimentPageTests: XCTestCase {
    func testEveryExperimentIsListedOnce() {
        XCTAssertEqual(Set(ExperimentOption.allInListOrder), Set(ExperimentOption.allCases))
        XCTAssertEqual(ExperimentOption.allInListOrder.count, ExperimentOption.allCases.count)
    }

    func testThePageKeepsEveryWordOfTheExplanation() {
        for option in ExperimentOption.allCases {
            XCTAssertEqual((option.whatItDoes + option.whatChanges).joined(separator: "\n\n"), option.explanation)
            XCTAssertFalse(option.whatChanges.isEmpty)
        }
    }

    func testOnlyGlucoseBasedPartialApplicationNeedsAutomaticBolus() throws {
        let name = "ExperimentPageTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        ExperimentOption.allCases.forEach { defaults.set(true, forKey: $0.defaultsKey) }

        XCTAssertTrue(ExperimentOption.allCases.allSatisfy { $0.isOn(with: .automaticBolus, defaults: defaults) })
        XCTAssertEqual(ExperimentOption.allCases.filter { !$0.isOn(with: .tempBasalOnly, defaults: defaults) }, [.glucoseBasedApplicationFactor])
    }
}

final class LiveActivityManagementViewModelTests: XCTestCase {
    private let suiteName = "LiveActivityManagementViewModelTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testPuttingOneControlBackKeepsAnotherChangeToSave() {
        let viewModel = LiveActivityManagementViewModel(defaults: defaults)
        viewModel.enabled.toggle()
        viewModel.useLimits.toggle()
        viewModel.useLimits.toggle()
        XCTAssertTrue(viewModel.hasChanges)
        viewModel.enabled.toggle()
        XCTAssertFalse(viewModel.hasChanges)
    }

    func testSavingKeepsARowArrangedOnItsOwnPage() {
        let viewModel = LiveActivityManagementViewModel(defaults: defaults)
        viewModel.mode = .small
        var elsewhere = LiveActivitySettings()
        elsewhere.bottomRowConfiguration = [.iob]
        defaults.liveActivity = elsewhere

        viewModel.save()

        XCTAssertFalse(viewModel.hasChanges)
        XCTAssertEqual(defaults.liveActivity?.mode, .small)
        XCTAssertEqual(defaults.liveActivity?.bottomRowConfiguration, [.iob])
    }
}
