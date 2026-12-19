//
//  DeviceDataManagerTests.swift
//  LoopTests
//
//  Created by Pete Schwamb on 10/31/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import XCTest
import HealthKit
import LoopKit
import LoopKitUI
import LoopCore
@testable import Loop

@MainActor
final class DeviceDataManagerTests: XCTestCase {

    var deviceDataManager: DeviceDataManager!
    let mockDecisionStore = MockDosingDecisionStore()
    let pumpManager: MockPumpManager = MockPumpManager()
    let cgmManager: MockCGMManager = MockCGMManager()
    let trustedTimeChecker = MockTrustedTimeChecker()
    let loopControlMock = LoopControlMock()
    var settingsManager: SettingsManager!
    var uploadEventListener: MockUploadEventListener!


    class MockAlertIssuer: AlertIssuer {
        func issueAlert(_ alert: LoopKit.Alert) {
        }

        func retractAlert(identifier: LoopKit.Alert.Identifier) {
        }
    }

    override func setUp() async throws {
        let mockUserNotificationCenter = MockUserNotificationCenter()
        let mockBluetoothProvider = MockBluetoothProvider()
        let alertPresenter = MockPresenter()

        let alertManager = AlertManager(
            alertPresenter: alertPresenter,
            userNotificationAlertScheduler: MockUserNotificationAlertScheduler(userNotificationCenter: mockUserNotificationCenter),
            bluetoothProvider: mockBluetoothProvider,
            analyticsServicesManager: AnalyticsServicesManager()
        )

        let persistenceController = PersistenceController.mock()

        let healthStore = HKHealthStore()

        let carbStore = CarbStore(
            cacheStore: persistenceController,
            cacheLength: .days(1)
        )

        let doseStore = await DoseStore(
            cacheStore: persistenceController
        )

        let fileManager = FileManager.default
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let deviceLogDirectory = documentsDirectory.appendingPathComponent("DeviceLog")
        if !fileManager.fileExists(atPath: deviceLogDirectory.path) {
            do {
                try fileManager.createDirectory(at: deviceLogDirectory, withIntermediateDirectories: false)
            } catch let error {
                preconditionFailure("Could not create DeviceLog directory: \(error)")
            }
        }
        let deviceLog = PersistentDeviceLog(storageFile: deviceLogDirectory.appendingPathComponent("Storage.sqlite"))

        let glucoseStore = await GlucoseStore(cacheStore: persistenceController)

        let cgmEventStore = CgmEventStore(cacheStore: persistenceController)

        self.settingsManager = SettingsManager(cacheStore: persistenceController, expireAfter: .days(1), alertMuter: AlertMuter())

        self.uploadEventListener = MockUploadEventListener()

        deviceDataManager = DeviceDataManager(
            pluginManager: PluginManager(),
            deviceLog: deviceLog,
            alertManager: alertManager,
            settingsManager: settingsManager,
            healthStore: healthStore,
            carbStore: carbStore,
            doseStore: doseStore,
            glucoseStore: glucoseStore,
            cgmEventStore: cgmEventStore,
            uploadEventListener: uploadEventListener,
            crashRecoveryManager: CrashRecoveryManager(alertIssuer: MockAlertIssuer()),
            loopControl: loopControlMock,
            analyticsServicesManager: AnalyticsServicesManager(),
            activeServicesProvider: self,
            activeStatefulPluginsProvider: self,
            bluetoothProvider: mockBluetoothProvider,
            alertPresenter: alertPresenter,
            cacheStore: persistenceController,
            localCacheDuration: .days(1),
            displayGlucosePreference: DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter),
            displayGlucoseUnitBroadcaster: self
        )

