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
import struct SwiftUI.AnyView
import struct SwiftUI.EmptyView
import UIKit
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

    func testAPumpErrorIsThrownForCallersThatReportTheOutcome() async {
        pumpManager.enactBolusError = .communication(nil)
        do {
            try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .remote), activationType: .manualNoRecommendation, throwingPumpErrors: true)
            XCTFail("A failed bolus must not be reported as delivered")
        } catch PumpManagerError.communication {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testAnUncertainDeliveryIsThrownForCallersThatReportTheOutcome() async {
        pumpManager.enactBolusError = .uncertainDelivery
        do {
            try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .remote), activationType: .manualNoRecommendation, throwingPumpErrors: true)
            XCTFail("An uncertain bolus must not be reported as delivered")
        } catch PumpManagerError.uncertainDelivery {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testPumpErrorsAreNotThrownByDefault() async throws {
        pumpManager.enactBolusError = .communication(nil)
        try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .remote), activationType: .manualNoRecommendation)
        pumpManager.enactBolusError = .uncertainDelivery
        try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .remote), activationType: .manualNoRecommendation)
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

    private func manualTempBasal(automatic: Bool?, endDate: Date) -> DoseEntry {
        DoseEntry(type: .tempBasal, startDate: Date().addingTimeInterval(-.minutes(10)), endDate: endDate, value: 2.0, unit: .unitsPerHour, automatic: automatic)
    }

    /// What the watch plugin's loop state reports as closed loop (the host forwards
    /// `isAutomaticDosingActive`): closed with Closed Loop on and no manual temp
    /// basal, open during a manual temp basal, as Loop's loop icon shows it.
    func testAutomaticDosingIsActiveOnlyWithClosedLoopOnAndNoManualTempBasal() {
        settingsManager.dosingEnabled = true
        pumpManager.status.basalDeliveryState = .active(Date())
        XCTAssertTrue(deviceDataManager.isAutomaticDosingActive)

        pumpManager.status.basalDeliveryState = .tempBasal(manualTempBasal(automatic: true, endDate: Date().addingTimeInterval(.minutes(20))))
        XCTAssertTrue(deviceDataManager.isAutomaticDosingActive)

        pumpManager.status.basalDeliveryState = .tempBasal(manualTempBasal(automatic: false, endDate: Date().addingTimeInterval(.minutes(20))))
        XCTAssertFalse(deviceDataManager.isAutomaticDosingActive)

        // A manual temp basal that has ended no longer holds the loop open.
        pumpManager.status.basalDeliveryState = .tempBasal(manualTempBasal(automatic: false, endDate: Date().addingTimeInterval(-.minutes(1))))
        XCTAssertTrue(deviceDataManager.isAutomaticDosingActive)

        settingsManager.dosingEnabled = false
        pumpManager.status.basalDeliveryState = .active(Date())
        XCTAssertFalse(deviceDataManager.isAutomaticDosingActive)
    }

    /// The watch host signals a loop change when this flips: off for a manual temp
    /// basal, back on when it ends.
    func testPumpIsAllowingAutomationFollowsAManualTempBasal() {
        var status = pumpManager.status
        status.basalDeliveryState = .tempBasal(manualTempBasal(automatic: false, endDate: Date().addingTimeInterval(.minutes(20))))
        deviceDataManager.updatePumpIsAllowingAutomation(status: status)
        XCTAssertFalse(deviceDataManager.pumpIsAllowingAutomation)

        status.basalDeliveryState = .active(Date())
        deviceDataManager.updatePumpIsAllowingAutomation(status: status)
        XCTAssertTrue(deviceDataManager.pumpIsAllowingAutomation)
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

// MARK: - Watch plugin actions

/// A watch plugin for the host's action checks; it records nothing itself.
private final class MockSmartwatchManager: SmartwatchManagerUI {
    static let pluginIdentifier = "MockSmartwatchManager"
    var pluginIdentifier: String { Self.pluginIdentifier }
    var smartwatchManagerDelegate: SmartwatchManagerDelegate?
    let localizedTitle = "Mock watch"
    var isOnboarded = true
    var inSignalLoss = false
    var isInoperable = false
    var debugDescription = "MockSmartwatchManager"
    var rawState: RawStateValue { [:] }

    init() {}
    init?(rawState: RawStateValue) {}

    @MainActor func hostDataDidChange(_ changes: SmartwatchHostDataChange) {}
    func acknowledgeAlert(alertIdentifier: Alert.AlertIdentifier) async throws {}
    func getSoundBaseURL() -> URL? { nil }
    func getSounds() -> [Alert.Sound] { [] }

    static var onboardingImage: UIImage? { nil }
    var smallImage: UIImage? { nil }
    @MainActor static func setupView(didCreate: @escaping (SmartwatchManagerUI) -> Void) -> AnyView { AnyView(EmptyView()) }
    @MainActor func settingsView() -> AnyView { AnyView(EmptyView()) }
}

/// Holds a watch bolus in the host's delivery until `open()`.
private actor DeliveryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private(set) var isWaiting = false

    func wait() async {
        guard !isOpen else { return }
        isWaiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

/// The host's own checks on a watch plugin's actions: Loop's limits, applied to any
/// request of that kind, before anything reaches the pump or the carb store.
extension DeviceDataManagerTests {
    private struct WatchActions {
        let host: SmartwatchManagerHost
        let watch: MockSmartwatchManager
        let boluses: Box<[(units: Double, request: RemoteRequest?)]>
        let presetsStarted: Box<[String]>
    }

    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// A host for a current watch, with Loop's maximum bolus of 5 U; `deliverBolus`
    /// stands in for the pump.
    private func watchActions(
        maximumBolus: Double? = 5,
        presets: [TemporaryPreset] = [],
        deliverBolus: @escaping (Double) async throws -> Void = { _ in }
    ) -> WatchActions {
        settingsManager.mutateLoopSettings {
            $0.maximumBolus = maximumBolus
            $0.overridePresets = presets
        }
        let settings = StoredSettings(maximumBolus: maximumBolus)
        let loopDataManager = LoopDataManager(
            lastLoopCompleted: nil,
            temporaryPresetsManager: TemporaryPresetsManager(settingsProvider: MockSettingsProvider(settings: settings), presetHistory: TemporaryScheduleOverrideHistory()),
            settingsProvider: MockSettingsProvider(settings: settings),
            doseStore: MockDoseStore(),
            glucoseStore: MockGlucoseStore(),
            carbStore: MockCarbStore(),
            crashRecoveryManager: CrashRecoveryManager(alertIssuer: MockAlertIssuer()),
            dosingDecisionStore: MockDosingDecisionStore(),
            trustedTimeOffset: { 0 },
            analyticsServicesManager: nil,
            carbAbsorptionModel: .piecewiseLinear
        )
        let boluses = Box<[(units: Double, request: RemoteRequest?)]>([])
        let presetsStarted = Box<[String]>([])
        let host = SmartwatchManagerHost(
            deviceManager: deviceDataManager,
            loopDataManager: loopDataManager,
            settingsManager: settingsManager,
            glucoseStore: deviceDataManager.glucoseStore,
            healthStore: HKHealthStore(),
            alertMuter: AlertMuter(),
            deliverBolus: { units, request in
                boluses.value.append((units, request))
                try await deliverBolus(units)
            },
            deliverCarbs: { _, _, _ in },
            startOverride: { presetsStarted.value.append($0) },
            cancelOverride: {}
        )
        let watch = MockSmartwatchManager()
        deviceDataManager.smartwatchManager = watch
        return WatchActions(host: host, watch: watch, boluses: boluses, presetsStarted: presetsStarted)
    }

    private func assertRefused(_ expected: SmartwatchActionError, file: StaticString = #filePath, line: UInt = #line, _ action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as SmartwatchActionError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected \(error)", file: file, line: line)
        }
    }

    /// Only the watch in Settings → Devices may act; a removed one may still hold the host.
    func testOnlyTheCurrentWatchMayBolusOrStartAPreset() async {
        let actions = watchActions(presets: [TemporaryPreset(symbol: "🏃", name: "Run", settings: TemporaryPresetSettings(targetRange: nil, insulinNeedsScaleFactor: 0.5), duration: .finite(.hours(1)))])
        let other = MockSmartwatchManager()
        await assertRefused(.notAllowed) { _ = try await actions.host.smartwatchManager(other, deliverBolus: 1, request: nil) }
        await assertRefused(.notAllowed) { try await actions.host.smartwatchManager(other, enactOverride: nil) }
        await assertRefused(.notAllowed) { _ = try await actions.host.smartwatchManager(other, addCarbEntry: 10, absorptionTime: nil, date: Date(), request: nil) }
        XCTAssertTrue(actions.boluses.value.isEmpty)
    }

    /// A second request while a watch bolus is being delivered gets `inProgress`, not a second bolus.
    func testASecondWatchBolusWhileOneIsDeliveredIsInProgress() async throws {
        let gate = DeliveryGate()
        let actions = watchActions { _ in await gate.wait() }
        let first = Task { try await actions.host.smartwatchManager(actions.watch, deliverBolus: 1, request: nil) }
        while !(await gate.isWaiting) { await Task.yield() }
        await assertRefused(.inProgress) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 1, request: nil) }
        await gate.open()
        let delivered = try await first.value
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(actions.boluses.value.count, 1)
    }

    /// Amounts that aren't finite and positive never reach the pump.
    func testInvalidBolusAmountsAreRefused() async {
        let actions = watchActions()
        for units in [0, -1, .nan, .infinity] {
            await assertRefused(.invalidAmount) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: units, request: nil) }
        }
        XCTAssertTrue(actions.boluses.value.isEmpty)
    }

    /// Without a maximum bolus there is nothing to check against, so nothing is delivered.
    func testNoWatchBolusWithoutAMaximumBolus() async {
        let actions = watchActions(maximumBolus: nil)
        await assertRefused(.refusedByHost("no maximum bolus is set")) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 1, request: nil) }
        XCTAssertTrue(actions.boluses.value.isEmpty)
    }

    /// The maximum bolus applies to the amount asked for, and to the amount after
    /// rounding to the pump's volumes, whichever way the pump rounds.
    func testTheMaximumBolusAppliesBeforeAndAfterRounding() async throws {
        let actions = watchActions(maximumBolus: 2.75)
        // Asked for more than the maximum; rounding down (to 3 U) would bring it closer.
        await assertRefused(.exceedsMaximum) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 3.4, request: nil) }
        // Asked for less, but a pump that rounds up would deliver 3 U, over the maximum.
        pumpManager.bolusRounding = { $0.rounded(.up) }
        await assertRefused(.exceedsMaximum) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 2.5, request: nil) }
        XCTAssertTrue(actions.boluses.value.isEmpty)
        // Within the maximum before and after rounding: delivered as rounded (down to 2 U).
        pumpManager.bolusRounding = nil
        let delivered = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 2.75, request: nil)
        XCTAssertEqual(delivered, 2)
    }

    /// An amount that rounds to 0 U on this pump is refused rather than sent as nothing.
    func testABolusThatRoundsToZeroIsRefused() async {
        let actions = watchActions()
        await assertRefused(.invalidAmount) { _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 0.5, request: nil) }
        XCTAssertTrue(actions.boluses.value.isEmpty)
    }

    /// A pump error, uncertain delivery included, reaches the plugin as `.deliveryFailed`.
    func testAPumpErrorIsDeliveryFailed() async {
        let actions = watchActions { _ in throw PumpManagerError.communication(nil) }
        do {
            _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 1, request: nil)
            XCTFail("Expected deliveryFailed")
        } catch SmartwatchActionError.deliveryFailed {
        } catch {
            XCTFail("Unexpected \(error)")
        }
        XCTAssertEqual(actions.boluses.value.count, 1, "the pump was asked")
    }

    /// The bolus is delivered with the watch request, kept as the plugin's own.
    func testAWatchBolusIsDeliveredWithItsRequest() async throws {
        let actions = watchActions()
        let request = RemoteRequest(serviceIdentifier: "Other", requestId: "A1B2C3D4", requester: "Watch", requestedAt: Date())
        _ = try await actions.host.smartwatchManager(actions.watch, deliverBolus: 2, request: request)
        XCTAssertEqual(actions.boluses.value.first?.units, 2)
        XCTAssertEqual(actions.boluses.value.first?.request?.requestId, "A1B2C3D4")
        XCTAssertEqual(actions.boluses.value.first?.request?.serviceIdentifier, MockSmartwatchManager.pluginIdentifier)
    }

    /// Loop starts a preset by name, so a preset that shares its name with another is refused.
    func testAPresetWhoseNameIsSharedIsRefused() async throws {
        let settings = TemporaryPresetSettings(targetRange: nil, insulinNeedsScaleFactor: 0.5)
        let first = TemporaryPreset(symbol: "🏃", name: "Run", settings: settings, duration: .finite(.hours(1)))
        let second = TemporaryPreset(symbol: "🏃‍♀️", name: "Run", settings: settings, duration: .finite(.hours(2)))
        let unique = TemporaryPreset(symbol: "🚲", name: "Ride", settings: settings, duration: .finite(.hours(1)))
        let actions = watchActions(presets: [first, second, unique])
        await assertRefused(.failed("another preset has the same name")) { try await actions.host.smartwatchManager(actions.watch, enactOverride: first.id) }
        try await actions.host.smartwatchManager(actions.watch, enactOverride: unique.id)
        XCTAssertEqual(actions.presetsStarted.value, ["Ride"])
    }
}