        deviceDataManager.pumpManager = pumpManager
        deviceDataManager.cgmManager = cgmManager
    }

    func testEnactBolusStoresMetadataForTheDoseIdSentToThePump() async throws {
        let decisionId = UUID()
        pumpManager.enactedDoseIds = []

        try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .user, device: .watch, decisionId: decisionId), activationType: .manualRecommendationAccepted)

        let doseId = try XCTUnwrap(pumpManager.enactedDoseIds.first)
        let metadata = try await deviceDataManager.doseMetadataStore.metadata(for: doseId)
        XCTAssertEqual(metadata, DoseMetadata(origin: .user, device: .watch, decisionId: decisionId, activationType: .manualRecommendationAccepted))
    }

    func testAutomaticDosesStoreMetadataWithTheDecision() async throws {
        let decisionId = UUID()
        pumpManager.enactedDoseIds = []

        try await deviceDataManager.send(bolus: 0.5, tempBasal: TempBasalRecommendation(unitsPerHour: 1, duration: .minutes(30)), decisionId: decisionId, to: pumpManager)

        XCTAssertEqual(pumpManager.enactedDoseIds.count, 2)
        let metadata = try await deviceDataManager.doseMetadataStore.metadata(for: pumpManager.enactedDoseIds)
        XCTAssertEqual(metadata[pumpManager.enactedDoseIds[0]], DoseMetadata(origin: .automatic, device: .phone, decisionId: decisionId))
        XCTAssertEqual(metadata[pumpManager.enactedDoseIds[1]], DoseMetadata(origin: .automatic, device: .phone, decisionId: decisionId, activationType: .automatic))
    }

    private func addOpenSuspend() async throws -> Date {
        let suspendDate = Date().addingTimeInterval(-.hours(1))
        let suspend = NewPumpEvent(date: suspendDate, dose: DoseEntry(suspendDate: suspendDate), raw: Data("suspend".utf8), title: "Suspend")
        try await deviceDataManager.doseStore.addPumpEvents([suspend], lastReconciliation: suspendDate)
        return suspendDate
    }

    private func updateStatus(_ basalDeliveryState: PumpManagerStatus.BasalDeliveryState) {
        let oldStatus = pumpManager.status
        pumpManager.status.basalDeliveryState = basalDeliveryState
        deviceDataManager.pumpManager(pumpManager, didUpdate: pumpManager.status, oldStatus: oldStatus)
    }

    func testPumpReportingDeliveryResumesAnOpenSuspend() async throws {
        let suspendDate = try await addOpenSuspend()

        let resumed = expectation(forNotification: .PumpEventsAdded, object: deviceDataManager)
        updateStatus(.active(Date()))
        await fulfillment(of: [resumed], timeout: 2)

        let doses = try await deviceDataManager.doseStore.getNormalizedDoseEntries(start: suspendDate.addingTimeInterval(-.minutes(5)))
        let suspend = try XCTUnwrap(doses.first { $0.type == .suspend })
        XCTAssertFalse(suspend.isMutable)
        XCTAssertLessThanOrEqual(suspend.endDate, Date())
    }

    func testPumpReportingSuspendedLeavesTheSuspendOpen() async throws {
        _ = try await addOpenSuspend()

        let resumed = expectation(forNotification: .PumpEventsAdded, object: deviceDataManager)
        resumed.isInverted = true
        updateStatus(.suspended(Date()))
        await fulfillment(of: [resumed], timeout: 1)
    }

    func testDeletingThePumpManagerRecordsARemoval() async throws {
        let before = Date()
        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)

        XCTAssertNil(deviceDataManager.pumpManager)
        let doses = try await deviceDataManager.doseStore.getNormalizedDoseEntries(start: before.addingTimeInterval(-.minutes(5)))
        let suspend = try XCTUnwrap(doses.first { $0.type == .suspend })
        XCTAssertGreaterThanOrEqual(suspend.startDate, before)
        XCTAssertEqual(suspend.endDate.timeIntervalSince(suspend.startDate), .hours(1), accuracy: 1)
    }

    func testValidateMaxTempBasalDoesntCancelTempBasalIfHigher() async throws {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            value: 3.0,
            unit: .unitsPerHour,
            doseId: nil,
            automatic: true
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        let newLimits = DeliveryLimits(
            maximumBasalRate: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: 5),
            maximumBolus: nil
        )
        let limits = try await deviceDataManager.syncDeliveryLimits(deliveryLimits: newLimits)

        XCTAssertNil(loopControlMock.lastCancelActiveTempBasalReason)
        XCTAssertTrue(mockDecisionStore.dosingDecisions.isEmpty)
        XCTAssertEqual(limits.maximumBasalRate, newLimits.maximumBasalRate)
    }

    func testValidateMaxTempBasalCancelsTempBasalIfLower() async throws {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            endDate: nil,
            value: 5.0,
            unit: .unitsPerHour,
            doseId: nil
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        let newLimits = DeliveryLimits(
            maximumBasalRate: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: 3),
            maximumBolus: nil
        )
        let limits = try await deviceDataManager.syncDeliveryLimits(deliveryLimits: newLimits)

        XCTAssertEqual(.maximumBasalRateChanged, loopControlMock.lastCancelActiveTempBasalReason)
        XCTAssertEqual(limits.maximumBasalRate, newLimits.maximumBasalRate)
    }

    func testReceivedUnreliableCGMReadingCancelsTempBasal() {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            value: 5.0,
            unit: .unitsPerHour,
            doseId: nil
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        settingsManager.mutateLoopSettings { settings in
            settings.basalRateSchedule = BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 3.0)])
        }

        loopControlMock.cancelExpectation = expectation(description: "Temp basal cancel")

        if let deviceManager = self.deviceDataManager {
            Task.detached {
                await deviceManager.cgmManager(self.cgmManager, hasNew: .unreliableData)
            }
        }

        wait(for: [loopControlMock.cancelExpectation!], timeout: 1)

        XCTAssertEqual(loopControlMock.lastCancelActiveTempBasalReason, .unreliableCGMData)
    }

    /// One new reading, taken in as the CGM delivers it; the loop it may start runs on its own.
    private func deliverReading() async {
        let sample = NewGlucoseSample(date: Date(), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 100),
                                      condition: nil, trend: nil, trendRate: nil, isDisplayOnly: false, wasUserEntered: false,
                                      syncIdentifier: UUID().uuidString)
        await deviceDataManager.cgmManager(cgmManager, hasNew: .newData([sample]))
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// The phone cannot loop while the pod is lent, so a try then does not hold back the first reading
    /// after it comes home; a try that can loop holds back the next.
    func testATryWhileThePodIsLentDoesNotHoldBackTheNextReading() async throws {
        deviceDataManager.pumpManager = LendableMockPumpManager()
        MockPumpManager.testConnectionReleased = true
        defer { MockPumpManager.testConnectionReleased = false }
        await deliverReading()
        XCTAssertEqual(loopControlMock.loopCount, 1)

        MockPumpManager.testConnectionReleased = false
        await deliverReading()
        XCTAssertEqual(loopControlMock.loopCount, 2, "the first reading with the pod home")
        await deliverReading()
        XCTAssertEqual(loopControlMock.loopCount, 2, "too soon after a loop of this phone's own")
    }

    /// The watch's last loop, brought home with the pod, counts as the phone's own.
    func testTheWatchsLastLoopHoldsBackTheNextReading() async throws {
        deviceDataManager.podLoanWatchDidLoop(at: Date().addingTimeInterval(-.minutes(2)))
        await deliverReading()
        XCTAssertEqual(loopControlMock.loopCount, 0)

        deviceDataManager.lastCGMLoopTrigger = .distantPast
        deviceDataManager.podLoanWatchDidLoop(at: Date().addingTimeInterval(-.minutes(5)))
        await deliverReading()
        XCTAssertEqual(loopControlMock.loopCount, 1)
    }

    func testUploadEventListener() {
        let alertStore = AlertStore()
        deviceDataManager.alertStoreHasUpdatedAlertData(alertStore)
        XCTAssertEqual(uploadEventListener.lastUploadTriggeringType, .alert)
    }

}

extension DeviceDataManagerTests: ActiveServicesProvider {
    nonisolated var activeServices: [LoopKit.Service] {
        return []
    }
    

}

extension DeviceDataManagerTests: ActiveStatefulPluginsProvider {
    nonisolated var activeStatefulPlugins: [LoopKit.StatefulPluggable] {
        return []
    }
}

extension DeviceDataManagerTests: DisplayGlucoseUnitBroadcaster {
    func addDisplayGlucoseUnitObserver(_ observer: LoopKitUI.DisplayGlucoseUnitObserver) {
    }
    
    func removeDisplayGlucoseUnitObserver(_ observer: LoopKitUI.DisplayGlucoseUnitObserver) {
    }
    
    func notifyObserversOfDisplayGlucoseUnitChange(to displayGlucoseUnit: LoopUnit) {
    }
}
