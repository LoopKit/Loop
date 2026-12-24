//
//  PodLoanPhoneControllerTests.swift
//  LoopTests
//
//  The phone controller's loan protocol: epoch races, cursor idempotency, stale offers, grant
//  denial, take-back, settle, audits and the inferred-loan yield.
//

import XCTest
import HealthKit
// @testable for `PersistenceController.onReady`, so no test uses a store before it attaches.
@testable import LoopKit
import LoopAlgorithm
import LoopCore
import MockKit
import UserNotifications
@testable import Loop

/// Lets the main queue run for `seconds`: the controller, its timers and its stores' callbacks run there.
@MainActor func spinMain(_ seconds: TimeInterval) {
    let until = Date().addingTimeInterval(seconds)
    repeat { RunLoop.main.run(until: min(until, Date().addingTimeInterval(0.01))) } while Date() < until
}

/// Runs what is already queued on main, `hops` deep: each pass also runs what the last one queued.
@MainActor func drainMainQueue(hops: Int = 1) {
    final class Flag { var raised = false }
    for _ in 0..<hops {
        let flag = Flag()
        DispatchQueue.main.async { flag.raised = true }
        while !flag.raised { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
}

/// The test pump's hand-off state, shared by every instance.
extension MockPumpManager {
    static var testConnectionReleased = false
    /// The driver keeps the pod at `releaseControl()`, as a pod driver does while a command is unconfirmed.
    static var testKeepsControl = false
    /// The odometer the PHONE reads on its reclaim round-trip. nil = pump reports none.
    static var testOdometer: Double?
    /// When the phone read it. nil = now.
    static var testOdometerAt: Date?
    /// Counts forced reads, so a test can assert the settle forces without flooding the radio.
    static var testForcedReadCount = 0
    /// A forced read settles the unconfirmed command, so the driver lets go when asked again.
    static var testReadSettlesCommand = false
    /// The next forced read waits until the test ends it (`testHeldRead`), so it can end after the pod
    /// has changed hands. Later reads run as usual.
    static var testHoldsNextRead = false
    static var testHeldRead: CheckedContinuation<Void, Never>?
    /// What the pod's own status says about a bolus being given, whoever started it.
    static var testPodBolusEndsAt: Date?
    /// The pod has faulted: its total is final and it answers no read.
    static var testPodFaulted = false
    /// The pump has a pod. False: none paired, or the watch's report took it away.
    static var testHasDevice = true
    /// How many times the phone forgot a pod deactivated on the watch.
    static var testSyncCount = 0
    /// The driver found another controller using the pod and stopped; a take lifts it.
    static var testOtherControllerAt: Date?
}

/// Test-only hand-off conformance so the full grant path runs against the test pump.
final class LendableMockPumpManager: MockPumpManager, ExclusiveDeviceControl, PumpDeliveryOdometer {
    func exportConfiguration() -> SharedPluginConfiguration {
        var state = rawState
        state["deliveredUnits"] = Self.testOdometer
        return SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: Date(), state: state)
    }
    convenience init?(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) {
        self.init()
    }
    var isControlReleased: Bool { Self.testConnectionReleased }
    var hasDevice: Bool { Self.testHasDevice }
    func releaseControl() { if !Self.testKeepsControl { Self.testConnectionReleased = true } }
    func takeControl() { Self.testConnectionReleased = false; Self.testOtherControllerAt = nil }
    var otherControllerDetectedAt: Date? { Self.testOtherControllerAt }
    var deliveredUnits: (units: Double, at: Date)? { Self.testOdometer.map { ($0, Self.testOdometerAt ?? Date()) } }
    var deliveryPulseUnits: Double { 0.05 }
    func refreshDeliveredUnits() async -> Bool {
        Self.testForcedReadCount += 1
        if Self.testHoldsNextRead {
            Self.testHoldsNextRead = false
            await withCheckedContinuation { held in DispatchQueue.main.async { Self.testHeldRead = held } }
        }
        if Self.testReadSettlesCommand { Self.testKeepsControl = false }
        return true
    }
    var bolusUnderWayEndsAt: Date? { Self.testPodBolusEndsAt }
    override var isInoperable: Bool { get { Self.testPodFaulted } set {} }
    /// A faulted pod refuses reads, so its last sync stays where its fault left it.
    override func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        guard Self.testPodFaulted else { return super.ensureCurrentPumpData(completion: completion) }
        completion?(Self.testOdometerAt)
    }
    func exportStateReport() -> DeviceStateReport {
        DeviceStateReport(managerIdentifier: pluginIdentifier, asOf: Date(),
                          state: Self.testOdometer.map { ["deliveredUnits": $0] } ?? [:])
    }
    /// A report with an empty state has no pod: this pump then has none either.
    func syncDeviceState(from report: DeviceStateReport) async {
        Self.testSyncCount += 1
        Self.testHasDevice = !report.state.isEmpty
        Self.testOdometer = report.state["deliveredUnits"] as? Double
    }
}

@MainActor
final class PodLoanPhoneControllerTests: XCTestCase {

    var sent: [LoanMessage] = []
    var sentExpectations: [XCTestExpectation] = []
    var requestReceipts: [RequestReceived] = []
    var addedDoses: [[DoseEntry]] = []
    /// Every NewCarbEntry the controller committed, for round-trip assertions.
    var addedCarbs: [NewCarbEntry] = []
    var controlCalls: [Bool] = []
    var notices: [String] = []
    /// Drives Dependencies.isConnectionReady — false = pod still returning from a reclaim.
    var connectionReady = true
    /// Every loan log line the controller emitted.
    var diags: [String] = []
    /// How many times the phone enacted the post-return temp cancel, and its result.
    var cancelCalls = 0
    var cancelError: Error?
    /// What the phone's dose store returns, besides the watch's records it has saved.
    var phoneDoseHistory: [DoseEntry] = []
    var glucoseUploadSkips: [Set<String>] = []
    /// The remote services a Start grant carries.
    var serviceConfigs: [SharedPluginConfiguration] = []
    var decisionsUploadedBy: [Set<String>] = []
    /// The watch's records the store has taken (a pump event's dose carries the store's identifier).
    var savedLoanDoses: [DoseEntry] = []
    var heldPumpEvents: [NewPumpEvent] = []
    var pump: MockPumpManager!
    var settings: LoopSettings!
    /// Captures for the dead-watch reclaim audit.
    var urgentNotices: [String] = []
    var urgentNoticeBodies: [String] = []
    /// Every scheduled reminder, for its interruption level.
    var addedNotifications: [UNNotificationRequest] = []
    var removedNotifications: [String] = []
    var bookedGapDoses: [DoseEntry] = []
    /// Every batch of the watch's dosing decisions the controller handed to the store.
    var addedDosingDecisions: [[StoredDosingDecision]] = []
    var addedDoseMetadata: [[UUID: DoseMetadata]] = []
    /// Every batch of the watch's alert records the controller handed to the store.
    var addedAlerts: [[SyncAlertObject]] = []
    /// Every batch of the watch's device log lines the controller handed to the log.
    var addedDeviceLog: [[LoanDeviceLogEntry]] = []
    var deletedGapSyncs: [String] = []
    var gapDeleteSucceeds = true
    /// Virtual clock for the reclaim bars; only tests passing `now:` use it.
    var clock = Date()
    /// Background-hold pairing counters: a begin without a matching end is a battery leak iOS
    /// logs against the app, so the tests assert balance at rest.
    var backgroundTaskBegins = 0
    var backgroundTaskEnds = 0
    /// Parks `addPumpEvents` completions, holding the commit open to observe `.reconciling`.
    var holdPumpEventWrites = false
    var heldPumpEventWrite: ((Error?) -> Void)?
    /// When set, saving the watch's records fails with it.
    var pumpEventWriteError: Error?
    /// The "history is complete up to here" time passed with each save.
    var completeUpToTimes: [Date] = []
    /// Doses the real store wrote to its dose cache directly.
    var amendedDoses: [DoseEntry] = []
    var healthSamples: [HKQuantitySample] = []
    /// When set, the controller's two store closures write to this real dose store as
    /// `PodLoanPhoneController+Wiring.swift` wires them in the app, besides recording the call.
    var realDoseStore: DoseStore?
    /// Retained because `DoseStore.delegate` is weak.
    var realDoseStoreDelegate: LoanBooksDoseStoreDelegate?
    private let lock = NSLock()
    /// Called for every send, before it is recorded: lets a test inspect disk at send time.
    var onSend: ((LoanMessage) -> Void)?
    var stateDir: URL!
    /// What `Dependencies.glucoseAlertSettings` hands the grant.
    var glucoseAlertSettings: Data?
    /// What `Dependencies.overrideHistory` hands the grant, and the start it was asked for.
    var phoneOverrideHistory: [TemporaryScheduleOverride] = []
    var overrideHistoryAskedFrom: Date?
    /// What `Dependencies.settingsHistory` hands the grant, and the window it was asked for.
    var phoneSettingsHistory: LoanSettingsHistory?
    var settingsHistoryAskedFor: DateInterval?
    /// The phone's current override, and every override change the controller applied.
    var phoneScheduleOverride: TemporaryScheduleOverride?
    var appliedOverrideChanges: [(override: TemporaryScheduleOverride?, changedAt: Date)] = []

    override func tearDown() {
        MockPumpManager.testHeldRead?.resume()
        MockPumpManager.testHeldRead = nil
        // The controller runs on main: finish this test's queued work before the next test resets the shared fakes.
        drainMainQueue(hops: 3)
        try? FileManager.default.removeItem(at: stateDir)
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        // Every test gets a fresh state folder.
        stateDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        MockPumpManager.testForcedReadCount = 0
        MockPumpManager.testReadSettlesCommand = false
        MockPumpManager.testHoldsNextRead = false
        MockPumpManager.testHeldRead = nil
        MockPumpManager.testPodBolusEndsAt = nil
        MockPumpManager.testSyncCount = 0
        PodLoanPhoneController.takeBackLinkLimit = 5
        backgroundTaskBegins = 0
        backgroundTaskEnds = 0
        urgentNotices = []
        urgentNoticeBodies = []
        addedNotifications = []
        removedNotifications = []
        bookedGapDoses = []
        addedDosingDecisions = []
        addedDoseMetadata = []
        addedAlerts = []
        addedDeviceLog = []
        deletedGapSyncs = []
        gapDeleteSucceeds = true
        sent = []
        sentExpectations = []
        glucoseAlertSettings = nil
        phoneOverrideHistory = []
        overrideHistoryAskedFrom = nil
        phoneSettingsHistory = nil
        settingsHistoryAskedFor = nil
        phoneScheduleOverride = nil
        appliedOverrideChanges = []
        addedDoses = []
        savedLoanDoses = []
        heldPumpEvents = []
        controlCalls = []
        notices = []
        connectionReady = true
        diags = []
        cancelCalls = 0
        cancelError = nil
        phoneDoseHistory = []
        clock = Date()
        holdPumpEventWrites = false
        heldPumpEventWrite = nil
        pumpEventWriteError = nil
        completeUpToTimes = []
        amendedDoses = []
        healthSamples = []
        realDoseStore = nil
        realDoseStoreDelegate = nil
        pump = LendableMockPumpManager()
        MockPumpManager.testConnectionReleased = false
        MockPumpManager.testKeepsControl = false
        MockPumpManager.testHasDevice = true
        MockPumpManager.testOdometer = nil
        MockPumpManager.testOdometerAt = nil
        MockPumpManager.testPodFaulted = false
        MockPumpManager.testOtherControllerAt = nil

        let timeZone = TimeZone(identifier: "GMT")!
        settings = LoopSettings(
            dosingEnabled: true,
            glucoseTargetRangeSchedule: GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: 100, maxValue: 110))], timeZone: timeZone),
            insulinSensitivitySchedule: InsulinSensitivitySchedule(unit: .milligramsPerDeciliter, dailyItems: [RepeatingScheduleValue(startTime: 0, value: 50.0)], timeZone: timeZone),
            basalRateSchedule: BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)], timeZone: timeZone),
            carbRatioSchedule: CarbRatioSchedule(unit: .gram, dailyItems: [RepeatingScheduleValue(startTime: 0, value: 10.0)], timeZone: timeZone),
            maximumBasalRatePerHour: 3.0,
            maximumBolus: 5.0)
    }

    /// Writes the controller's state file as a previous launch left it.
    func saveState(_ change: (inout PodLoanPhoneState) -> Void) {
        var store = PersistedProperty<[String: Any]>(key: PodLoanPhoneController.stateFileKey, directory: stateDir)
        var state = store.wrappedValue.flatMap(PodLoanPhoneState.init(rawValue:)) ?? PodLoanPhoneState()
        change(&state)
        store.wrappedValue = state.rawValue
    }

    /// Defaults are a pod that answers.
    /// Holds the store's answer to an estimate until the test gives it.
    var holdGapBooking = false
    var heldGapBooking: ((Bool) -> Void)?

    func makeController(bluetoothPoweredOff: @escaping () -> Bool = { false },
                        latestGlucose: (() -> Date?)? = nil,
                        now: @escaping () -> Date = { Date() },
                        watchReadsCGM: @escaping () -> Bool = { true },
                        takeBackWaitsForRecords: TimeInterval = 0,
                        whenProtectedDataAvailable: @escaping (@escaping () -> Void) -> Void = { $0() }) -> PodLoanPhoneController {
        return PodLoanPhoneController(dependencies: .init(
            pumpManager: { [weak self] in self?.pump },
            settings: { [weak self] in self?.settings ?? LoopSettings() },
            pumpControlChanged: { [weak self] released in
                guard let self = self else { return }
                self.lock.lock(); self.controlCalls.append(released); self.lock.unlock()
            },
            send: { [weak self] dictionary in
                guard let self = self else { return }
                // The "request received" answer is counted apart, so the tests that wait
                // for the next message after a Start still see the grant or the refusal.
                if case .requestReceived(let receipt)? = try? LoanMessage.decode(fromTransport: dictionary) {
                    self.lock.lock(); self.requestReceipts.append(receipt); self.lock.unlock()
                    return
                }
                if let message = try? LoanMessage.decode(fromTransport: dictionary) { self.onSend?(message) }
                self.lock.lock()
                if let message = try? LoanMessage.decode(fromTransport: dictionary) {
                    self.sent.append(message)
                }
                let pending = self.sentExpectations
                self.sentExpectations = []
                self.lock.unlock()
                pending.forEach { $0.fulfill() }
            },
            serviceConfigurations: { [weak self] in
                guard let self = self else { return [] }
                self.lock.lock(); defer { self.lock.unlock() }
                return self.serviceConfigs
            },
            addPumpEvents: { [weak self] events, completeUpTo, loanEndsNow, completion in
                guard let self = self else { completion(nil); return }
                // Capture the doses inside the pump events so existing count assertions hold.
                self.lock.lock()
                self.addedDoses.append(events.compactMap { $0.dose })
                self.completeUpToTimes.append(completeUpTo)
                let hold = self.holdPumpEventWrites
                if hold { self.heldPumpEventWrite = completion; self.heldPumpEvents = events }
                let failure = self.pumpEventWriteError
                let store = self.realDoseStore
                if !hold, failure == nil, store == nil { self.savedLoanDoses += events.compactMap(\.dose) }
                self.lock.unlock()
                if let failure, !hold { completion(failure); return }
                if let store, !hold {
                    // As the app wires it.
                    Task {
                        do {
                            let amended = try await store.saveLoanRecords(events, completeUpTo: completeUpTo,
                                                                         phoneHasReleasedThePod: MockPumpManager.testConnectionReleased,
                                                                         loanEndsNow: loanEndsNow)
                            self.lock.lock(); self.amendedDoses.append(contentsOf: amended); self.lock.unlock()
                            completion(nil)
                        } catch { completion(error) }
                    }
                    return
                }
                if !hold { completion(nil) }
            },
            addCarb: { [weak self] entry, completion in
                // Raw append: the controller's guards must not hide behind a store dedupe.
                self?.lock.lock(); self?.addedCarbs.append(entry); self?.lock.unlock()
                completion(nil)
            },
            watchReadsCGM: watchReadsCGM,
            scheduleOverride: { [weak self] in
                guard let self = self else { return nil }
                self.lock.lock(); defer { self.lock.unlock() }
                return self.phoneScheduleOverride
            },
            applyScheduleOverride: { [weak self] override, changedAt in
                guard let self = self else { return }
                self.lock.lock(); self.appliedOverrideChanges.append((override, changedAt)); self.phoneScheduleOverride = override; self.lock.unlock()
            },
            skipLoanGlucoseUploads: { [weak self] services in
                self?.lock.lock(); self?.glucoseUploadSkips.append(services); self?.lock.unlock()
            },
            doseHistory: { [weak self] start, completion in
                guard let self = self else { return completion([]) }
                self.lock.lock(); let history = self.phoneDoseHistory + self.savedLoanDoses; let store = self.realDoseStore; self.lock.unlock()
                // As the app wires it.
                if let store {
                    Task { completion(history + ((try? await store.getNormalizedDoseEntries(start: start)) ?? [])) }
                    return
                }
                completion(history)
            },
            overrideHistory: { [weak self] start, completion in
                guard let self = self else { return completion([]) }
                self.lock.lock(); self.overrideHistoryAskedFrom = start; let history = self.phoneOverrideHistory; self.lock.unlock()
                completion(history)
            },
            settingsHistory: { [weak self] start, end, completion in
                guard let self = self else { return completion(nil) }
                self.lock.lock(); self.settingsHistoryAskedFor = DateInterval(start: start, end: end); let history = self.phoneSettingsHistory; self.lock.unlock()
                completion(history)
            },
            glucoseAlertSettings: { [weak self] completion in completion(self?.glucoseAlertSettings) },
            issueNotice: { [weak self] title, _ in
                guard let self = self else { return }
                self.lock.lock(); self.notices.append(title); self.lock.unlock()
            },
            isConnectionReady: { [weak self] in self?.connectionReady ?? true },
            cancelTempBasalAfterPodReturn: { [weak self] completion in
                guard let self = self else { return completion(nil) }
                self.lock.lock(); self.cancelCalls += 1; let error = self.cancelError; self.lock.unlock()
                completion(error)
            },
            issueUrgentNotice: { [weak self] title, body in
                guard let self = self else { return }
                self.lock.lock(); self.urgentNotices.append(title); self.urgentNoticeBodies.append(body); self.lock.unlock()
            },
            bookGapDose: { [weak self] entry, completion in
                guard let self = self else { return completion(false) }
                self.lock.lock(); self.bookedGapDoses.append(entry); let store = self.realDoseStore; let hold = self.holdGapBooking
                if hold { self.heldGapBooking = completion }
                self.lock.unlock()
                if hold { return }
                // As the app wires it.
                if let store {
                    Task { completion((try? await store.addDoses([entry], from: nil)) != nil) }
                    return
                }
                completion(true)
            },
            deleteGapDose: { [weak self] sync, completion in
                guard let self = self else { return completion(false) }
                self.lock.lock(); self.deletedGapSyncs.append(sync); let ok = self.gapDeleteSucceeds; self.lock.unlock()
                completion(ok)
            },
            addDosingDecisions: { [weak self] decisions, uploadedBy, completion in
                guard let self = self else { return completion(.success(0)) }
                self.lock.lock(); self.addedDosingDecisions.append(decisions); self.decisionsUploadedBy.append(uploadedBy); self.lock.unlock()
                completion(.success(decisions.count))
            },
            addDoseMetadata: { [weak self] metadata, completion in
                guard let self = self else { return completion(.success(0)) }
                self.lock.lock(); self.addedDoseMetadata.append(metadata); self.lock.unlock()
                completion(.success(metadata.count))
            },
            addAlerts: { [weak self] alerts, completion in
                guard let self = self else { return completion(.success(0)) }
                self.lock.lock(); self.addedAlerts.append(alerts); self.lock.unlock()
                completion(.success(alerts.count))
            },
            addDeviceLogEntries: { [weak self] entries, completion in
                guard let self = self else { return completion(.success(0)) }
                self.lock.lock(); self.addedDeviceLog.append(entries); self.lock.unlock()
                completion(.success(entries.count))
            },
            whenProtectedDataAvailable: whenProtectedDataAvailable,
            beginReclaimBackgroundTask: { [weak self] in
                guard let self = self else { return }
                self.lock.lock(); self.backgroundTaskBegins += 1; self.lock.unlock()
            },
            endReclaimBackgroundTask: { [weak self] in
                guard let self = self else { return }
                self.lock.lock(); self.backgroundTaskEnds += 1; self.lock.unlock()
            },
            isBluetoothPoweredOff: bluetoothPoweredOff,
            takeBackWaitsForRecords: takeBackWaitsForRecords,
            logLoanLine: { [weak self] line in
                guard let self = self else { return }
                self.lock.lock(); self.diags.append(line); self.lock.unlock()
            },
            latestGlucoseDate: latestGlucose ?? { now() },   // by default the phone is beside the body: a reading just now
            now: now,
            stateDirectory: stateDir,
            addNotification: { [weak self] request in
                guard let self = self else { return }
                self.lock.lock(); self.addedNotifications.append(request); self.lock.unlock()
            },
            removeNotifications: { [weak self] ids in
                guard let self = self else { return }
                self.lock.lock(); self.removedNotifications.append(contentsOf: ids); self.lock.unlock()
            }
        ))
    }

    /// Release a hand-back commit parked by `holdPumpEventWrites`.
    func releaseHeldPumpEventWrite() {
        lock.lock()
        let completion = heldPumpEventWrite; heldPumpEventWrite = nil
        if completion != nil, realDoseStore == nil { savedLoanDoses += heldPumpEvents.compactMap(\.dose) }
        heldPumpEvents = []
        lock.unlock()
        completion?(nil)
    }

    func diagMatching(_ needle: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return diags.first { $0.contains(needle) }
    }

    /// Setup that could not complete. Thrown rather than fatal.
    enum SetupFailure: Error { case noGrant }

    /// Wait until the controller's send fires once more.
    func expectSend() -> XCTestExpectation {
        let e = expectation(description: "message sent")
        lock.lock(); sentExpectations.append(e); lock.unlock()
        return e
    }

    func lastSent() -> LoanMessage? {
        lock.lock(); defer { lock.unlock() }
        return sent.last
    }

    /// The ack fires the send expectation a hair before the post-commit transition runs; poll
    /// instead of racing it.
    func waitForState(_ controller: PodLoanPhoneController, _ state: PodLoanPhoneController.State) {
        waitUntil(timeout: 5, "state \(state.rawValue)") { controller.state == state }
    }

    /// Carbs the phone actually committed, for the watch->phone round-trip tests.
    func carbEvent(seq: Int, grams: Double, at date: Date, absorption: TimeInterval,
                   foodType: String? = nil, enteredAt: Date? = nil) -> LoanEvent {
        LoanEvent(id: UUID(), seq: seq, provenance: .confirmed,
                  record: LoanDoseRecord(kind: .carb, startDate: date, amount: grams, absorptionTime: absorption,
                                         note: foodType, userCreatedDate: enteredAt),
                  loggedAt: date)
    }

    private func makeEvent(seq: Int, units: Double, at date: Date) -> LoanEvent {
        LoanEvent(id: UUID(), seq: seq, provenance: .confirmed,
                  record: LoanDoseRecord(kind: .bolus, startDate: date, amount: units), loggedAt: date)
    }

    func tempEvent(seq: Int, rate: Double, start: Date, durationMinutes: Double) -> LoanEvent {
        LoanEvent(id: UUID(), seq: seq, provenance: .confirmed,
                  record: LoanDoseRecord(kind: .tempBasal, startDate: start,
                                         endDate: start.addingTimeInterval(durationMinutes * 60), unitsPerHour: rate),
                  loggedAt: start)
    }

    /// Drives a controller to LOANED at epoch 1. A settle-window denial is retried as a user
    /// would; any other non-grant reply is fatal.
    @discardableResult
    func establishLoan(_ controller: PodLoanPhoneController) -> LoanGrant {
        var grant: LoanGrant?
        for _ in 0..<25 {
            let grantSent = expectSend()
            controller.handleIncoming(userInfo: try! LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
            wait(for: [grantSent], timeout: 5)
            if case .grant(let g)? = lastSent() { grant = g; break }
            if case .denied? = lastSent() { spinMain(0.1); continue }
            break
        }
        guard let grant else {
            XCTFail("expected a grant, got \(String(describing: lastSent()))")
            fatalError()
        }
        // takeoverComplete sends nothing, so poll the state. Setup, not the thing under test: a slow
        // simulator gets time, and the confirmation is resent (ignored once loaned).
        let status = LoanPodStatus(timestamp: Date(), deliveredUnits: 10, reservoirLevel: nil, isSuspended: false, faultCode: nil)
        let confirmation = try! LoanMessage.takeoverComplete(TakeoverComplete(epoch: grant.epoch, firstPodStatus: status)).transportDictionary()
        let deadline = Date().addingTimeInterval(15)
        var lastSentAt = Date.distantPast
        while controller.state != .loaned, Date() < deadline {
            if Date().timeIntervalSince(lastSentAt) >= 2 {
                controller.handleIncoming(userInfo: confirmation)
                lastSentAt = Date()
            }
            spinMain(0.02)
        }
        XCTAssertEqual(controller.state, .loaned, "setup: the loan did not become active")
        return grant
    }

    // MARK: - Grant path

    func testGrantFlowReachesLoanedAndPausesDosing() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        XCTAssertEqual(grant.epoch, 1)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "grant must release the pod connection")
        XCTAssertTrue(controller.holdsAutomaticDosing, "the phone's dosing is held from the grant")
        XCTAssertEqual(controlCalls, [true], "the release is announced once, for the phone's Loop-Failure warnings")
        XCTAssertEqual(grant.sharedPumpConfiguration?.managerIdentifier, pump.pluginIdentifier,
                       "the grant carries the pump's exported configuration")
        XCTAssertFalse(grant.therapySettingsRaw.isEmpty)
    }

    func testGrantDeniedOnIncompleteSettings() throws {
        settings.maximumBolus = nil  // deny, never default
        let controller = makeController()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())

        // The refusal is observed on the wire; the watch shows the reason.
        waitUntil(timeout: 5, "refused") {
            if case .denied? = self.lastSent() { return true }
            return false
        }
        XCTAssertEqual(controller.state, .owner)
        XCTAssertFalse(controller.holdsAutomaticDosing, "denied grant must not touch dosing")
        XCTAssertTrue(controlCalls.isEmpty, "the pump was never released, so the warnings stand")
        XCTAssertFalse(notices.contains("Sport Mode Not Started"), "the phone must not duplicate the watch's refusal reason")
        if case .grant? = lastSent() { XCTFail("no grant may be sent on refusal") }
    }

    /// A stranded non-owner state recovers on a fresh request and grants afresh at once, numbered above
    /// the stranded loan, with the pod out of this phone's reach.
    func testStrandedStateRecoversOnNewRequest() throws {
        // A take-back still reaching for the pod is the only way to be in reclaimPending.
        PodLoanPhoneController.takeBackLinkLimit = 60
        let controller = makeController()
        let first = establishLoan(controller)
        connectionReady = false
        controller.reclaimNow()
        waitForState(controller, .reclaimPending)

        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitUntil(timeout: 5, "a fresh grant") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.sent.contains { if case .grant(let g) = $0 { return g.epoch > first.epoch }; return false }
        }
        XCTAssertEqual(controller.state, .grantOffered)
    }

    /// A transport redelivery of the same request is ignored: exactly one grant, pod stays released.
    func testDuplicateRequestRedeliveryIsIgnored() throws {
        let controller = makeController()
        let request = LoanRequest(watchBuild: "t")          // ONE id, sent twice by the transport

        let granted = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(request).transportDictionary())
        wait(for: [granted], timeout: 5)
        guard case .grant? = lastSent() else { return XCTFail("expected a grant on the first copy") }
        waitForState(controller, .grantOffered)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the grant released the pod")

        let epochAfterFirst = grantedEpochs().last
        XCTAssertEqual(grantedEpochs().count, 1, "one request, one grant")

        // The grant count is what bites: a second copy would re-grant under a new epoch.
        controller.handleIncoming(userInfo: try LoanMessage.request(request).transportDictionary())
        settle()
        XCTAssertEqual(grantedEpochs().count, 1,
                       "a redelivered request must not mint a second grant")
        XCTAssertEqual(grantedEpochs().last, epochAfterFirst,
                       "the epoch the watch is acting on must not be superseded")
        XCTAssertFalse(sentKinds().contains("denied"),
                       "a redelivered request must not produce a denial")
        XCTAssertEqual(controller.state, .grantOffered, "state must be untouched by a redelivery")
        XCTAssertTrue(MockPumpManager.testConnectionReleased,
                      "the redelivery must not re-arm/reclaim the released pod")
    }

    /// Epochs of every grant sent so far — the count is the invariant a redelivered request
    /// must not change.
    private func grantedEpochs() -> [Int] {
        lock.lock(); defer { lock.unlock() }
        return sent.compactMap { if case .grant(let g) = $0 { return g.epoch } else { return nil } }
    }

    private func sentKinds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return sent.map { message in
            switch message {
            case .grant: return "grant"
            case .denied: return "denied"
            case .nack: return "nack"
            default: return "other"
            }
        }
    }

    /// Let the controller's serial queue drain when the expectation is that NOTHING is sent.
    func settle(_ seconds: TimeInterval = 0.6) {
        let e = expectation(description: "queue settled")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { e.fulfill() }
        wait(for: [e], timeout: seconds + 2)
    }

    /// The dedupe keys on identity, not on "a request arrived recently" — a genuine retry
    /// carries a fresh ID and must still be honoured.
    func testFreshRequestAfterDuplicateStillHandled() throws {
        let controller = makeController()
        let first = LoanRequest(watchBuild: "t")
        let granted = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(first).transportDictionary())
        wait(for: [granted], timeout: 5)
        controller.handleIncoming(userInfo: try LoanMessage.request(first).transportDictionary())

        // A NEW request (fresh id) while .grantOffered takes the recovery path as before.
        let second = LoanRequest(watchBuild: "t")
        XCTAssertNotEqual(first.requestID, second.requestID, "each request mints its own id")
        let responded = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(second).transportDictionary())
        wait(for: [responded], timeout: 5)
        // Grant or deny is state-dependent; the invariant is that it was NOT silently dropped.
        switch lastSent() {
        case .grant?, .denied?: break
        default: XCTFail("a fresh request must be handled, got \(String(describing: lastSent()))")
        }
    }

    // MARK: - Watch-entered carbs follow the pod home

    /// During a loan the watch raises the glucose alerts; they come back to the phone with the pod.
    func testTheWatchOwnsAlertsDuringALoan() {
        let controller = makeController()
        XCTAssertFalse(controller.watchOwnsAlerts, "no loan: the phone's alerts")

        _ = establishLoan(controller)
        XCTAssertTrue(controller.watchOwnsAlerts, "a loan: the watch's")
    }

    /// A wrist carb lands in the phone's CarbStore intact at hand-back.
    func testWatchCarbRoundTripsToThePhoneOnHandback() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let mealAt = Date().addingTimeInterval(-.minutes(20))
        let enteredAt = mealAt.addingTimeInterval(.minutes(5))

        let acked = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [carbEvent(seq: 1, grams: 42, at: mealAt, absorption: .hours(3),
                                                     foodType: "🌮", enteredAt: enteredAt)],
                                  tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [acked], timeout: 5)
        waitForState(controller, .owner)

        XCTAssertEqual(addedCarbs.count, 1, "the wrist carb must reach the phone's CarbStore")
        guard let carb = addedCarbs.first else { return }
        XCTAssertEqual(carb.quantity.doubleValue(for: .gram), 42, accuracy: 0.001, "grams must survive the fold")
        XCTAssertEqual(carb.startDate.timeIntervalSince1970, mealAt.timeIntervalSince1970, accuracy: 1,
                       "meal time must survive — absorption is computed from it")
        XCTAssertEqual(carb.absorptionTime ?? -1, .hours(3), accuracy: 1,
                       "absorption interval must survive; without it the phone re-derives a default curve")
        XCTAssertEqual(carb.date.timeIntervalSince1970, enteredAt.timeIntervalSince1970, accuracy: 1,
                       "entered when the wrist entered it, not at the hand-back: stock filters on it")
        XCTAssertEqual(carb.foodType, "🌮")
    }

    /// CarbStore cannot dedupe carbs, so a redelivered offer commits once via the committed-ID gate.
    func testRedeliveredCarbCommitsOnlyOnce() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let mealAt = Date().addingTimeInterval(-.minutes(10))
        let event = carbEvent(seq: 1, grams: 30, at: mealAt, absorption: .hours(2))

        let first = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [event], tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [first], timeout: 5)
        XCTAssertEqual(addedCarbs.count, 1, "first delivery commits the carb")

        // Same offer, same event id — the watch resends until acked, so this is routine.
        let second = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [second], timeout: 5)
        XCTAssertEqual(addedCarbs.count, 1,
                       "a redelivered carb must NOT be committed twice — COB would inflate on every resend")
    }

    /// Carbs and insulin arrive through different stores; a drain carrying both must not let one
    /// interfere with the other.
    func testMixedCarbAndBolusDrainLandsInBothStores() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let at = Date().addingTimeInterval(-.minutes(5))

        let acked = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [makeEvent(seq: 1, units: 2.5, at: at),
                                           carbEvent(seq: 2, grams: 15, at: at, absorption: .hours(2))],
                                  tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [acked], timeout: 5)
        waitForState(controller, .owner)

        XCTAssertEqual(addedCarbs.count, 1, "the carb landed")
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.count, 1, "the bolus landed")
    }

    /// A wrist carb committed by an interim drain, then deleted on the wrist: the delete carries
    /// the event ID the phone stored it under, so the phone's match removes it.
    func testAWristDeleteAfterAnInterimCommitRemovesThePhonesCarb() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        var phoneCarbs: [StoredCarbEntry] = []
        controller.deps.addCarb = { entry, done in
            self.lock.lock(); phoneCarbs.append(StoredCarbEntry(startDate: entry.startDate, quantity: entry.quantity, syncIdentifier: entry.syncIdentifier)); self.lock.unlock()
            done(nil)
        }
        controller.deps.deleteCarb = { gone, done in
            self.lock.lock(); let before = phoneCarbs.count; phoneCarbs.removeAll(where: gone.matches); let hit = phoneCarbs.count < before; self.lock.unlock()
            done(hit ? nil : NSError(domain: "test", code: 404))
        }
        let now = Date()
        let carb = carbEvent(seq: 1, grams: 30, at: now.addingTimeInterval(-.minutes(10)), absorption: .hours(3))

        let committed = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now, finalStatus: nil, odometer: nil,
            events: [carb], tombstones: [], recovered: false, released: false)).transportDictionary())
        wait(for: [committed], timeout: 5)
        lock.lock(); XCTAssertEqual(phoneCarbs.map(\.syncIdentifier), [carb.id.uuidString]); lock.unlock()

        let delete = LoanEvent(id: UUID(), seq: 2, provenance: .confirmed,
                               record: LoanDoseRecord(kind: .carbDeleted, startDate: carb.record.startDate, amount: 30,
                                                      syncIdentifier: carb.id.uuidString),
                               loggedAt: now)
        let deleted = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now.addingTimeInterval(60), finalStatus: nil, odometer: nil,
            events: [delete], tombstones: [], recovered: false, released: false)).transportDictionary())
        wait(for: [deleted], timeout: 5)

        lock.lock(); XCTAssertTrue(phoneCarbs.isEmpty, "the phone's copy is gone"); lock.unlock()
        XCTAssertNotNil(diagMatching("carb delete from the watch applied"))
        XCTAssertNil(diagMatching("carb delete from the watch failed"))
    }

    /// A force reclaim records committed IDs, so a redelivered offer does not re-add the carb.
    func testForceReclaimThenRedeliveryCommitsCarbOnce() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let mealAt = Date().addingTimeInterval(-.minutes(15))
        let event = carbEvent(seq: 1, grams: 25, at: mealAt, absorption: .hours(3))

        // The watch streams the carb, then goes unreachable before any hand-back completes.
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [event], tombstones: [])).transportDictionary())
        settle()

        // The phone gives up and force-reclaims — this commits the staged carb.
        controller.forceReclaimToOwner(reason: "test: watch unreachable")
        waitForState(controller, .owner)
        let afterReclaim = addedCarbs.count
        XCTAssertEqual(afterReclaim, 1, "force-reclaim commits the staged carb once")

        // The watch reconnects and redelivers, as its resend loop does — no ack was ever sent.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [event], tombstones: [], recovered: true)).transportDictionary())
        settle()

        XCTAssertEqual(addedCarbs.count, 1,
                       "the redelivered carb must NOT be committed again after a force-reclaim — " +
                       "duplicates here mirror into every later grant and inflate COB")
    }

    /// A force parked behind the final commit is dropped when that commit closes the loan.
    func testForceDeferredBehindTheFinalCommitIsDroppedByTheClose() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // Park the commit so the force has something to defer behind.
        holdPumpEventWrites = true
        let event = makeEvent(seq: 1, units: 0.6, at: clock.addingTimeInterval(-.minutes(3)))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: clock, finalStatus: nil, odometer: nil,
                          events: [event], tombstones: [], recovered: false)).transportDictionary())
        waitUntil(timeout: 5, "commit parked") {
            self.lock.lock(); defer { self.lock.unlock() }; return self.heldPumpEventWrite != nil
        }

        // A take-back, or a new Start — either lands here mid-write.
        controller.forceReclaimToOwner(reason: "test: force lands mid-commit")
        XCTAssertNotNil(controller.pendingForceReclaimReason,
                        "a force must park behind a write in flight")

        let ackSent = expectSend()
        holdPumpEventWrites = false
        releaseHeldPumpEventWrite()
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        settle()

        XCTAssertNil(controller.pendingForceReclaimReason,
                     "the hand-back satisfies the force: records committed, radio back, judged by the close")
        XCTAssertNil(diagMatching("take-back check armed"),
                     "no second audit — its expectation is bare schedule fill against an emptied staging area")
        XCTAssertNil(diagMatching("take-back check impossible"))
        XCTAssertTrue(urgentNotices.isEmpty, "a hand-back that went perfectly raises no urgent notice")
    }

    /// A stale offer commits no carbs.
    func testStaleOfferDoesNotCommitCarbs() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let mealAt = Date().addingTimeInterval(-.minutes(15))

        // Close the loan cleanly so the epoch advances; a later offer on the OLD epoch is stale.
        let acked = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [acked], timeout: 5)
        waitForState(controller, .owner)
        let baseline = addedCarbs.count

        // A stale offer arrives carrying a carb.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch - 1, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [carbEvent(seq: 9, grams: 40, at: mealAt, absorption: .hours(3))],
                          tombstones: [], recovered: false)).transportDictionary())
        settle()

        XCTAssertEqual(addedCarbs.count, baseline,
                       "a stale offer must not commit carbs — it records no IDs, so every resend would add another")
    }

    /// The override: forceReclaimToOwner returns to owner and restores dosing.
    func testForceReclaimReturnsToOwner() throws {
        let controller = makeController()
        establishLoan(controller)
        controller.reclaimNow()
        waitForState(controller, .owner)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "pod reclaimed on force")
        // With no delivered total to check against, the user is told; the loop is not turned off.
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
        XCTAssertTrue(urgentNotices.contains("Insulin Not Checked After Sport Mode"))
    }

    // MARK: - Dosing decisions from the watch

    /// The dose ids the watch's doses carry reach the phone's dose entries, through the
    /// hand-back's write.
    func testWatchDoseIdsReachThePhonesDoseEntries() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let at = Date().addingTimeInterval(-.minutes(10))
        let bolusDose = UUID(), tempDose = UUID()
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: at, amount: 1.5, doseId: bolusDose),
                              loggedAt: at)
        let temp = LoanEvent(id: UUID(), seq: 2, provenance: .confirmed,
                             record: LoanDoseRecord(kind: .tempBasal, startDate: at, endDate: at.addingTimeInterval(.minutes(5)),
                                                    unitsPerHour: 2.0, doseId: tempDose),
                             loggedAt: at)

        let acked = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [bolus, temp], tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [acked], timeout: 5)
        waitForState(controller, .owner)

        let doses = addedDoses.flatMap { $0 }
        XCTAssertEqual(doses.first { $0.type == .bolus }?.doseId, bolusDose)
        XCTAssertEqual(doses.first { $0.type == .tempBasal }?.doseId, tempDose)
    }

    /// The watch's decisions for a loan this phone granted go to the store; a loan it never
    /// granted (a later epoch) is ignored.
    func testWatchDosingDecisionsAreAddedOnlyForALoanThisPhoneGranted() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let decisions = [StoredDosingDecision(reason: "loop"), StoredDosingDecision(reason: "updateRemoteRecommendation")]

        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch + 1, decisions: decisions))
        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch, decisions: decisions))
        waitUntil(timeout: 5, "the granted loan's decisions handed over") { self.lock.lock(); defer { self.lock.unlock() }; return !self.addedDosingDecisions.isEmpty }
        settle()

        XCTAssertEqual(addedDosingDecisions.count, 1, "only the granted loan's")
        XCTAssertEqual(addedDosingDecisions.first?.map(\.id), decisions.map(\.id))
    }

    /// The services the watch confirmed it uploaded the decisions to reach the import, which skips
    /// their uploads; none confirmed, none skipped.
    func testTheWatchsUploadConfirmationReachesTheDecisionImport() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch, decisions: [StoredDosingDecision(reason: "loop")],
                                                      uploadsConfirmed: ["NightscoutService": ["Glucose", "DosingDecision"]]))
        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch, decisions: [StoredDosingDecision(reason: "loop")]))
        waitUntil(timeout: 5, "both handed over") { self.lock.lock(); defer { self.lock.unlock() }; return self.decisionsUploadedBy.count == 2 }
        lock.lock(); let uploadedBy = decisionsUploadedBy; lock.unlock()
        XCTAssertEqual(uploadedBy, [["NightscoutService"], []])
    }

    /// The watch's alert records for a loan this phone granted go to the alert store, with the
    /// decisions; a loan it never granted is ignored.
    func testWatchAlertsAreAddedOnlyForALoanThisPhoneGranted() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let content = Alert.Content(title: "Low Reservoir", body: "Change Pod soon.", acknowledgeActionButtonLabel: "OK")
        let alerts = [SyncAlertObject(identifier: Alert.Identifier(managerIdentifier: "Omnipod", alertIdentifier: "lowReservoir"),
                                      trigger: .immediate, interruptionLevel: .timeSensitive, foregroundContent: content,
                                      backgroundContent: content, sound: nil, metadata: nil, issuedDate: Date().addingTimeInterval(-600),
                                      acknowledgedDate: nil, retractedDate: nil, syncIdentifier: UUID())]

        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch + 1, decisions: [], alerts: alerts))
        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch, decisions: [], alerts: alerts))
        waitUntil(timeout: 5, "the granted loan's alerts handed over") { self.lock.lock(); defer { self.lock.unlock() }; return !self.addedAlerts.isEmpty }
        settle()

        XCTAssertEqual(addedAlerts.count, 1, "only the granted loan's")
        XCTAssertEqual(addedAlerts.first?.map(\.syncIdentifier), alerts.map(\.syncIdentifier))
    }

    /// The watch's device log lines for a loan this phone granted go to the device log; a loan
    /// it never granted is ignored.
    func testWatchDeviceLogIsAddedOnlyForALoanThisPhoneGranted() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let lines = [LoanDeviceLogEntry(StoredDeviceLogEntry(type: .send, managerIdentifier: "Omni", deviceIdentifier: "177E6B7D",
                                                             message: "177e6b7d34030e01070200", timestamp: Date().addingTimeInterval(-600)))]

        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch + 1, decisions: [], deviceLog: lines))
        controller.handleWatchLoanHistory(LoanHistory(epoch: grant.epoch, decisions: [], deviceLog: lines))
        waitUntil(timeout: 5, "the granted loan's lines handed over") { self.lock.lock(); defer { self.lock.unlock() }; return !self.addedDeviceLog.isEmpty }
        settle()

        XCTAssertEqual(addedDeviceLog, [lines], "only the granted loan's")
    }

    /// Yielding to an inferred loan closes the settle window: a phone that has stood down stops
    /// chasing the pod and keeps it released.
    func testYieldingToAnInferredLoanClosesTheSettleWindow() throws {
        let controller = makeController()
        establishLoan(controller)
        connectionReady = false                       // the pod never answers: the window stays open
        controller.forceReclaimToOwner(reason: "test: the pod's link dropped after the take-back")
        waitForState(controller, .owner)
        XCTAssertTrue(controller.isReclaimSettling, "the settle window is open to begin with")

        // The phone concludes another controller is running the pod and stands down.
        controller.engageInferredLoanYield(evidence: "test: evidence of a live foreign loan")
        waitUntil(timeout: 5, "settle window closed") { !controller.isReclaimSettling }
        XCTAssertNotNil(diagMatching("stopped reconnecting to the pod"))
        // The hold the settle was carrying is released with it. Counts are not symmetric here —
        // production's `begin` ends any previous hold first, so only one is ever outstanding.
        lock.lock(); let ends = backgroundTaskEnds; lock.unlock()
        XCTAssertGreaterThanOrEqual(ends, 1, "closing the window releases the background hold it carried")

        settle(3)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the dosing gate stays released")
    }

    /// Standing aside while the pod driver keeps the pod (a command to it is unconfirmed): the phone
    /// holds its dosing anyway and books nothing, and the next pump report, which follows an exchange
    /// with the pod, asks the driver again; once it lets go, the pod is released.
    func testStandingAsideHoldsDosingAndAsksAgainWhenTheDriverKeepsThePod() throws {
        let controller = makeController()
        MockPumpManager.testKeepsControl = true
        controller.engageInferredLoanYield(evidence: "test: the watch started without this phone")
        XCTAssertTrue(controller.yieldingToInferredLoan)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the driver kept the pod")
        XCTAssertTrue(controller.holdsAutomaticDosing, "the phone does not dose beside the watch")

        let reported = expectation(description: "pump report handled")
        controller.checkOwnPumpTotal { reported.fulfill() }
        wait(for: [reported], timeout: 5)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the command is still unconfirmed")
        XCTAssertTrue(controller.holdsAutomaticDosing)

        MockPumpManager.testKeepsControl = false     // the exchange settled the command
        let settled = expectation(description: "next pump report handled")
        controller.checkOwnPumpTotal { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the driver let go at the next report")
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertTrue(addedDoses.isEmpty, "nothing booked while standing aside")
    }

    /// Standing aside while the pod driver keeps the pod: the phone runs no loop cycle to talk to the pod,
    /// so it reads the pod itself. The read settles the command, and the driver lets go when asked again.
    func testStandingAsideReadsThePodSoTheDriverLetsGo() {
        let controller = makeController()
        MockPumpManager.testKeepsControl = true
        MockPumpManager.testReadSettlesCommand = true
        controller.engageInferredLoanYield(evidence: "test: the watch started without this phone")
        XCTAssertTrue(controller.holdsAutomaticDosing, "the phone does not dose beside the watch")

        waitUntil(timeout: 5, "the driver let go after the read") { MockPumpManager.testConnectionReleased }
        XCTAssertEqual(MockPumpManager.testForcedReadCount, 1, "one read of the pod")
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertTrue(addedDoses.isEmpty, "nothing booked while standing aside")
    }

    /// The read made on standing aside can end after the pod is back, here after a take-back that read
    /// the pod itself. Ending then, it must not let go of the pod: the phone would show the pod on the
    /// watch while the watch has no loan, and nothing would loop.
    func testAReadThatEndsAfterATakeBackDoesNotLetGoOfThePod() {
        let controller = makeController()
        MockPumpManager.testKeepsControl = true          // a command to the pod is unconfirmed
        MockPumpManager.testHoldsNextRead = true
        controller.engageInferredLoanYield(evidence: "test: the watch started without this phone")
        waitUntil(timeout: 5, "the stand-aside read is under way") { MockPumpManager.testHeldRead != nil }
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the driver keeps the pod while its command is unconfirmed")

        controller.reclaimNow()
        waitForState(controller, .owner)
        XCTAssertFalse(controller.yieldingToInferredLoan)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the take-back holds the pod")

        // The take-back's exchange settled the command; then the stand-aside read ends.
        MockPumpManager.testKeepsControl = false
        MockPumpManager.testHeldRead?.resume()
        MockPumpManager.testHeldRead = nil
        drainMainQueue(hops: 3)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the phone keeps the pod it took back")
        XCTAssertFalse(controller.isPodLoanedOut)
    }

    /// A pump report while a take-back from a yield reaches for the pod must not let go of it: the
    /// take-back has taken the pod driver back, though the yield lasts until the take-back finishes.
    func testAPumpReportDuringATakeBackFromAYieldDoesNotLetGoOfThePod() {
        PodLoanPhoneController.takeBackLinkLimit = 60
        let controller = makeController()
        controller.engageInferredLoanYield(evidence: "test: the watch started without this phone")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "standing aside, the driver let go")

        connectionReady = false
        controller.reclaimNow()
        waitForState(controller, .reclaimPending)
        XCTAssertTrue(controller.yieldingToInferredLoan, "the yield ends when the take-back finishes")
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the take-back took the driver back")

        let reported = expectation(description: "pump report handled")
        controller.checkOwnPumpTotal { reported.fulfill() }
        wait(for: [reported], timeout: 5)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the take-back keeps the pod")

        connectionReady = true
        waitForState(controller, .owner)
        XCTAssertFalse(MockPumpManager.testConnectionReleased)
    }

    /// A re-Start before the phone has read the pod after a take-back: granted at once. The watch, on
    /// the body, judges whether the pod answers; the phone stops reaching for a pod it has lent, and
    /// the take-back's check stays owed.
    func testAStartWhileThePodIsStillReturningIsGranted() throws {
        let controller = makeController()
        let first = establishLoan(controller)
        connectionReady = false                       // the pod is out of this phone's reach
        controller.forceReclaimToOwner(reason: "test: the pod's link dropped after the take-back")
        waitForState(controller, .owner)              // settle window now open

        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitUntil(timeout: 5, "a fresh grant") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.sent.contains { if case .grant(let g) = $0 { return g.epoch == first.epoch + 1 }; return false }
        }
        XCTAssertEqual(controller.state, .grantOffered)
        XCTAssertFalse(controller.isReclaimSettling, "the phone no longer reaches for a pod it has lent")
        XCTAssertNotNil(diagMatching("take-back check still owed: a new loan starts"))
    }

    /// Lets the main queue run until `condition` holds; fails after `timeout`.
    func waitUntil(timeout: TimeInterval, _ label: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting: \(label)") }
            spinMain(0.02)
        }
    }

    // MARK: - Hand-back ordering + idempotency

    func testHandbackCommitsThenAcksThenRestoresOwner() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        let event = makeEvent(seq: 1, units: 1.0, at: Date())
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: nil, events: [event], tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)

        guard case .handbackAck(let ack)? = lastSent() else { return XCTFail("expected ack") }
        XCTAssertEqual(ack.committedCursor, 1)
        XCTAssertFalse(ack.stale)
        XCTAssertEqual(addedDoses.count, 1)
        XCTAssertEqual(addedDoses[0].count, 1, "the bolus event enters the store before the ack")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
        XCTAssertEqual(controlCalls, [true, false], "the take-back is announced once, so the warnings are armed again")
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "pod reclaimed at loan close")
    }

    /// The committed IDs are on disk before the ack leaves: a relaunch after an ack can never
    /// re-commit, and carbs have no identity to dedup a second meal by.
    func testTheAckIsNeverSentBeforeTheCommitIsSaved() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let event = makeEvent(seq: 1, units: 1.0, at: Date())
        var savedAtAck: PodLoanPhoneState?
        let dir = stateDir!
        onSend = { message in
            guard case .handbackAck = message else { return }
            let file = PersistedProperty<[String: Any]>(key: PodLoanPhoneController.stateFileKey, directory: dir)
            savedAtAck = file.wrappedValue.flatMap(PodLoanPhoneState.init(rawValue:))
        }
        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [event], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        XCTAssertEqual(savedAtAck?.committedIDs, [event.id], "the save holding the IDs lands before the ack")
        XCTAssertEqual(savedAtAck?.committedCursor, 1)
    }

    /// A loan saved mid-flight restores field for field; the relaunch pauses dosing at once.
    func testASavedLoanRestoresAndPausesDosing() {
        let committed = UUID(), token = UUID()
        let started = Date(timeIntervalSinceNow: -3600), renewed = Date(timeIntervalSinceNow: -1200)
        var saved = PodLoanPhoneState()
        saved.phase = .loaned
        saved.epoch = 5
        saved.committedCursor = 3
        saved.committedIDs = [committed]
        saved.holdRenewedAt = renewed
        saved.watchUsesSportMode = true
        saved.seizeToken = token
        saved.loanStartedAt = started
        saved.ledger.last = .init(units: 13.0, at: started)
        saved.pendingForceAudit = .init(epoch: 5, deliveredAtStart: 12.5, from: started, loanMinutes: 60)
        saveState { $0 = saved }

        let controller = makeController()
        let p = controller.persisted
        XCTAssertEqual(p.phase, .loaned)
        XCTAssertEqual(p.epoch, 5)
        XCTAssertEqual(p.committedCursor, 3)
        XCTAssertEqual(p.committedIDs, [committed])
        XCTAssertEqual(p.holdRenewedAt, renewed)
        XCTAssertTrue(p.watchUsesSportMode)
        XCTAssertEqual(p.seizeToken, token)
        XCTAssertEqual(p.ledger.last?.units, 13.0, "the ledger's last reading is kept")
        XCTAssertEqual(controller.pendingHandbackAudit?.flavor, .forceReclaim, "the owed verdict re-arms")
        XCTAssertTrue(controller.holdsAutomaticDosing, "dosing is held from launch")
        XCTAssertTrue(controlCalls.isEmpty, "a relaunch mid-loan changes nothing: the pump manager keeps the release itself")
    }

    // MARK: - The phone reads the end-of-loan odometer and cancels the inherited temp

    /// The audit's end reading is the phone's reclaim round-trip, not the watch's stale offer.
    func testHandbackAuditUsesThePhonesOwnOdometerNotTheWatchsStaleOne() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // The watch's endpoint: stale.
        let handedBackAt = Date()
        let odometer = LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: 10.400)
        // What the pod ACTUALLY reads when the phone gets there: half a unit further on.
        MockPumpManager.testOdometer = 10.900

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: handedBackAt, finalStatus: nil,
                                  odometer: odometer, events: [], tombstones: [],
                                  recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        // The provisional line still prints — it is all we have if the pod never comes home.
        XCTAssertNotNil(diagMatching("the watch's count at hand-back"), "the provisional audit must still be logged")

        // Then the reclaim round-trip lands and supersedes it.
        waitUntil(timeout: 8, "authoritative audit") { self.diagMatching("hand-back check:") != nil }
        let line = diagMatching("hand-back check:")!
        XCTAssertTrue(line.contains("delivered 0.900 U"),
                      "delivered must be phone-read latest (10.900) minus the watch's start (10.000) — got: \(line)")
        XCTAssertTrue(line.contains("+0.500 U since the watch's last reading"),
                      "the line must state how much delivery the watch's stale endpoint missed — got: \(line)")
    }

    /// Phone-enforced: the temp the WATCH programmed is cancelled once — and only once the
    /// pod is provably reachable. The watch cannot do this itself; its link is down by then.
    func testInheritedTempIsCancelledOnTheVerifiedReclaimRoundTrip() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        connectionReady = false          // pod not back yet
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        // Nothing is commanded at a pod we cannot reach — that was the whole bug.
        XCTAssertEqual(cancelCalls, 0, "must not command a pod that is not back yet")

        connectionReady = true
        waitUntil(timeout: 8, "reclaim temp cancel") { self.lock.lock(); defer { self.lock.unlock() }; return self.cancelCalls > 0 }
        XCTAssertEqual(cancelCalls, 1, "cancel exactly once per loan, on the verified round-trip")
        // The outcome is logged on the controller's queue after the cancel returns.
        waitUntil(timeout: 5, "cancel outcome logged") { self.diagMatching("temp cancelled: the pod runs the scheduled basal until") != nil }

        // The chase keeps ticking after verification; the audit must not re-fire on later ticks.
        let settle = expectation(description: "no second cancel")
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertEqual(cancelCalls, 1, "one cancel per loan, not one per chase tick")
    }

    /// End with the phone answering the watch but out of the pod's reach (control row 31). The End is
    /// honored, and five minutes later the looper is told nobody is looping. The notice is scheduled at
    /// the End, so it needs no run time, and withdrawn when the phone reads the pod.
    func testAnEndWithThePodOutOfReachSchedulesANoticeThatThePodsAnswerWithdraws() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        lock.lock(); connectionReady = false; removedNotifications = []; lock.unlock()
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        lock.lock(); let scheduled = addedNotifications.filter { $0.identifier == PodLoanPhoneController.NotificationID.podUnreached }; lock.unlock()
        let notice = try XCTUnwrap(scheduled.last, "scheduled when the phone gets the pod back")
        XCTAssertEqual(notice.content.title, "iPhone Can't Reach MockPumpManager")
        XCTAssertEqual(notice.content.body, "Nobody is looping. Start Sport Mode again to resume looping.")
        XCTAssertEqual((notice.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval, 300)
        lock.lock(); let withdrawnEarly = removedNotifications.contains(PodLoanPhoneController.NotificationID.podUnreached); lock.unlock()
        XCTAssertFalse(withdrawnEarly, "it stands while the pod is silent")

        lock.lock(); connectionReady = true; lock.unlock()          // the phone and the pod come together
        waitUntil(timeout: 8, "the pod's answer withdraws the notice") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.removedNotifications.contains(PodLoanPhoneController.NotificationID.podUnreached)
        }
    }

    /// The five minutes run out with the pod still out of reach after an End. The loan's insulin check
    /// stays owed and is made when the pod next answers, as a take-back's is.
    func testAHandBacksCheckIsMadeWhenThePodAnswersAfterTheSettleGaveUp() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        lock.lock(); connectionReady = false; lock.unlock()
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        controller.closeReclaimSettleWindow(reason: "test: the window closed")

        XCTAssertNotNil(diagMatching("hand-back check still owed"))
        XCTAssertNil(diagMatching("hand-back check: delivered"), "nothing ruled yet")
        XCTAssertFalse(controller.holdsAutomaticDosing, "a hand-back brought every record: dosing is not held for its check")

        controller.considerOwedAudit()
        XCTAssertNil(diagMatching("hand-back check owed and the pod is reachable"), "not while the pod is out of reach")

        lock.lock(); connectionReady = true; lock.unlock()
        controller.considerOwedAudit()
        waitUntil(timeout: 8, "the check is made") { self.diagMatching("hand-back check: delivered") != nil }
        waitUntil(timeout: 8, "and the watch's temp is cancelled") { self.lock.lock(); defer { self.lock.unlock() }; return self.cancelCalls > 0 }
    }

    /// A Start that comes before the phone has read the pod after the last End: not refused. The last
    /// loan's check is made on the watch's own last reading, since the next reading will be the watch's.
    func testAStartBeforeThePhoneReadThePodIsGrantedAndClosesTheLastLoansCheck() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        lock.lock(); connectionReady = false; lock.unlock()
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        waitUntil(timeout: 5, "grant") { if case .grant? = self.lastSent() { return true }; return false }

        XCTAssertEqual(controller.state, .grantOffered, "started again at once, with the pod still out of the phone's reach")
        XCTAssertEqual(controller.epoch, grant.epoch + 1)
        XCTAssertNotNil(diagMatching("hand-back check on the watch's last reading (a new loan starts before this phone read the pod)"))
        lock.lock(); let withdrawn = removedNotifications.contains(PodLoanPhoneController.NotificationID.podUnreached); lock.unlock()
        XCTAssertTrue(withdrawn, "the notice is withdrawn: the watch loops again")
    }

    /// The same when the next loan is one the watch starts without the phone: adopting it closes the last
    /// loan's check on the watch's own last reading.
    func testAdoptingAWatchStartedLoanClosesTheLastLoansCheck() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let grant = establishLoan(controller)
        lock.lock(); connectionReady = false; lock.unlock()
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        let next = grant.epoch + 1
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: next, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }
        let cancel = tempEvent(seq: 1, rate: 0, start: Date().addingTimeInterval(-5), durationMinutes: 0)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(DoseRecordBatch(
            epoch: next, events: [cancel], tombstones: [], sentAt: Date(), seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "the watch's loan is adopted") { controller.state == .loaned && controller.epoch == next }

        XCTAssertNotNil(diagMatching("hand-back check on the watch's last reading (a new loan starts before this phone read the pod)"),
                        "the last loan's check is made, not dropped")
    }

    /// When the pod comes home, the watch gets a fresh standing copy at once, with the loan's own doses in
    /// it. The copy it holds is from before the loan; a start without the phone from that one books the
    /// watch's own last boluses as insulin it has no record of.
    func testTheWatchGetsAFreshStandingCopyWhenThePodComesHome() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 12.0
        func copies() -> [DormantGrant] {
            lock.lock(); defer { lock.unlock() }
            return sent.compactMap { if case .dormantGrant(let copy) = $0 { return copy }; return nil }
        }
        let before = copies().count

        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        waitForState(controller, .owner)

        waitUntil(timeout: 5, "a fresh standing copy") { copies().count > before }
        XCTAssertEqual(copies().last?.grant.epoch, grant.epoch + 1, "for the loan that would come next")
    }

    /// A hand-back that comes without a pod reading (the watch let the pod go before the phone's
    /// ack) has nothing to audit, but the watch's temp still ends on the verified round-trip.
    func testInheritedTempIsCancelledWhenTheHandbackCarriesNoReading() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: nil, events: [], tombstones: [], recovered: true, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        waitUntil(timeout: 8, "reclaim temp cancel") { self.lock.lock(); defer { self.lock.unlock() }; return self.cancelCalls > 0 }
        waitUntil(timeout: 5, "cancel outcome logged") { self.diagMatching("temp cancelled: the pod runs the scheduled basal until") != nil }
        XCTAssertNil(diagMatching("hand-back check:"), "no reading from the watch means no audit")
        XCTAssertEqual(cancelCalls, 1)
    }

    /// A failed cancel is a logged diagnostic, not a stall: the pod keeps running the watch's last
    /// automatic rate (computed from real CGM data minutes ago) until the phone's next cycle.
    func testFailedInheritedTempCancelIsLoggedAndDoesNotBlockTheReclaim() throws {
        struct Boom: Error {}
        let controller = makeController()
        let grant = establishLoan(controller)
        cancelError = Boom()
        MockPumpManager.testOdometer = 11.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 10.5),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        waitUntil(timeout: 8, "failed-cancel diag") { self.diagMatching("could not cancel the watch's temp") != nil }
        XCTAssertEqual(controller.state, .owner, "a failed cancel must not strand the loan state")
        // The audit is independent of the cancel and must still have landed.
        XCTAssertNotNil(diagMatching("hand-back check:"))
    }

    /// If the pod never comes home there is no authoritative reading — and no invented one. The
    /// provisional line stands, and nothing leaks into the NEXT loan's audit.
    func testNoAuthoritativeAuditWhenThePodNeverComesBack() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 10.5),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        let settle = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertNil(diagMatching("hand-back check:"), "no reading means no audit — never a fabricated one")
        XCTAssertEqual(cancelCalls, 0, "no cancel at an unreachable pod")
        XCTAssertNotNil(diagMatching("the watch's count at hand-back"), "the provisional line is what stands")
    }

    // MARK: - A hand-over lost in transit

    /// Drives a controller into `.grantOffered` (grant sent, watch has not confirmed).
    private func offerGrant(_ controller: PodLoanPhoneController) -> LoanGrant {
        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try! LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        // Barrier: `grantOfferedAt` is stamped on the controller's queue.
        drainMainQueue()
        guard case .grant(let grant)? = lastSent() else {
            XCTFail("expected a grant, got \(String(describing: lastSent()))")
            fatalError()
        }
        return grant
    }

    /// The grant's reading survives a relaunch before the watch confirms.
    func testRelaunchBetweenGrantAndTakeoverKeepsTheAuditBase() {
        MockPumpManager.testOdometer = 10.0
        let grant = offerGrant(makeController())
        let relaunched = makeController()
        drainMainQueue()
        XCTAssertEqual(relaunched.epoch, grant.epoch)
        XCTAssertEqual(relaunched.ledgerLast?.units, 10.0, "the grant's reading survives the relaunch")
    }

    /// A loan the watch started alone can be numbered past this phone's count: the grant goes above
    /// the highest number the watch reports, or the watch would refuse it as already seen.
    func testAGrantIsNumberedAboveTheWatchsKnownEpoch() throws {
        saveState { $0.epoch = 109 }
        let controller = makeController()
        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t", knownEpoch: 111)).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        drainMainQueue()
        guard case .grant(let grant)? = lastSent() else { return XCTFail("expected a grant") }
        XCTAssertEqual(grant.epoch, 112)
        XCTAssertEqual(controller.epoch, 112)
    }

    /// The phone answers a Start from what it knows, with no exchange with the pod: the watch reaches the
    /// phone over links that reach further than the phone's pod radio (at home on Wi-Fi), so a Start that
    /// waited on the pod went unanswered with the phone rooms away.
    /// The phone's temp basal is left for the watch to cancel at takeover.
    func testAStartIsGrantedWithoutAnExchangeWithThePod() throws {
        let controller = makeController()
        lock.lock(); connectionReady = false; lock.unlock()          // the pod is out of this phone's reach
        MockPumpManager.testOdometer = 12.0
        let readAt = Date().addingTimeInterval(-.minutes(4))
        MockPumpManager.testOdometerAt = readAt
        MockPumpManager.testForcedReadCount = 0

        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        waitUntil(timeout: 5, "grant") { if case .grant? = self.lastSent() { return true }; return false }

        XCTAssertEqual(controller.state, .grantOffered)
        XCTAssertTrue(controller.holdsAutomaticDosing, "the phone's own loop doses nothing from the grant on")
        XCTAssertEqual(cancelCalls, 0, "no command to the pod")
        XCTAssertEqual(MockPumpManager.testForcedReadCount, 0, "and no read of it")
        let anchor = try XCTUnwrap(controller.ledgerLast)
        XCTAssertEqual(anchor.units, 12.0, accuracy: 0.001)
        XCTAssertEqual(anchor.at.timeIntervalSince(readAt), 0, accuracy: 1, "the phone's last reading keeps its own time")
    }

    /// The fix: an explicit "I never got it" reclaims immediately instead of after 5 min 15 s.
    func testExplicitGrantLostReportReclaimsImmediately() throws {
        let controller = makeController()
        let grant = offerGrant(controller)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the phone releases the pod to hand over")

        let report = StatusReport(epoch: grant.epoch, lastDirectGlucoseAge: nil,
                                  lastEventSeq: 0, podFault: nil, holdsPod: false, knowsGrant: false)
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(report).transportDictionary())

        waitForState(controller, .owner)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the pod comes straight back")
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
    }

    /// A watch mid-takeover also reports `holdsPod: false`; that is not a lost grant.
    func testMidTakeoverReportIsNotMistakenForALostGrant() throws {
        let controller = makeController()
        let grant = offerGrant(controller)

        let report = StatusReport(epoch: grant.epoch, lastDirectGlucoseAge: nil,
                                  lastEventSeq: 0, podFault: nil, holdsPod: false, knowsGrant: true)
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(report).transportDictionary())

        let settle = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertEqual(controller.state, .grantOffered, "a watch that HAS the grant must be left alone")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the pod stays released for the takeover")
    }

    /// `knowsGrant == nil` falls through to the 5-minute timer, never read as a denial.
    func testUnansweredKnowsGrantDoesNotReclaim() throws {
        let controller = makeController()
        let grant = offerGrant(controller)

        let report = StatusReport(epoch: grant.epoch, lastDirectGlucoseAge: nil,
                                  lastEventSeq: 0, podFault: nil, holdsPod: false)   // knowsGrant nil
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(report).transportDictionary())

        let settle = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertEqual(controller.state, .grantOffered, "no information is not a denial")
    }

    /// The added field must survive a round trip, and its absence must decode as "no answer"
    /// rather than failing the whole message.
    func testKnowsGrantRoundTripsAndIsOptionalOnDecode() throws {
        let report = StatusReport(epoch: 7, lastDirectGlucoseAge: 30,
                                  lastEventSeq: 3, podFault: nil, holdsPod: true, knowsGrant: true)
        var transport = try LoanMessage.statusReport(report).transportDictionary()
        guard case .statusReport(let decoded)? = try? LoanMessage.decode(fromTransport: transport) else {
            return XCTFail("round trip failed")
        }
        XCTAssertEqual(decoded.knowsGrant, true)

        // The envelope rides as an encoded Data blob, so strip inside it, not in the outer dict.
        guard let data = transport[LoanProtocol.userInfoKey] as? Data,
              var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return XCTFail("expected an encoded envelope")
        }
        XCTAssertTrue(Self.stripKey("knowsGrant", from: &json), "expected the key to be present to strip")
        transport[LoanProtocol.userInfoKey] = try JSONSerialization.data(withJSONObject: json)

        guard case .statusReport(let old)? = try? LoanMessage.decode(fromTransport: transport) else {
            return XCTFail("a report without knowsGrant must still decode")
        }
        XCTAssertNil(old.knowsGrant, "absent must mean 'could not answer', not false")
        XCTAssertTrue(old.holdsPod, "the rest of the report must be unaffected")
    }

    // MARK: - What a reconciliation difference DOES

    /// One clean loan to the audit; handing back immediately keeps expected ~0, so delivered is the residual.
    private func runLoanToAudit(_ controller: PodLoanPhoneController, deliveredDuringLoan: Double) throws {
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 10.0 + deliveredDuringLoan
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: 10.0),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "authoritative audit") { self.diagMatching("hand-back check:") != nil }
    }

    /// POSITIVE beyond the bound at an ordinary hand-back: the watch's records are complete, so the
    /// difference is reported and nothing is booked. Automatic dosing continues.
    func testLargePositiveResidualAtAHandbackIsReportedNotBooked() throws {
        let controller = makeController()
        try runLoanToAudit(controller, deliveredDuringLoan: 2.0)   // vs ~0 expected

        // The verdict logs first, then notifies: wait on the second.
        waitUntil(timeout: 5, "verdict") {
            guard self.diagMatching("exceeds +0.20") != nil else { return false }
            self.lock.lock(); defer { self.lock.unlock() }
            return self.urgentNotices.contains("Unexplained Insulin")
        }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "complete records: nothing is booked")
        XCTAssertFalse(controller.holdsAutomaticDosing, "automatic dosing continues")
    }

    /// NEGATIVE beyond the bound: the books carry phantom IOB, so the loop runs CAUTIOUS. Opening
    /// it would make the real failure — under-treatment — worse. Warn, keep looping.
    func testLargeNegativeResidualWarnsButKeepsLooping() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // Books say 2 U bolus, odometer says nothing moved (a bolus keeps it timing-independent).
        MockPumpManager.testOdometer = 10.0
        let bolus = makeEvent(seq: 1, units: 2.0, at: Date())
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date().addingTimeInterval(60),
                                  finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: 10.0),
                                  events: [bolus], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        waitUntil(timeout: 8, "warn verdict") { self.diagMatching("insulin warning: residual") != nil }
        // "Overstated": the pod delivered less than the records. Reported; dosing continues.
        XCTAssertTrue(urgentNotices.contains("Insulin On Board May Be Overstated"))
    }

    /// The ordinary case — a residual inside the bounds — must be silent. If routine loans warn,
    /// the warning stops meaning anything.
    func testResidualWithinBoundsIsSilent() throws {
        let controller = makeController()
        try runLoanToAudit(controller, deliveredDuringLoan: 0.10)

        XCTAssertNil(diagMatching("insulin warning: residual"))
        XCTAssertTrue(notices.isEmpty, "a normal loan must produce no notice at all, got \(notices)")
    }

    /// +0.25 U is over the ±0.20 bound and under the old ±0.5, so a revert fails this.
    func testResidualJustAboveTheTightenedBoundOpensTheLoop() throws {
        let controller = makeController()
        try runLoanToAudit(controller, deliveredDuringLoan: 0.25)

        waitUntil(timeout: 5, "verdict") { self.diagMatching("exceeds +0.20") != nil }
        waitUntil(timeout: 5, "notice") { self.lock.lock(); defer { self.lock.unlock() }; return self.urgentNotices.contains("Unexplained Insulin") }
    }

    /// +0.200 with float dust stays inside the band.
    func testResidualExactlyOnTheBandStaysSilentDespiteFloatDust() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // Books say 2.2 U bolused; the pod metered 2.4 — a raw float residual of 0.2000…018.
        MockPumpManager.testOdometer = 12.4
        let bolus = makeEvent(seq: 1, units: 2.2, at: Date())
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: 12.4),
                                  events: [bolus], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "authoritative audit") { self.diagMatching("hand-back check:") != nil }

        XCTAssertNil(diagMatching("insulin warning: residual"), "exactly +0.200 is ON the band, not beyond it — float dust must not report")
    }

    /// The negative twin: −0.2000000000000007 stays inside the band.
    func testResidualExactlyOnTheNegativeBandStaysSilentDespiteFloatDust() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        MockPumpManager.testOdometer = 12.2
        let bolus = makeEvent(seq: 1, units: 2.4, at: Date())
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: 12.2),
                                  events: [bolus], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "authoritative audit") { self.diagMatching("hand-back check:") != nil }

        XCTAssertNil(diagMatching("insulin warning: residual"), "exactly −0.200 is ON the band — float dust must not warn")
    }

    // MARK: - Mid-loan readings

    /// Sends a batch carrying a mid-loan odometer reading and waits for it on the controller's queue.
    private func sendMidLoanReading(_ controller: PodLoanPhoneController, epoch: Int,
                                    events: [LoanEvent] = [], latest: Double, asOf: Date?) throws {
        let snap = LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: latest, asOf: asOf)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: epoch, events: events, tombstones: [], odometer: snap)).transportDictionary())
        drainMainQueue()
    }

    /// Closes the loan with a final offer whose end odometer the phone then verifies first-hand.
    private func finishLoan(_ controller: PodLoanPhoneController, epoch: Int, finalOdometer: Double,
                            uploadsConfirmed: [String: [String]]? = nil) throws {
        MockPumpManager.testOdometer = finalOdometer
        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: epoch, handedBackAt: Date().addingTimeInterval(5), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10.0, deliveredLatest: finalOdometer),
                                  events: [], tombstones: [], recovered: false, released: true,
                                  uploadsConfirmed: uploadsConfirmed)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "authoritative audit") { self.diagMatching("hand-back check:") != nil }
    }

    /// A mid-loan reading is diagnostic only: drift that each stretch would have absorbed is
    /// still judged over the whole loan.
    func testAMidLoanReadingNeverNarrowsTheVerdict() throws {
        let controller = makeController()
        let grant = establishLoan(controller)   // audit base = 10.0 @ the takeover reading

        try sendMidLoanReading(controller, epoch: grant.epoch, latest: 10.15, asOf: Date().addingTimeInterval(2))
        try finishLoan(controller, epoch: grant.epoch, finalOdometer: 10.30)

        waitUntil(timeout: 5, "verdict") { self.diagMatching("exceeds +0.20") != nil }
    }

    // MARK: - Glucose uploads

    /// After a clean hand-back the phone skips the loan's glucose only for the services the watch
    /// confirmed it uploaded to, once.
    func testACleanHandbackSkipsGlucoseOnlyWhereTheWatchConfirmedIt() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        try finishLoan(controller, epoch: grant.epoch, finalOdometer: 10.0,
                       uploadsConfirmed: ["NightscoutService": ["Glucose", "DosingDecision"], "TidepoolService": ["DosingDecision"]])
        lock.lock(); let skips = glucoseUploadSkips; lock.unlock()
        XCTAssertEqual(skips, [["NightscoutService"]])
    }

    /// The watch uploads glucose for a loan whose Start grant carried the services; the phone then holds
    /// its own uploads. A grant with none leaves the watch unable to upload, and the phone keeps uploading.
    func testThePhoneHoldsGlucoseUploadsWhenTheGrantCarriedTheServices() throws {
        lock.lock()
        serviceConfigs = [SharedPluginConfiguration(managerIdentifier: "NightscoutService", asOf: Date(), state: ["siteURL": "https://fixture-site.example"])]
        lock.unlock()
        let fresh = makeController()
        let grant = establishLoan(fresh)
        XCTAssertTrue(fresh.watchHasTheServices, "the grant carried the services: the watch uploads")

        // Through a relaunch.
        let relaunched = makeController()
        drainMainQueue()
        XCTAssertEqual(relaunched.epoch, grant.epoch)
        XCTAssertTrue(relaunched.watchHasTheServices)
    }

    func testAGrantWithNoServicesLeavesThePhoneUploading() throws {
        let controller = makeController()
        _ = establishLoan(controller)
        XCTAssertFalse(controller.watchHasTheServices, "no services in the grant: the phone keeps uploading")
    }

    /// A loan the watch started alone carries no services (the standing copy never does): once this phone
    /// adopts it, the phone keeps uploading glucose.
    func testAnAdoptedWatchStartedLoanLeavesThePhoneUploading() throws {
        lock.lock()
        serviceConfigs = [SharedPluginConfiguration(managerIdentifier: "NightscoutService", asOf: Date(), state: ["siteURL": "https://fixture-site.example"])]
        lock.unlock()
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let grant = establishLoan(controller)
        XCTAssertTrue(controller.watchHasTheServices)
        lock.lock(); connectionReady = false; lock.unlock()
        MockPumpManager.testOdometer = 12.0

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 11),
                                  events: [], tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        let next = grant.epoch + 1
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: next, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }
        XCTAssertFalse(controller.watchHasTheServices, "standing aside for a loan this phone did not grant")
        let cancel = tempEvent(seq: 1, rate: 0, start: Date().addingTimeInterval(-5), durationMinutes: 0)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(DoseRecordBatch(
            epoch: next, events: [cancel], tombstones: [], sentAt: Date(), seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "the watch's loan is adopted") { controller.state == .loaned && controller.epoch == next }
        XCTAssertFalse(controller.watchHasTheServices, "the adopted loan's watch has no services")
    }

    /// A watch that could not confirm (no network, an older watch): the phone uploads its own copies.
    func testAnUnconfirmedHandbackSkipsNoGlucoseUploads() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        try finishLoan(controller, epoch: grant.epoch, finalOdometer: 10.0)
        lock.lock(); let skips = glucoseUploadSkips; lock.unlock()
        XCTAssertEqual(skips, [])
    }

    /// A watch that went silent may not have uploaded: a force reclaim skips nothing.
    func testAForceReclaimSkipsNoGlucoseUploads() throws {
        let controller = makeController()
        _ = establishLoan(controller)
        MockPumpManager.testOdometer = 10.0
        controller.forceReclaimToOwner(reason: "test: watch silent")
        waitForState(controller, .owner)
        lock.lock(); let skips = glucoseUploadSkips; lock.unlock()
        XCTAssertEqual(skips, [])
    }

    /// A loan that synced then died: the force audit judges the whole loan, not the tail since the sync.
    func testForceReclaimJudgesTheWholeLoan() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // A synced stretch: a 1.0 U bolus streamed, and the reading shows the pod metered it plus 0.15 U.
        let bolus = makeEvent(seq: 1, units: 1.0, at: Date())
        try sendMidLoanReading(controller, epoch: grant.epoch, events: [bolus], latest: 11.15,
                               asOf: Date().addingTimeInterval(2))

        // Then the watch dies. The pod's final odometer adds 0.15 U more: +0.30 over the whole loan.
        MockPumpManager.testOdometer = 11.30
        controller.forceReclaimToOwner(reason: "test: watch dead after a synced stretch")
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "force verdict") { self.diagMatching("after take-back: residual +0.300 U exceeds") != nil }
    }

    /// Row 10: the same offer redelivered (lost ack) re-acks the same cursor and
    /// writes NOTHING new.
    func testOfferRedeliveryIsIdempotent() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let event = makeEvent(seq: 1, units: 1.0, at: Date())
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: nil, events: [event], tombstones: [], recovered: false)

        let firstAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [firstAck], timeout: 5)

        let secondAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [secondAck], timeout: 5)

        guard case .handbackAck(let ack)? = lastSent() else { return XCTFail("expected ack") }
        XCTAssertEqual(ack.committedCursor, 1, "same cursor on redelivery")
        let totalWritten = addedDoses.reduce(0) { $0 + $1.count }
        XCTAssertEqual(totalWritten, 1, "redelivery writes no duplicate doses")
    }

    /// Rows 13/14 + D22: a stale-epoch offer drains its records but cannot speak to
    /// loan state — the active loan is untouched and the ack says stale.
    func testStaleEpochOfferDrainsButCannotTouchState() throws {
        let controller = makeController()
        let grant1 = establishLoan(controller)

        // Close loan 1 normally.
        let ack1 = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant1.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ack1], timeout: 5)
        waitForState(controller, .owner)

        // Open loan 2.
        let grant2 = establishLoan(controller)
        XCTAssertEqual(grant2.epoch, grant1.epoch + 1)

        // A late loan-1 offer arrives (WC redelivery). Its record still drains, the
        // ack is stale, and loan 2 is untouched.
        let staleAck = expectSend()
        let lateEvent = makeEvent(seq: 7, units: 0.5, at: Date())
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant1.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [lateEvent], tombstones: [], recovered: true)).transportDictionary())
        wait(for: [staleAck], timeout: 5)

        guard case .handbackAck(let ack)? = lastSent() else { return XCTFail("expected ack") }
        XCTAssertTrue(ack.stale, "dead loans cannot speak")
        XCTAssertEqual(ack.epoch, grant1.epoch)
        XCTAssertEqual(controller.state, .loaned, "the ACTIVE loan is untouched")
        let lastBatch = addedDoses.last ?? []
        XCTAssertEqual(lastBatch.count, 1, "the stale offer's record still drained")
    }

    // MARK: - The watch's records reach the stores as they arrive

    /// A batch during a loan writes its finished records and acknowledges them, so the phone's
    /// stores follow the watch while it is in reach. The loan carries on.
    func testARecordBatchDuringALoanIsSavedAndAcknowledged() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let bolus = makeEvent(seq: 1, units: 1.5, at: Date().addingTimeInterval(-.minutes(3)))

        let ack = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [bolus], tombstones: [], sentAt: Date())).transportDictionary())
        wait(for: [ack], timeout: 5)

        guard case .handbackAck(let saved)? = lastSent() else { return XCTFail("expected an acknowledgement") }
        XCTAssertEqual(saved.committedCursor, bolus.seq)
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.count, 1, "the bolus is in the dose store")
        XCTAssertEqual(controller.state, .loaned, "storing records does not end the loan")
    }

    /// A temp basal still running is acknowledged but kept back, as on an interim hand-back; it is
    /// written once a later batch shows it finished.
    func testARunningTempInABatchWaitsUntilItHasFinished() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let now = Date()
        let running = tempEvent(seq: 1, rate: 1.5, start: now.addingTimeInterval(-60), durationMinutes: 30)

        let firstAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [running], tombstones: [], sentAt: now)).transportDictionary())
        wait(for: [firstAck], timeout: 5)
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .tempBasal }.count, 0, "the running temp waits")

        // Its cancel, minted when the watch ended it: the temp is finished now.
        let cancelAt = now.addingTimeInterval(.minutes(5))
        let cancel = LoanEvent(id: UUID(), seq: 2, provenance: .confirmed,
                               record: LoanDoseRecord(kind: .tempBasal, startDate: cancelAt, endDate: cancelAt, unitsPerHour: 0),
                               loggedAt: cancelAt)
        let secondAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [cancel], tombstones: [], sentAt: cancelAt)).transportDictionary())
        wait(for: [secondAck], timeout: 5)
        XCTAssertGreaterThan(addedDoses.flatMap { $0 }.filter { $0.type == .tempBasal }.count, 0, "written once finished")
    }

    /// A bolus still being given is not stored: the phone is not dosing, and only a finished record is
    /// one the phone's dose history can keep. The watch's next check-in after it has finished stores it,
    /// though the check-in carries no new records.
    func testABolusBeingGivenIsHeldBackThenStoredFinishedAtTheNextCheckIn() throws {
        let controller = makeController(now: { self.clock })
        let grant = establishLoan(controller)
        let start = clock
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: start, endDate: start.addingTimeInterval(.minutes(2)),
                                                     amount: 2.8),
                              loggedAt: start)
        let firstAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [bolus], tombstones: [], sentAt: start)).transportDictionary())
        wait(for: [firstAck], timeout: 5)
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.count, 0, "not stored while it is being given")

        clock = start.addingTimeInterval(.minutes(4))
        let secondAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [], sentAt: clock)).transportDictionary())
        wait(for: [secondAck], timeout: 5)
        let stored = addedDoses.flatMap { $0 }.filter { $0.type == .bolus }
        XCTAssertEqual(stored.map(\.isMutable), [false], "stored once, finished, at the check-in after it finished")
        XCTAssertEqual(stored.first?.endDate.timeIntervalSince(start) ?? 0, .minutes(2), accuracy: 1)
        XCTAssertEqual(stored.first?.programmedUnits, 2.8)
    }

    /// A batch with no records is the watch checking in: nothing is written or acknowledged.
    func testABatchWithNoRecordsWritesNothing() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let acksBefore = sentCount { if case .handbackAck = $0 { return true }; return false }

        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [], sentAt: Date())).transportDictionary())
        settle()

        XCTAssertEqual(sentCount { if case .handbackAck = $0 { return true }; return false }, acksBefore, "no acknowledgement for a check-in")
        XCTAssertTrue(addedDoses.isEmpty)
    }

    /// The banner's freshness line: the phone holds every record the watch made by then, during a loan only.
    func testTheBannerSaysWhenTheWatchsRecordsLastCame() throws {
        let controller = makeController(now: { self.clock })
        XCTAssertNil(controller.lastRecordsAtForUI, "no loan, no line")
        let grant = establishLoan(controller)
        clock = clock.addingTimeInterval(.minutes(1))
        let sentAt = clock
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [], sentAt: sentAt)).transportDictionary())
        settle()
        let shown = try XCTUnwrap(controller.lastRecordsAtForUI)
        XCTAssertEqual(shown.timeIntervalSince(sentAt), 0, accuracy: 1, "the batch's send time, as the message carries it")
    }

    /// The watch answering a status question is not a records refresh: the banner keeps its time.
    func testAStatusAnswerLeavesTheBannerTime() throws {
        let controller = makeController(now: { self.clock })
        let grant = establishLoan(controller)
        clock = clock.addingTimeInterval(.minutes(1))
        let recordsAt = clock
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [], sentAt: recordsAt)).transportDictionary())
        settle()

        clock = clock.addingTimeInterval(.minutes(4))
        let report = StatusReport(epoch: grant.epoch, lastDirectGlucoseAge: nil,
                                  lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: true)
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(report).transportDictionary())
        settle()

        XCTAssertEqual(try XCTUnwrap(controller.holdRenewedAt).timeIntervalSince(clock), 0, accuracy: 1, "the watch is alive")
        XCTAssertEqual(try XCTUnwrap(controller.lastRecordsAtForUI).timeIntervalSince(recordsAt), 0, accuracy: 1,
                       "but no records came, so the banner keeps the last records time")
    }

    /// Standing aside for a loan the watch started alone, the phone's records end at its own last pod
    /// reading. The watch's records, with this phone's credential, adopt the loan and come in at once.
    func testAWatchStartedLoanIsAdoptedFromItsRecords() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController(now: { self.clock })
        let lastPodReading = clock.addingTimeInterval(-.minutes(20))
        pump.lastSync = lastPodReading

        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: 5, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }
        XCTAssertEqual(try XCTUnwrap(controller.lastRecordsAtForUI).timeIntervalSince(lastPodReading), 0, accuracy: 1,
                       "nothing from the watch yet: the phone's own last pod reading")

        clock = clock.addingTimeInterval(.minutes(1))
        let sentAt = clock
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: sentAt.addingTimeInterval(-.minutes(10)), amount: 0.5),
                              loggedAt: sentAt.addingTimeInterval(-.minutes(10)))
        let ack = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(DoseRecordBatch(
            epoch: 5, events: [bolus], tombstones: [], sentAt: sentAt, seizeToken: token)).transportDictionary())
        wait(for: [ack], timeout: 5)

        XCTAssertEqual(controller.state, .loaned, "the watch's loan is now this phone's to follow")
        XCTAssertFalse(controller.yieldingToInferredLoan)
        XCTAssertEqual(controller.epoch, 5)
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.count, 1, "the bolus is in the phone's stores")
        XCTAssertEqual(try XCTUnwrap(controller.lastRecordsAtForUI).timeIntervalSince(sentAt), 0, accuracy: 1)
    }

    /// The watch numbers each loan's records from 1, and reads an acknowledgement as covering every record
    /// at or below its number. A phone adopting a loan the watch started alone must therefore acknowledge by
    /// that loan's own numbers. Answering with the last loan's number tells the watch that records it has
    /// yet to make are saved, and it never sends them.
    func testAnAdoptedLoanIsAcknowledgedByItsOwnRecordNumbers() throws {
        let token = seizeCredentialOutstanding()
        // The last loan, started the normal way, ended with nine records saved.
        saveState {
            $0.epoch = 4
            $0.committedCursor = 9
            $0.committedIDs = Set((0..<9).map { _ in UUID() })
        }
        let controller = makeController(now: { self.clock })
        pump.lastSync = clock.addingTimeInterval(-.minutes(5))

        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: 5, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }

        // The new loan's first two records: the phone's own temp basal as the watch found it, ended at the
        // takeover, and the takeover's cancel.
        clock = clock.addingTimeInterval(.minutes(1))
        let takeover = clock.addingTimeInterval(-10)
        let phonesTemp = tempEvent(seq: 1, rate: 0, start: takeover.addingTimeInterval(-.minutes(15)), durationMinutes: 15)
        let cancel = tempEvent(seq: 2, rate: 0, start: takeover, durationMinutes: 0)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(DoseRecordBatch(
            epoch: 5, events: [phonesTemp, cancel], tombstones: [], sentAt: clock, seizeToken: token)).transportDictionary())

        func acks() -> [HandbackAck] {
            lock.lock(); defer { lock.unlock() }
            return sent.compactMap { if case .handbackAck(let ack) = $0 { return ack }; return nil }
        }
        waitUntil(timeout: 5, "the records are saved and acknowledged") { !acks().isEmpty }
        let ack = try XCTUnwrap(acks().last)

        XCTAssertEqual(controller.state, .loaned, "precondition: the watch's loan is adopted")
        XCTAssertEqual(ack.epoch, 5)
        XCTAssertEqual(ack.committedCursor, 2, "two records of this loan are saved: the acknowledgement says 2, not the last loan's 9")
        XCTAssertEqual(controller.committedCursor, 2, "and the phone's own count is this loan's")
    }

    /// A new loan's books open empty, so the last loan's records are saved first. A phone still holding a
    /// record of the loan before does not adopt the watch's loan over it: it saves the record under its own
    /// loan, and adopts when the watch sends again.
    func testALoanTheWatchStartedIsAdoptedOnlyOnceTheLastLoansRecordsAreSaved() throws {
        let token = seizeCredentialOutstanding()
        saveState {
            $0.epoch = 4
            $0.committedCursor = 3
        }
        let controller = makeController(now: { self.clock })
        pump.lastSync = clock.addingTimeInterval(-.minutes(5))
        // A record of loan 4 whose save has not landed.
        let leftover = tempEvent(seq: 4, rate: 0.3, start: clock.addingTimeInterval(-.minutes(40)), durationMinutes: 30)
        controller.stage(events: [leftover], tombstones: [])
        XCTAssertTrue(controller.holdsUnsavedWatchRecords, "precondition: a record of the last loan is unsaved")

        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: 5, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }

        clock = clock.addingTimeInterval(.minutes(1))
        let cancel = tempEvent(seq: 1, rate: 0, start: clock.addingTimeInterval(-10), durationMinutes: 0)
        let batch = try LoanMessage.doseRecordBatch(DoseRecordBatch(
            epoch: 5, events: [cancel], tombstones: [], sentAt: clock, seizeToken: token)).transportDictionary()
        func acks() -> [HandbackAck] {
            lock.lock(); defer { lock.unlock() }
            return sent.compactMap { if case .handbackAck(let ack) = $0 { return ack }; return nil }
        }

        lock.lock(); holdPumpEventWrites = true; lock.unlock()
        controller.handleIncoming(userInfo: batch)
        waitUntil(timeout: 5, "the last loan's record is being saved") { self.lock.lock(); defer { self.lock.unlock() }; return self.heldPumpEventWrite != nil }
        XCTAssertEqual(controller.epoch, 4, "not adopted while the last loan's record is unsaved")
        XCTAssertEqual(controller.state, .owner)
        XCTAssertTrue(controller.yieldingToInferredLoan, "still standing aside for the watch's loan")

        lock.lock(); holdPumpEventWrites = false; lock.unlock()
        releaseHeldPumpEventWrite()
        waitUntil(timeout: 5, "the last loan's record is saved") { !controller.holdsUnsavedWatchRecords && !acks().isEmpty }
        XCTAssertEqual(acks().last?.epoch, 4, "saved and acknowledged under its own loan")
        XCTAssertEqual(acks().last?.committedCursor, 4)

        // The watch sends again what is not acknowledged.
        controller.handleIncoming(userInfo: batch)
        waitUntil(timeout: 5, "the watch's loan is adopted and its record acknowledged") { acks().last?.epoch == 5 }

        XCTAssertEqual(controller.state, .loaned)
        XCTAssertEqual(controller.epoch, 5)
        XCTAssertEqual(acks().last?.committedCursor, 1, "by the new loan's own numbers")
        lock.lock(); let saved = addedDoses.flatMap { $0 }; lock.unlock()
        XCTAssertTrue(saved.contains { $0.type == .tempBasal && abs($0.unitsPerHour - 0.3) < 0.001 },
                      "the last loan's record is in the phone's stores")
    }

    /// Without this phone's credential the records adopt nothing: the phone stands aside and takes none in.
    func testRecordsWithoutThisPhonesCredentialAreNotAdopted() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()

        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "standing aside") { controller.yieldingToInferredLoan }
        settle()

        XCTAssertEqual(controller.state, .owner)
        XCTAssertEqual(sentCount { if case .handbackAck = $0 { return true }; return false }, 0, "nothing acknowledged")
        XCTAssertTrue(addedDoses.isEmpty, "nothing written")
    }

    /// An interim offer acks the open temp's cursor but defers its write to the final offer.
    func testInterimDrainAcksOpenTempButDefersWriteToFinal() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let now = Date()
        // A temp still running: its 30-min window extends well past handedBackAt (now).
        let openTemp = tempEvent(seq: 1, rate: 1.5, start: now.addingTimeInterval(-60), durationMinutes: 30)

        // Phase 1 — INTERIM offer (released:false): watch still dosing.
        let interimAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now, finalStatus: nil, odometer: nil,
            events: [openTemp], tombstones: [], recovered: false, released: false)).transportDictionary())
        wait(for: [interimAck], timeout: 5)

        guard case .handbackAck(let ack1)? = lastSent() else { return XCTFail("expected interim ack") }
        XCTAssertEqual(ack1.committedCursor, openTemp.seq, "open temp's seq IS acked so the watch can finalize (deadlock fix)")
        XCTAssertEqual(addedDoses.flatMap { $0 }.count, 0, "but the open temp is withheld from the store write")
        XCTAssertEqual(controller.state, .loaned, "an interim drain does not reclaim")
        XCTAssertFalse(ack1.released, "an interim answer never lets the watch close the loan")

        // Phase 2 — FINAL offer (released:true): the watch acked everything, so it carries
        // no events; the phone re-drains the still-staged open temp and writes it.
        let finalAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now.addingTimeInterval(5), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: true)).transportDictionary())
        wait(for: [finalAck], timeout: 5)
        guard case .handbackAck(let ack2)? = lastSent() else { return XCTFail("expected final ack") }
        XCTAssertTrue(ack2.released, "the answer to the released offer is what closes the loan")

        XCTAssertEqual(addedDoses.flatMap { $0 }.count, 1, "the withheld open temp is written on the final drain")
        waitForState(controller, .owner)
    }

    /// While an End waits, an interim offer can carry a watch bolus still being given. It is acked, so the
    /// End can go on, and not written. The next offer after it has finished writes it.
    func testInterimDrainAcksABolusStillBeingGivenAndWritesItOnceFinished() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let now = Date()
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: now.addingTimeInterval(-20),
                                                     endDate: now.addingTimeInterval(60), amount: 2),
                              loggedAt: now.addingTimeInterval(-20))

        let duringAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now, finalStatus: nil, odometer: nil,
            events: [bolus], tombstones: [], recovered: false, released: false)).transportDictionary())
        wait(for: [duringAck], timeout: 5)
        guard case .handbackAck(let ack)? = lastSent() else { return XCTFail("expected an ack") }
        XCTAssertEqual(ack.committedCursor, bolus.seq, "acked, so the End can reach its release check")
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.count, 0, "not written while it is being given")

        let afterAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: now.addingTimeInterval(90), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: false)).transportDictionary())
        wait(for: [afterAck], timeout: 5)
        drainMainQueue()
        XCTAssertEqual(addedDoses.flatMap { $0 }.filter { $0.type == .bolus }.map(\.isMutable), [false], "written once, finished")
        XCTAssertEqual(controller.state, .loaned)
    }

    // MARK: - KNOWN_RESIDUALS §16 (two-phase hand-back test debt)

    /// An offer without the `released` key (older watch) finalizes the loan.
    func testLegacyOfferWithoutReleasedKeyFinalizesTheLoan() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let event = makeEvent(seq: 1, units: 1.0, at: Date())

        var dict = try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [event], tombstones: [], recovered: false, released: true)).transportDictionary()
        var json = try JSONSerialization.jsonObject(with: dict[LoanProtocol.userInfoKey] as! Data) as! [String: Any]
        XCTAssertTrue(Self.stripKey("released", from: &json), "fixture must contain a released key to strip")
        dict[LoanProtocol.userInfoKey] = try JSONSerialization.data(withJSONObject: json)

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: dict)
        wait(for: [ackSent], timeout: 5)

        XCTAssertEqual(addedDoses.flatMap { $0 }.count, 1, "the legacy offer's records are committed")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "dosing is restored — the loan is not left open") { !controller.holdsAutomaticDosing }
    }

    /// A final offer with no events still acks and closes the loan.
    func testFinalOfferWithNoEventsStillAcksAndReturnsToOwner() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: true)).transportDictionary())
        wait(for: [ackSent], timeout: 5)

        guard case .handbackAck(let ack)? = lastSent() else { return XCTFail("expected ack") }
        XCTAssertEqual(ack.committedCursor, 0, "an empty drain acks cursor 0 (finding :948)")
        XCTAssertFalse(ack.stale)
        XCTAssertEqual(addedDoses.flatMap { $0 }.count, 0, "nothing to write")
        waitForState(controller, .owner)
        // The unpause lands a few ms AFTER the state flip (notification-center XPC sits between
        // them), so an instant read here races it — wait for the value, then assert the shape.
        waitUntil(timeout: 5, "the loan still closes and dosing resumes") { !controller.holdsAutomaticDosing }
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "pod reclaimed on the empty close")
    }

    /// Sport Mode doses from the watch's own CGM reading: with Read on Apple Watch off, Start is refused
    /// with the setting named, and the pod stays.
    /// No pod (deactivated on the watch, or none paired): nothing to lend, so the Start is refused with a
    /// reason the watch shows, and the pod driver is not let go.
    func testStartIsRefusedWithNoPod() throws {
        MockPumpManager.testHasDevice = false
        let controller = makeController()
        let sent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [sent], timeout: 5)
        guard case .denied(let refusal)? = lastSent() else { return XCTFail("expected a refusal") }
        XCTAssertEqual(refusal.reason, "No MockPumpManager on the iPhone. Pair a new one there first.",
                       "the watch shows this reason as-is: it says what to do, and names the device by its pump manager")
        XCTAssertEqual(controller.state, .owner)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "nothing was lent, so nothing was let go")
    }

    /// A phone that holds the pod but finds its driver let go at launch (a loan that ended without taking
    /// control back) takes control: a driver left let go refuses every command, pairing included.
    func testAPhoneHoldingThePodTakesControlBackAtLaunch() throws {
        MockPumpManager.testConnectionReleased = true
        let controller = makeController()
        waitUntil(timeout: 5, "control taken back") { !MockPumpManager.testConnectionReleased }
        XCTAssertEqual(controller.state, .owner)
    }

    func testStartIsRefusedWhileTheWatchDoesNotReadTheCGM() throws {
        let controller = makeController(watchReadsCGM: { false })
        let sent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [sent], timeout: 5)
        guard case .denied(let refusal)? = lastSent() else { return XCTFail("expected a refusal") }
        XCTAssertTrue(refusal.reason.contains("Read on Apple Watch"), "the watch shows this reason as-is, so it must name the setting")
        XCTAssertEqual(controller.state, .owner, "the phone keeps the pod")
    }

    /// With this phone's Bluetooth off, the final offer is not acked.
    func testFinalOfferIsNotAcceptedWhileThisPhonesBluetoothIsOff() throws {
        var off = true
        let controller = makeController(bluetoothPoweredOff: { [unowned self] in
            self.lock.lock(); defer { self.lock.unlock() }; return off
        })
        let grant = establishLoan(controller)
        let offer = try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: true)).transportDictionary()

        controller.handleIncoming(userInfo: offer)
        waitUntil(timeout: 5, "refusal sent") { if case .denied? = self.lastSent() { return true }; return false }
        guard case .denied(let refusal)? = lastSent() else { return XCTFail("expected a refusal") }
        XCTAssertTrue(refusal.reason.contains("Bluetooth"), "the watch shows this reason as-is, so it must say why")
        XCTAssertEqual(controller.state, .loaned, "the phone does not take a pod it cannot reach")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the pod stays lent; the watch keeps the loan")

        // The INTERIM offer that opens End is refused too — that is what makes it quick.
        let interim = try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: false)).transportDictionary()
        controller.handleIncoming(userInfo: interim)
        drainMainQueue()
        if case .handbackAck? = lastSent() { XCTFail("an interim offer is not acked either while Bluetooth is off") }
        XCTAssertEqual(controller.state, .loaned)

        // Bluetooth back on: the very same offer is accepted.
        lock.lock(); off = false; lock.unlock()
        controller.handleIncoming(userInfo: offer)
        // Among the messages, not the last one: the watch's fresh standing copy follows the ack at once.
        waitUntil(timeout: 5, "ack once Bluetooth is on") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.sent.contains { if case .handbackAck = $0 { return true }; return false }
        }
        waitForState(controller, .owner)
    }

    // MARK: - Stale offer clamps a LATER epoch's doses

    /// A stale offer's drain must not clamp a later epoch's temps to its own hand-back time
    /// (Core Data rejected the negative durations).
    func testStaleOfferMustNotClampALaterEpochsDosesToItsOwnHandbackTime() throws {
        let controller = makeController()
        let grant1 = establishLoan(controller)
        let epoch1HandedBackAt = Date().addingTimeInterval(-.minutes(30))

        // Close loan 1 cleanly (this is the offer that gets redelivered later).
        let closeAck = expectSend()
        let epoch1Offer = HandbackOffer(epoch: grant1.epoch, handedBackAt: epoch1HandedBackAt,
                                        finalStatus: nil, odometer: nil, events: [],
                                        tombstones: [], recovered: false, released: true)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(epoch1Offer).transportDictionary())
        wait(for: [closeAck], timeout: 5)
        waitForState(controller, .owner)

        // Loan 2 starts and streams a temp that is still running NOW — i.e. it both starts
        // and ends well AFTER epoch 1's hand-back instant.
        let grant2 = establishLoan(controller)
        let liveTempStart = Date().addingTimeInterval(-.minutes(2))
        let liveTemp = tempEvent(seq: 1, rate: 1.3, start: liveTempStart, durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant2.epoch, events: [liveTemp], tombstones: [])).transportDictionary())

        // The stale epoch-1 offer is redelivered by the transport.
        let staleAck = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(epoch1Offer).transportDictionary())
        wait(for: [staleAck], timeout: 5)

        // A stale offer drains only the events it actually carried,
        // so epoch 2's live temp is never in scope to be clamped to epoch 1's handedBackAt.
        let written = addedDoses.flatMap { $0 }
        let inverted = written.filter { $0.endDate < $0.startDate }
        XCTAssertTrue(inverted.isEmpty,
                      "a stale offer must never write a dose that ends before it starts — got \(inverted.count) inverted of \(written.count)")

        // The live temp is not written by the stale drain at all; it waits for its own epoch.
        XCTAssertFalse(written.contains { $0.startDate >= liveTempStart.addingTimeInterval(-1) },
                       "the stale drain must not write epoch 2's live temp at all")
    }

    /// Recursively remove `key`; returns whether anything was removed. Mirrors the helper in
    /// LoanProtocolTests so neither test pins the envelope's nesting.
    private static func stripKey(_ key: String, from json: inout [String: Any]) -> Bool {
        var removed = false
        if json.removeValue(forKey: key) != nil { removed = true }
        for (k, v) in json {
            if var child = v as? [String: Any] {
                if stripKey(key, from: &child) { json[k] = child; removed = true }
            }
        }
        return removed
    }

    // MARK: - A pod fault during a loan

    /// The watch reports a fault: the phone posts one urgent notice, however often it hears it.
    /// It reads as the driver's own alert does outside Sport Mode.
    func testAPodFaultReportedByTheWatchIsAnnouncedOnceOnThePhone() throws {
        let controller = makeController()
        let grant = offerGrant(controller)
        let status = LoanPodStatus(timestamp: Date(), deliveredUnits: 10, reservoirLevel: nil, isSuspended: false, faultCode: nil)
        controller.handleIncoming(userInfo: try LoanMessage.takeoverComplete(TakeoverComplete(epoch: grant.epoch, firstPodStatus: status)).transportDictionary())
        waitForState(controller, .loaned)

        func report(fault: String?, body: String? = nil) throws {
            controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
                epoch: grant.epoch, lastDirectGlucoseAge: 60, lastEventSeq: 0,
                podFault: fault, holdsPod: true, knowsGrant: true, podFaultBody: body)).transportDictionary())
            drainMainQueue()
        }
        try report(fault: nil)
        XCTAssertTrue(urgentNotices.isEmpty, "no fault, no notice")

        try report(fault: "Replace your patch now!", body: "Your patch is in Fault state!")
        try report(fault: "Replace your patch now!", body: "Your patch is in Fault state!")
        XCTAssertEqual(urgentNotices.filter { $0 == "Replace your patch now!" }.count, 1, "one notice per fault, not one per report")
        XCTAssertEqual(urgentNoticeBodies.last, "Your patch is in Fault state!", "the driver's words, not Sport Mode's")

        try report(fault: "Pump Inoperable")
        XCTAssertEqual(urgentNoticeBodies.last, "Insulin delivery stopped.", "no alert from the driver: nothing it does not know")
        XCTAssertEqual(controller.state, .loaned, "the loan itself is the watch's to end")
    }

    // MARK: - Interruption levels of loan notices

    /// Version skew can strand a loan with nobody dosing, so the warning is time-sensitive.
    func testAnUnreadableWatchMessageWarnsTimeSensitively() {
        let controller = makeController()
        controller.handleIncoming(userInfo: [LoanProtocol.userInfoKey: Data("not a loan message".utf8)])
        drainMainQueue()
        XCTAssertEqual(urgentNotices, ["Watch Message Unreadable"])
        XCTAssertFalse(notices.contains("Watch Message Unreadable"))
    }

    /// Dosing is running on an estimate, so the reminders that it still stands are time-sensitive.
    func testTheEstimateStillBookedRemindersAreTimeSensitive() throws {
        let controller = makeController()
        controller.armPlaceholderReminders(units: 1.5, bookedAt: Date())
        lock.lock(); let added = addedNotifications; lock.unlock()
        let reminders = added.filter { $0.content.title == "Estimated Insulin Still Booked" }
        XCTAssertEqual(reminders.count, 2, "at 2 h and 4 h")
        XCTAssertTrue(reminders.allSatisfy { $0.content.interruptionLevel == .timeSensitive })
    }

    // MARK: - Glucose alarms on the wrist

    /// The grant carries the phone's glucose alert settings, so the wrist sounds the same lows.
    func testTheGrantCarriesTheGlucoseAlertSettings() throws {
        let profile = GlucoseAlertProfile.makePrimary()
        glucoseAlertSettings = GlucoseAlertSettings(profiles: [profile], activeProfileID: profile.id,
                                                    cgmProvidesOwnAlerts: false,
                                                    loopAlertsOverrideForOwnAlertingCGM: false).encoded
        let grant = offerGrant(makeController())
        XCTAssertEqual(GlucoseAlertSettings(encoded: grant.glucoseAlertSettings)?.profiles, [profile])
    }

    /// The grant carries the phone's last 24 h of overrides; an early end rides in the duration.
    func testTheGrantCarriesTheLastDaysOverrides() throws {
        let now = Date()
        func override(start: Date, duration: TemporaryScheduleOverride.Duration, end: End = .natural) -> TemporaryScheduleOverride {
            TemporaryScheduleOverride(context: .custom,
                                      settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil,
                                                                        insulinNeedsScaleFactor: 0.5),
                                      startDate: start, duration: duration, enactTrigger: .local, syncIdentifier: UUID(),
                                      actualEnd: end)
        }
        let ended = override(start: now.addingTimeInterval(-.hours(5)), duration: .finite(.hours(3)),
                             end: .early(now.addingTimeInterval(-.hours(3))))
        let deleted = override(start: now.addingTimeInterval(-.hours(2)), duration: .finite(.hours(1)), end: .deleted)
        let active = override(start: now.addingTimeInterval(-.hours(1)), duration: .indefinite)
        phoneOverrideHistory = [ended, deleted, active]

        let grant = offerGrant(makeController())

        let carried = try XCTUnwrap(grant.overrideHistory, "a current phone always sends the field")
        XCTAssertEqual(carried.map(\.syncIdentifier), [ended.syncIdentifier, active.syncIdentifier], "a deleted one is left out")
        XCTAssertEqual(carried[0].scheduledEndDate.timeIntervalSince(ended.actualEndDate), 0, accuracy: 0.001,
                       "the early end, folded in because the raw form drops it")
        XCTAssertEqual(carried[1].duration, .indefinite)
        XCTAssertEqual(try XCTUnwrap(overrideHistoryAskedFrom).timeIntervalSince(now), -.hours(24), accuracy: 60)
    }

    /// The grant carries the phone's settings history for the last 24 h, up to the grant.
    func testTheGrantCarriesTheLastDaysSettingsHistory() throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())
        let mgdl = LoopUnit.milligramsPerDeciliter
        let history = LoanSettingsHistory(
            basal: [AbsoluteScheduleValue(startDate: now.addingTimeInterval(-.hours(24)), endDate: now, value: 0.8)],
            sensitivity: [AbsoluteScheduleValue(startDate: now.addingTimeInterval(-.hours(24)), endDate: now, value: LoopQuantity(unit: mgdl, doubleValue: 40))],
            carbRatio: [AbsoluteScheduleValue(startDate: now.addingTimeInterval(-.hours(24)), endDate: now, value: 8)],
            targetRange: [])
        phoneSettingsHistory = history

        let grant = offerGrant(makeController())

        XCTAssertEqual(grant.settingsHistory, history)
        let window = try XCTUnwrap(settingsHistoryAskedFor)
        XCTAssertEqual(window.duration, .hours(24), accuracy: 1)
        XCTAssertEqual(window.end.timeIntervalSinceNow, 0, accuracy: 60, "up to the grant")
    }

    /// The active override and the schedules ride in the grant's own fields; the settings blob
    /// (`LoopSettings.rawValue`) carries neither.
    func testTheGrantCarriesTheActiveOverrideInItsOwnField() throws {
        let exercise = TemporaryScheduleOverride(context: .custom,
                                                 settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter,
                                                                                   targetRange: DoubleRange(minValue: 140, maxValue: 160),
                                                                                   insulinNeedsScaleFactor: 0.6),
                                                 startDate: Date().addingTimeInterval(-.minutes(5)), duration: .finite(.hours(1)),
                                                 enactTrigger: .local, syncIdentifier: UUID())
        phoneScheduleOverride = exercise

        let grant = offerGrant(makeController())

        let raw = try XCTUnwrap(grant.activeOverrideRaw, "the active override rides in its own field")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: raw, options: [], format: nil) as? TemporaryScheduleOverride.RawValue)
        let carried = try XCTUnwrap(TemporaryScheduleOverride(rawValue: plist))
        XCTAssertEqual(carried.syncIdentifier, exercise.syncIdentifier, "identity, so both devices agree on which override")
        XCTAssertEqual(carried.settings.effectiveInsulinNeedsScaleFactor, 0.6, accuracy: 0.001)
        XCTAssertEqual(carried.settings.targetRange?.lowerBound.doubleValue(for: .milligramsPerDeciliter) ?? 0, 140, accuracy: 0.1)

        let settingsPlist = try XCTUnwrap(PropertyListSerialization.propertyList(from: grant.therapySettingsRaw, options: [], format: nil) as? LoopSettings.RawValue)
        XCTAssertNil(LoopSettings(rawValue: settingsPlist)?.basalRateSchedule, "the settings blob drops the schedules")
        let supplementData = try XCTUnwrap(grant.therapySettingsSupplementRaw)
        let supplement = try XCTUnwrap(PropertyListSerialization.propertyList(from: supplementData, options: [], format: nil) as? [String: Any])
        XCTAssertNotNil(supplement["basalRateSchedule"], "the supplement carries them")
    }

    /// End to end: an override set on the phone, a loan, a wrist clear at a known time, the
    /// hand-back an hour later. The phone's history ends the override at the clear.
    @MainActor
    func testAWristClearEndsThePhonesOverrideAtTheClearNotAtTheHandback() throws {
        let presets = TemporaryPresetsManager(settingsProvider: MockSettingsProvider(settings: StoredSettings()),
                                              presetHistory: TemporaryScheduleOverrideHistory())
        let start = Date().addingTimeInterval(-.hours(2))
        let exercise = TemporaryScheduleOverride(context: .custom,
                                                 settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil,
                                                                                   insulinNeedsScaleFactor: 0.5),
                                                 startDate: start, duration: .indefinite, enactTrigger: .local, syncIdentifier: UUID())
        presets.scheduleOverride = exercise
        phoneScheduleOverride = exercise

        let controller = makeController()
        let grant = establishLoan(controller)

        let clearedAt = Date().addingTimeInterval(-.hours(1))
        let clear = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: .overrideChange(nil, at: clearedAt), loggedAt: clearedAt)
        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [clear], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)

        // The production setter, applied on main as the wiring's closure applies it.
        lock.lock(); let changes = appliedOverrideChanges; lock.unlock()
        XCTAssertEqual(changes.count, 1, "the clear is applied once")
        for change in changes { presets.setScheduleOverride(change.override, changedAt: change.changedAt) }

        XCTAssertNil(presets.scheduleOverride, "the phone no longer runs the override")
        let recorded = try XCTUnwrap(presets.presetHistory.getOverrideHistory(startDate: start.addingTimeInterval(-60), endDate: Date()).first)
        XCTAssertEqual(recorded.syncIdentifier, exercise.syncIdentifier)
        XCTAssertEqual(recorded.actualEndDate.timeIntervalSince(clearedAt), 0, accuracy: 0.01,
                       "ended when the wrist cleared it, not an hour later at the hand-back")
    }

    // MARK: - The outbound handover is two states, not one

    /// "Taking over…" from grant until the watch confirms, then "On Watch".
    func testTakeoverInProgressIsTrueOnlyBetweenGrantAndConfirmation() throws {
        let controller = makeController()
        XCTAssertFalse(controller.isPodTakeoverInProgress, "no loan, no handover")

        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        guard case .grant(let grant)? = lastSent() else { return XCTFail("expected a grant") }

        XCTAssertTrue(controller.isPodTakeoverInProgress, "grant is out, watch has not confirmed — 'Taking over…'")
        XCTAssertTrue(controller.podIsOnLoan, "still true here, which is exactly why the tile needed a second predicate")

        let status = LoanPodStatus(timestamp: Date(), deliveredUnits: 10, reservoirLevel: nil, isSuspended: false, faultCode: nil)
        controller.handleIncoming(userInfo: try LoanMessage.takeoverComplete(TakeoverComplete(epoch: grant.epoch, firstPodStatus: status)).transportDictionary())
        waitForState(controller, .loaned)

        XCTAssertFalse(controller.isPodTakeoverInProgress, "confirmed — the tile may now say 'On Watch'")
        XCTAssertTrue(controller.podIsOnLoan)
    }
}

// MARK: - The dead-watch reclaim audit
// The hand-back audit applied to a force reclaim: dosing held until the pod is read, then insulin
// the missing records would have explained is booked as a placeholder the watch's return retires.
extension PodLoanPhoneControllerTests {

    /// The watch delivered 2.5 U it never streamed, then died. The odometer knows. The phone books
    /// the gap under a deterministic identity, tells the user, and keeps looping on the estimate.
    func testForceReclaimWithUnstreamedInsulinBooksTheGapAndKeepsLooping() throws {
        let controller = makeController()
        let grant = establishLoan(controller)   // takeoverComplete banks deliveredAtStart = 10

        MockPumpManager.testOdometer = 12.5     // 2.5 U the phone has no records for

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "force verdict") { self.diagMatching("take-back check:") != nil }
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        lock.lock()
        let urgent = urgentNotices
        let booked = bookedGapDoses
        lock.unlock()

        XCTAssertTrue(urgent.contains("Insulin Estimated After Sport Mode"),
                      "the alert rides the URGENT channel — the watch is dead, the phone must get attention")
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
        XCTAssertEqual(booked.count, 1, "the gap books as a placeholder bolus")
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 2.5, accuracy: 0.1, "booked amount = the odometer gap")
        XCTAssertTrue(booked.first?.syncIdentifier?.hasPrefix("LOAN-AUDIT-GAP-e\(grant.epoch)-") ?? false,
                      "named by its window, so the watch's return can retire it")
        XCTAssertEqual(booked.first?.manuallyEntered, true,
                       "manual-entry namespace — pump events overwrite syncIdentifier with hex(raw); manual doses keep it")
    }

    /// The pod stays out of reach past the settle window: the check stays owed and dosing stays held
    /// (a phone that cannot reach the pod cannot dose it). It runs when the pod next answers.
    func testAnOwedCheckWaitsForThePodInsteadOfGivingUp() throws {
        let controller = makeController()
        establishLoan(controller)
        MockPumpManager.testOdometer = 12.5
        lock.lock(); connectionReady = false; lock.unlock()

        controller.forceReclaimToOwner(reason: "test: watch dead, pod out of reach")
        waitForState(controller, .owner)
        controller.closeReclaimSettleWindow(reason: "test: the window closed")

        XCTAssertTrue(controller.holdsAutomaticDosing, "still owed, still held")
        XCTAssertNotNil(diagMatching("take-back check still owed"))
        lock.lock(); let noticesSoFar = urgentNotices; lock.unlock()
        XCTAssertFalse(noticesSoFar.contains { $0 == "Insulin Not Checked After Sport Mode" }, "nothing is declared unverified")

        lock.lock(); connectionReady = true; lock.unlock()   // the pod comes back, later
        controller.considerOwedAudit()
        waitUntil(timeout: 8, "verdict after the pod returns") { !controller.holdsAutomaticDosing }
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
    }

    /// The clean case: the odometer matches the books. Dosing resumes, nothing books, no alarm.
    func testForceReclaimWithMatchingOdometerResumesQuietly() throws {
        let controller = makeController()
        establishLoan(controller)

        MockPumpManager.testOdometer = 10.05    // within the 0.20 bound of expected ≈ 0

        controller.forceReclaimToOwner(reason: "test: watch dead, but books are complete")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }

        lock.lock()
        let booked = bookedGapDoses
        lock.unlock()
        let resumed = !controller.holdsAutomaticDosing

        XCTAssertTrue(booked.isEmpty, "nothing to book")
        XCTAssertTrue(resumed, "automatic dosing resumes on the clean verdict")
    }

    /// A pump that keeps its own history: when this phone reads the pump back, its driver reports the
    /// watch's bolus itself, and the store has it before the check. The check counts what the store
    /// holds, so the bolus is not booked a second time as an estimate.
    func testATakeBackCountsABolusThePhonesPumpDriverReported() throws {
        let controller = makeController()
        establishLoan(controller)                 // the watch's window starts at 10 U

        // The watch gave 1.15 U and its record never came; the pump's history has it.
        MockPumpManager.testOdometer = 11.15
        lock.lock()
        phoneDoseHistory = [DoseEntry(type: .bolus, startDate: Date(), value: 1.15, unit: .units, deliveredUnits: 1.15,
                                      syncIdentifier: "0b01")]
        lock.unlock()

        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }

        lock.lock(); let booked = bookedGapDoses; let urgent = urgentNotices; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "the bolus is in the store once; an estimate would count it twice")
        XCTAssertFalse(urgent.contains("Insulin Estimated After Sport Mode"))
        XCTAssertTrue(controller.persisted.ledger.bookings.isEmpty)
    }

    /// The watch's record of a bolus is still unsaved on this phone when the pump's own history brings
    /// the same bolus, under the same identifier: counted once, neither missing nor doubled.
    func testATakeBackCountsABolusOnceWhenTheWatchAndThePumpBothReportIt() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        let given = Date()
        let relayed = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                                record: LoanDoseRecord(kind: .bolus, startDate: given, amount: 1.15, syncIdentifier: "0b01"),
                                loggedAt: given)
        lock.lock(); pumpEventWriteError = NSError(domain: "test", code: 1); lock.unlock()   // the save fails: it stays unsaved
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [relayed], tombstones: [])).transportDictionary())
        settle()

        MockPumpManager.testOdometer = 11.15
        lock.lock()
        phoneDoseHistory = [DoseEntry(type: .bolus, startDate: given, value: 1.15, unit: .units, deliveredUnits: 1.15,
                                      syncIdentifier: "0b01")]
        lock.unlock()

        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }

        lock.lock(); let booked = bookedGapDoses; let urgent = urgentNotices; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "nothing is missing")
        XCTAssertFalse(urgent.contains(PodLoanPhoneController.overstatedTitle), "and nothing is counted twice")
    }

    /// Insulin the looper logged by hand (a pen) came from no pump, so it explains none of the pump's
    /// total: the watch's bolus whose record never came is still booked.
    func testATakeBackDoesNotCountADoseLoggedByHand() throws {
        let controller = makeController()
        establishLoan(controller)

        MockPumpManager.testOdometer = 12.0       // the watch gave 2 U and its record never came
        lock.lock()
        phoneDoseHistory = [DoseEntry(type: .bolus, startDate: Date(), value: 2.0, unit: .units, deliveredUnits: 2.0,
                                      syncIdentifier: "pen", manuallyEntered: true)]
        lock.unlock()

        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 2.0, accuracy: 0.1)
    }

    /// A record saved while the loan ran is still among the watch's records this phone holds when the
    /// take-back's own save fails: it is counted once, from the store.
    func testATakeBackCountsARecordSavedEarlierOnce() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        let relayed = makeEvent(seq: 1, units: 1.0, at: Date())
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [relayed], tombstones: [])).transportDictionary())
        waitUntil(timeout: 5, "the record is saved") {
            self.lock.lock(); defer { self.lock.unlock() }; return self.savedLoanDoses.contains { $0.type == .bolus }
        }
        lock.lock(); pumpEventWriteError = NSError(domain: "test", code: 1); lock.unlock()
        MockPumpManager.testOdometer = 11.0

        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        lock.lock(); let booked = bookedGapDoses; let urgent = urgentNotices; lock.unlock()
        XCTAssertTrue(booked.isEmpty)
        XCTAssertFalse(urgent.contains(PodLoanPhoneController.overstatedTitle), "not counted from the store and again from the watch's copy")
    }

    /// A record this phone holds but could not save is still counted: the check reads the store and
    /// the records not yet in it.
    func testATakeBackCountsARecordItCouldNotSave() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        lock.lock(); pumpEventWriteError = NSError(domain: "test", code: 1); lock.unlock()
        let relayed = makeEvent(seq: 1, units: 1.0, at: Date())
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [relayed], tombstones: [])).transportDictionary())
        settle()
        MockPumpManager.testOdometer = 11.0

        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertTrue(booked.isEmpty)
    }

    /// The watch answers the phone's stop with everything it holds, and that can land after the
    /// take-back but before the pod is read. The check is made at the reading, on the records the phone
    /// has by then, so a bolus that arrived in between is not also booked as an estimate.
    func testATakeBackCountsRecordsThatArriveBeforeThePodIsRead() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let given = Date()
        MockPumpManager.testOdometer = 11.0
        lock.lock(); connectionReady = false; lock.unlock()        // the pod has not answered yet

        controller.forceReclaimToOwner(reason: "test: take-back")
        waitForState(controller, .owner)

        let bolus = makeEvent(seq: 1, units: 1.0, at: given)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [bolus], tombstones: [], recovered: true)).transportDictionary())
        waitUntil(timeout: 5, "the watch's records are saved") {
            self.lock.lock(); defer { self.lock.unlock() }; return self.savedLoanDoses.contains { $0.type == .bolus }
        }

        lock.lock(); connectionReady = true; lock.unlock()         // now the pod is read
        waitUntil(timeout: 8, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "the bolus arrived before the check and is counted by it")
    }

    /// The watch's answer to the stop: its last offer, with everything it still held.
    private func watchAnswersTheStop(_ controller: PodLoanPhoneController, loan: Int, with events: [LoanEvent]) throws {
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: loan, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: events, tombstones: [], recovered: true)).transportDictionary())
    }

    private var estimatesBooked: Int { lock.lock(); defer { lock.unlock() }; return bookedGapDoses.count }

    /// The pump is read before the watch's records arrive: the check waits for them, so a watch that is
    /// there is never booked over. Dosing is held and insulin on board is pending meanwhile.
    func testATakeBackWaitsForAWatchThatAnswersAfterThePodIsRead() throws {
        let controller = makeController(takeBackWaitsForRecords: 60)
        let grant = establishLoan(controller)
        XCTAssertFalse(controller.insulinOnBoardIsPending, "a running loan has its own display")
        let given = Date()
        MockPumpManager.testOdometer = 11.0

        controller.forceReclaimToOwner(reason: "test: take-back")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "the check waits") { self.diagMatching("take-back check waits") != nil }
        settle()
        XCTAssertEqual(estimatesBooked, 0, "nothing is booked while the watch may still answer")
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertTrue(controller.insulinOnBoardIsPending)
        lock.lock(); let cancels = cancelCalls; lock.unlock()
        XCTAssertEqual(cancels, 1, "the watch's temp ends at the reading, not at the verdict")

        try watchAnswersTheStop(controller, loan: grant.epoch, with: [makeEvent(seq: 1, units: 1.0, at: given)])
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing && !controller.insulinOnBoardIsPending }
        XCTAssertEqual(estimatesBooked, 0)
        lock.lock(); let cancelsAfter = cancelCalls; let urgent = urgentNotices; lock.unlock()
        XCTAssertEqual(cancelsAfter, 1, "the temp is cancelled once")
        XCTAssertFalse(urgent.contains(PodLoanPhoneController.estimatedTitle))
    }

    /// The watch has answered and the pump still gave more than its records say: no more waiting.
    func testATakeBackBooksWhatTheWatchsLastRecordsDoNotExplain() throws {
        let controller = makeController(takeBackWaitsForRecords: 60)
        let grant = establishLoan(controller)
        let given = Date()
        MockPumpManager.testOdometer = 12.0

        controller.forceReclaimToOwner(reason: "test: take-back")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "the check waits") { self.diagMatching("take-back check waits") != nil }
        try watchAnswersTheStop(controller, loan: grant.epoch, with: [makeEvent(seq: 1, units: 1.0, at: given)])
        waitUntil(timeout: 5, "the rest is booked") { self.estimatesBooked == 1 }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 1.0, accuracy: 0.05)
    }

    /// A watch that never answers: the estimate is booked when the wait is over.
    func testATakeBackFromASilentWatchBooksTheEstimateAfterTheWait() throws {
        let controller = makeController(takeBackWaitsForRecords: 4)
        establishLoan(controller)
        MockPumpManager.testOdometer = 11.0
        let stopped = Date()

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 4, "the check waits") { self.diagMatching("take-back check waits") != nil }
        XCTAssertEqual(estimatesBooked, 0)
        waitUntil(timeout: 8, "the estimate") { self.estimatesBooked == 1 }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(stopped), 4)
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing && !controller.insulinOnBoardIsPending }
        settle()
        XCTAssertEqual(estimatesBooked, 1, "booked once")
    }

    /// iOS suspends the app during the wait and its timer never runs: the next loop cycle settles it.
    func testAWaitTheAppSleptThroughIsSettledAtTheNextLoopCycle() throws {
        var asleep: TimeInterval = 0
        let controller = makeController(now: { Date().addingTimeInterval(asleep) }, takeBackWaitsForRecords: 600)
        establishLoan(controller)
        MockPumpManager.testOdometer = 11.0

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "the check waits") { self.diagMatching("take-back check waits") != nil }
        controller.considerOwedAudit()
        settle()
        XCTAssertEqual(estimatesBooked, 0, "a cycle inside the wait changes nothing")
        XCTAssertTrue(controller.holdsAutomaticDosing)

        asleep = 700
        controller.considerOwedAudit()
        waitUntil(timeout: 5, "the estimate") { self.estimatesBooked == 1 }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
    }

    /// Records that already explain the pump's total leave nothing to wait for.
    func testATakeBackWithNothingUnexplainedDoesNotWait() throws {
        let controller = makeController(takeBackWaitsForRecords: 600)
        establishLoan(controller)
        MockPumpManager.testOdometer = 10.05

        controller.forceReclaimToOwner(reason: "test: watch dead, but books are complete")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "clean verdict") { self.diagMatching("insulin after take-back is clean") != nil }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing && !controller.insulinOnBoardIsPending }
        XCTAssertNil(diagMatching("take-back check waits"))
    }

    /// Insulin on board stays pending, and dosing held, until the estimate is in the store: lifted
    /// sooner, the phone would show and dose on a number without it.
    func testInsulinOnBoardIsPendingUntilTheEstimateIsSaved() throws {
        let controller = makeController()
        establishLoan(controller)
        MockPumpManager.testOdometer = 11.0
        holdGapBooking = true

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "the estimate is being saved") { self.lock.lock(); defer { self.lock.unlock() }; return self.heldGapBooking != nil }
        settle()
        XCTAssertTrue(controller.insulinOnBoardIsPending)
        XCTAssertTrue(controller.holdsAutomaticDosing)

        lock.lock(); let answer = heldGapBooking; heldGapBooking = nil; lock.unlock()
        answer?(true)
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing && !controller.insulinOnBoardIsPending }
        XCTAssertEqual(controller.persisted.ledger.bookings.count, 1)
    }

    /// The next loan's insulin history is this phone's, so a Start waits for the last loan's check.
    func testAStartIsRefusedWhileATakeBackWaitsForTheWatchsRecords() throws {
        let controller = makeController(takeBackWaitsForRecords: 60)
        establishLoan(controller)
        MockPumpManager.testOdometer = 11.0
        controller.forceReclaimToOwner(reason: "test: take-back")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "the check waits") { self.diagMatching("take-back check waits") != nil }

        let answered = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [answered], timeout: 5)
        guard case .denied? = lastSent() else { return XCTFail("expected a refusal, got \(String(describing: lastSent()))") }
        XCTAssertEqual(controller.state, .owner)
    }

    func testHowLongATakeBackWaitsForTheWatchsRecords() {
        let stopped = Date()
        func waits(_ after: TimeInterval, recordsIn: Bool = false, stoppedAt: Date? = stopped) -> Bool {
            LoanControl.mayStillHearRecords(closingRecordsIn: recordsIn, stoppedAt: stoppedAt, now: stopped.addingTimeInterval(after))
        }
        XCTAssertTrue(waits(0))
        XCTAssertTrue(waits(14.9))
        XCTAssertFalse(waits(15))
        XCTAssertFalse(waits(3, recordsIn: true), "the watch has said everything")
        XCTAssertFalse(waits(3, stoppedAt: nil), "the app relaunched since")
        XCTAssertFalse(waits(-3600), "a clock set back does not stretch the wait")
    }

    /// The returning watch's real records replace the placeholder.
    func testReturningWatchRetiresTheGapBooking() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 12.5

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        // The watch returns and offers the events it never streamed.
        let realTail = tempEvent(seq: 1, rate: 5.0, start: Date().addingTimeInterval(-.minutes(30)), durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [realTail], tombstones: [], recovered: true)).transportDictionary())

        waitUntil(timeout: 5, "gap retired") { self.lock.lock(); defer { self.lock.unlock() }; return !self.deletedGapSyncs.isEmpty }
        // The notice is sent after the delete returns, from the controller's queue. Good news,
        // so the normal channel: IOB and COB are now right.
        waitUntil(timeout: 5, "the user is told their numbers changed, and why") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.notices.contains { $0.contains("Watch Records Recovered") }
        }
        lock.lock()
        XCTAssertFalse(urgentNotices.contains { $0.contains("Watch Records Recovered") }, "not time-sensitive")
        lock.unlock()

        lock.lock()
        let deleted = deletedGapSyncs
        lock.unlock()

        XCTAssertTrue(deleted.first?.hasPrefix("LOAN-AUDIT-GAP-e\(grant.epoch)-") ?? false, "the estimate retires by its window's name")
        waitUntil(timeout: 5, "state cleared") {
            controller.persisted.ledger.bookings.isEmpty
        }
    }

    /// A redelivered pre-death offer explains nothing new and does not retire the placeholder.
    func testRedeliveredPreDeathOfferDoesNotRetireTheGap() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // The watch streams ONE event, then dies. The salvage commits it.
        let streamed = tempEvent(seq: 1, rate: 2.0, start: Date().addingTimeInterval(-.minutes(20)), durationMinutes: 10)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [streamed], tombstones: [])).transportDictionary())
        settle()

        MockPumpManager.testOdometer = 13.0     // well beyond what the streamed temp explains

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        // WC redelivers the PRE-death offer — the same already-committed event, nothing new.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [streamed], tombstones: [], recovered: true)).transportDictionary())
        settle()

        lock.lock(); let deleted = deletedGapSyncs; lock.unlock()
        XCTAssertTrue(deleted.isEmpty, "an offer that commits no NEW doses explains nothing — the placeholder must stand")
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty)
    }

    /// The take-back saves the records the phone holds while it reads the pod. When the read is the
    /// faster of the two, the estimate is booked before that save lands; the save carries the very
    /// records the estimate was computed from, so it explains nothing new and the estimate stands. Only
    /// the watch's own records, when it is back, replace it.
    func testTheTakeBacksOwnSaveDoesNotRetireItsEstimate() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        // Streamed, not yet saved: the take-back saves it.
        let streamed = tempEvent(seq: 1, rate: 0.0, start: Date().addingTimeInterval(-.minutes(1)), durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [streamed], tombstones: [])).transportDictionary())
        settle()

        let bolusAt = Date()                     // inside the window: after the takeover reading
        MockPumpManager.testOdometer = 12.5      // a bolus the phone has no record of
        holdPumpEventWrites = true
        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "estimate booked while the save is held") {
            self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty && self.heldPumpEventWrite != nil
        }
        waitUntil(timeout: 5, "estimate on the ledger") { !controller.persisted.ledger.bookings.isEmpty }

        lock.lock(); holdPumpEventWrites = false; lock.unlock()
        releaseHeldPumpEventWrite()
        waitUntil(timeout: 5, "the take-back's save is acknowledged") { self.diagMatching("records saved in") != nil }
        settle()

        lock.lock(); let deletedEarly = deletedGapSyncs; lock.unlock()
        XCTAssertTrue(deletedEarly.isEmpty, "the records the estimate was computed from do not retire it")
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty)

        // The watch is back with the bolus.
        let bolus = makeEvent(seq: 2, units: 0.5, at: bolusAt)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [streamed, bolus], tombstones: [], recovered: true)).transportDictionary())
        waitUntil(timeout: 5, "the watch's records retire it") { self.lock.lock(); defer { self.lock.unlock() }; return !self.deletedGapSyncs.isEmpty }
    }

    /// A take-back that finds less insulin than the phone counts says insulin on board is high until the
    /// watch's records arrive. Streams one 1 U bolus the pod never gave, then dies.
    private func takeBackWithInsulinOnBoardOverstated(_ controller: PodLoanPhoneController) throws -> (LoanGrant, LoanEvent) {
        let grant = establishLoan(controller)
        let streamed = makeEvent(seq: 1, units: 1.0, at: Date())
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [streamed], tombstones: [])).transportDictionary())
        settle()
        MockPumpManager.testOdometer = 10.0     // the pod gave nothing

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "overstated verdict") { self.diagMatching("insulin warning after take-back: residual -") != nil }
        waitUntil(timeout: 5, "remembered") { controller.persisted.ledger.overstated != nil }
        XCTAssertTrue(urgentNotices.contains("Insulin On Board May Be Overstated"))
        return (grant, streamed)
    }

    /// The returning watch's records, past what the phone held, correct insulin on board: the looper is
    /// told it is exact again, on the normal channel, and the verdict is cleared.
    func testTheWatchsLateRecordsSayInsulinOnBoardIsExactAgain() throws {
        let controller = makeController()
        let (grant, streamed) = try takeBackWithInsulinOnBoardOverstated(controller)

        let rest = tempEvent(seq: 2, rate: 0.0, start: Date().addingTimeInterval(-.minutes(30)), durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [streamed, rest], tombstones: [], recovered: true)).transportDictionary())

        waitUntil(timeout: 5, "told") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.notices.contains("Watch Records Recovered")
        }
        lock.lock()
        XCTAssertFalse(urgentNotices.contains("Watch Records Recovered"), "not time-sensitive")
        lock.unlock()
        waitUntil(timeout: 5, "cleared") { controller.persisted.ledger.overstated == nil }
    }

    /// A redelivered copy of records the phone already held completes nothing: no word, the verdict stands.
    func testRedeliveredRecordsLeaveInsulinOnBoardOverstated() throws {
        let controller = makeController()
        let (grant, streamed) = try takeBackWithInsulinOnBoardOverstated(controller)

        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [streamed], tombstones: [], recovered: true)).transportDictionary())
        settle()

        lock.lock(); let told = notices.contains("Watch Records Recovered"); lock.unlock()
        XCTAssertFalse(told)
        XCTAssertNotNil(controller.persisted.ledger.overstated)
    }

    /// The verdict survives a relaunch.
    func testAnOverstatedVerdictIsSaved() {
        var state = PodLoanPhoneState()
        state.ledger.overstated = .init(units: 0.68, at: Date(timeIntervalSince1970: 1_000_000), window: DateInterval(start: Date(timeIntervalSince1970: 900_000), duration: 3600),
                                        epoch: 111, cursor: 1)
        XCTAssertEqual(PodLoanPhoneState(rawValue: state.rawValue)?.ledger.overstated, state.ledger.overstated)
    }

    /// A launch retries the placeholder delete only when it failed after the watch's records
    /// committed (`deleteFailedAfterRecords`).
    func testPersistedGapDeleteRetriesOnFreshLaunch() throws {
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e7-1", units: 1.75, deleteFailed: true)] }

        // Held for the test's duration — init's retry runs on a `[weak self]` queue.async, so an
        // unretained controller can deallocate before its own retry fires.
        let controller = makeController()   // simulates the next app launch finding stale gap state
        _ = controller

        waitUntil(timeout: 5, "launch retry succeeds") {
            controller.persisted.ledger.bookings.isEmpty
        }
        lock.lock()
        let deleted = deletedGapSyncs
        lock.unlock()
        XCTAssertEqual(deleted, ["LOAN-AUDIT-GAP-e7-1"], "retried from the PERSISTED ledger, no offer involved")
    }

    /// Launch-time store work waits for protected data (reboot before first unlock).
    func testLaunchStoreWorkWaitsForProtectedData() throws {
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e9-1", units: 1.0, deleteFailed: true)] }
        var unlock: (() -> Void)?
        let controller = makeController(whenProtectedDataAvailable: { work in unlock = work })
        _ = controller

        // Locked: the retry must not have touched the store.
        spinMain(0.3)
        lock.lock(); let attemptsWhileLocked = deletedGapSyncs.count; lock.unlock()
        XCTAssertEqual(attemptsWhileLocked, 0, "store work ran during the pre-first-unlock window")
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty)

        // First unlock: the deferred work runs and the retry completes.
        unlock?()
        waitUntil(timeout: 5, "deferred retry runs at unlock") {
            self.lock.lock(); defer { self.lock.unlock() }; return self.deletedGapSyncs == ["LOAN-AUDIT-GAP-e9-1"]
        }
    }

    /// The failure side of the same path: launch retry fails again, state must survive for yet
    /// another attempt rather than being dropped or silently swallowed.
    func testPersistedGapDeleteThatFailsAgainAtLaunchKeepsState() throws {
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e3-1", units: 0.9, deleteFailed: true)] }
        lock.lock(); gapDeleteSucceeds = false; lock.unlock()

        let controller = makeController()
        _ = controller

        waitUntil(timeout: 5, "launch retry attempted") { self.lock.lock(); defer { self.lock.unlock() }; return !self.deletedGapSyncs.isEmpty }
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty,
                        "still failing — state must survive for the NEXT launch or offer, not vanish")
    }

    /// A placeholder nothing explained survives launch: the insulin is still in the body.
    func testPersistedGapWithoutRecordsSurvivesLaunch() throws {
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e11-1", units: 0.85)] }

        let controller = makeController()   // the next app launch
        _ = controller

        // Give init's queue.async retry the same room the other launch tests give it; the
        // assertion is that nothing happens in that window.
        let settled = expectation(description: "launch settled")
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { settled.fulfill() }
        wait(for: [settled], timeout: 5)

        lock.lock(); let deleted = deletedGapSyncs; lock.unlock()
        XCTAssertTrue(deleted.isEmpty, "an unexplained placeholder must NOT be deleted at launch — the insulin is still real")
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty,
                        "the booking must persist so it keeps standing until the watch returns or it decays out")
    }

    /// A failed placeholder delete must be loud and keep its state — a silent failure here is a
    /// double-counted IOB (placeholder + real records both in the books).
    func testFailedGapDeleteKeepsStateAndSaysSo() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 12.5

        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        lock.lock(); gapDeleteSucceeds = false; lock.unlock()

        let realTail = tempEvent(seq: 1, rate: 4.0, start: Date().addingTimeInterval(-.minutes(25)), durationMinutes: 25)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [realTail], tombstones: [], recovered: true)).transportDictionary())

        waitUntil(timeout: 5, "failure logged") { self.diagMatching("estimate not deleted: the") != nil }
        XCTAssertFalse(controller.persisted.ledger.bookings.isEmpty,
                        "state survives a failed delete, so the next offer retries it")
    }

    // MARK: - Take-back: reach for the pod first

    private func revokeCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return sent.filter { if case .revoke = $0 { return true } else { return false } }.count
    }

    /// With the pod in reach the tap takes it at once: the watch is told to stop, once, and the
    /// phone owns the pod without waiting for an answer.
    func testTakeBackWithThePodInReachTellsTheWatchToStopAndTakesOver() throws {
        let controller = makeController()
        establishLoan(controller)

        controller.reclaimNow()
        waitForState(controller, .owner)

        XCTAssertEqual(revokeCount(), 1, "the watch is told once")
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the phone holds the pump")
        XCTAssertNotNil(diagMatching("pod link up"))
        XCTAssertFalse(notices.contains("Couldn't Reach MockPumpManager"))
    }

    /// While the take-back reaches for the pod the phone holds the pump but does not dose, and
    /// the tile says what it is waiting for.
    func testDosingIsHeldWhileATakeBackReachesForThePod() throws {
        PodLoanPhoneController.takeBackLinkLimit = 60
        let controller = makeController()
        establishLoan(controller)
        connectionReady = false

        controller.reclaimNow()
        waitForState(controller, .reclaimPending)
        waitUntil(timeout: 5, "pump taken") { !MockPumpManager.testConnectionReleased }

        XCTAssertTrue(controller.holdsAutomaticDosing, "nothing is imported yet, so nothing may dose")
        XCTAssertEqual(revokeCount(), 0, "the watch is not told until the pod answers")
        XCTAssertEqual(controller.reclaimProgress?.phase, .reachingPod)

        // The pod answers: the same attempt completes.
        connectionReady = true
        waitForState(controller, .owner)
        XCTAssertEqual(revokeCount(), 1)
    }

    /// The pod does not answer: the take-back is refused and the loan is exactly as it was.
    func testTakeBackIsRefusedWhenThePodDoesNotAnswer() throws {
        PodLoanPhoneController.takeBackLinkLimit = 0.5
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [makeEvent(seq: 1, units: 0.5, at: Date().addingTimeInterval(-.minutes(4)))],
                            tombstones: [])).transportDictionary())
        settle()
        let dosesBefore = addedDoses.count

        controller.reclaimNow()
        waitUntil(timeout: 5, "refused") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.notices.contains("Couldn't Reach MockPumpManager")
        }

        XCTAssertEqual(controller.state, .loaned, "the loan carries on")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the pump is released again")
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertEqual(revokeCount(), 0, "the watch was never told to stop")
        XCTAssertEqual(addedDoses.count, dosesBefore, "none of the watch's records were imported")
        XCTAssertFalse(controller.isReclaimSettling)
        XCTAssertNil(controller.reclaimProgress)
        XCTAssertNotNil(diagMatching("take-back refused"))
        lock.lock(); let last = controlCalls.last; let ends = backgroundTaskEnds; lock.unlock()
        XCTAssertEqual(last, true, "the Loop Failure warnings are stood down again")
        XCTAssertGreaterThanOrEqual(ends, 1, "the background hold is given back")

        // A second tap with the pod in reach succeeds.
        connectionReady = true
        controller.reclaimNow()
        waitForState(controller, .owner)
        XCTAssertEqual(revokeCount(), 1)
    }

    // MARK: - Nobody takes the pod while it is giving a bolus

    /// This phone's own bolus, `secondsLeft` from its end, as its pump's bolus state shows it.
    /// The watch's metadata for each dose goes to this phone's metadata store as its record arrives,
    /// under the dose's id; a record without metadata adds nothing.
    func testWatchDoseMetadataIsStoredUnderEachDoseIdAsTheRecordsArrive() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let at = Date().addingTimeInterval(-.minutes(10))
        let doseId = UUID(), decisionId = UUID()
        let metadata = DoseMetadata(origin: .automatic, device: .watch, decisionId: decisionId, activationType: .automatic)
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: at, amount: 0.5, doseId: doseId, doseMetadata: metadata),
                              loggedAt: at)
        let bare = LoanEvent(id: UUID(), seq: 2, provenance: .confirmed,
                             record: LoanDoseRecord(kind: .tempBasal, startDate: at, endDate: at.addingTimeInterval(.minutes(5)),
                                                    unitsPerHour: 1.0, doseId: UUID()),
                             loggedAt: at)

        let acked = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [bolus, bare], tombstones: [], recovered: false)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [acked], timeout: 5)

        lock.lock(); let stored = addedDoseMetadata; lock.unlock()
        XCTAssertEqual(stored, [[doseId: metadata]])
    }

    private func setBolusInProgress(secondsLeft: TimeInterval) {
        let now = Date()
        pump.status.bolusState = .inProgress(DoseEntry(type: .bolus, startDate: now.addingTimeInterval(-10),
                                                       endDate: now.addingTimeInterval(secondsLeft), value: 2, unit: .units, doseId: nil))
    }

    /// The watch's bolus, as only the pod's status shows it: this phone's bolus state says none.
    private func setPodGivingTheWatchsBolus(secondsLeft: TimeInterval) {
        pump.status.bolusState = .noBolus
        MockPumpManager.testPodBolusEndsAt = Date().addingTimeInterval(secondsLeft)
    }

    /// Start while this phone's bolus is being given: denied with the wait, nothing released, and
    /// the Start after the bolus goes through.
    func testStartIsDeniedWhileThisPhonesBolusIsBeingGiven() throws {
        let controller = makeController()
        setBolusInProgress(secondsLeft: 30)
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitUntil(timeout: 5, "denied") { if case .denied? = self.lastSent() { return true }; return false }

        guard case .denied(let denied)? = lastSent() else { return XCTFail("expected a denial") }
        XCTAssertTrue(denied.reason.contains("30 seconds"), "the watch shows how long to wait: \(denied.reason)")
        XCTAssertEqual(controller.state, .owner)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the pump was never released")
        XCTAssertTrue(controlCalls.isEmpty)
        XCTAssertNotNil(diagMatching("bolus is still being given"))

        pump.status.bolusState = .noBolus
        establishLoan(controller)
    }

    /// Start while the pod driver keeps the pod (a command to the pod is unconfirmed). The loan starts all
    /// the same, as one started without the phone would: the phone doses nothing, reads the pod to settle
    /// its command, and then the driver lets go.
    func testAStartGoesAheadWhileThePodDriverKeepsThePod() throws {
        let controller = makeController()
        MockPumpManager.testKeepsControl = true
        MockPumpManager.testReadSettlesCommand = true
        MockPumpManager.testForcedReadCount = 0

        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        waitUntil(timeout: 5, "grant") { if case .grant? = self.lastSent() { return true }; return false }

        XCTAssertEqual(controller.state, .grantOffered, "not refused")
        XCTAssertTrue(controller.holdsAutomaticDosing, "the phone doses nothing while the watch has the loan")
        XCTAssertNotNil(diagMatching("has not confirmed this phone's last command; lending all the same"))
        waitUntil(timeout: 5, "the pod is read and the driver lets go") { MockPumpManager.testConnectionReleased }
        XCTAssertGreaterThanOrEqual(MockPumpManager.testForcedReadCount, 1, "one read settles the command")
    }

    /// Start while this phone's bolus is still being sent to the pod: the bolus counts already.
    func testStartIsDeniedWhileThisPhonesBolusIsBeingSent() throws {
        let controller = makeController()
        pump.status.bolusState = .initiating
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitUntil(timeout: 5, "denied") { if case .denied? = self.lastSent() { return true }; return false }

        guard case .denied(let denied)? = lastSent() else { return XCTFail("expected a denial") }
        XCTAssertEqual(denied.reason, "A bolus is still being given. Try again when it has finished.")
        XCTAssertFalse(MockPumpManager.testConnectionReleased)
    }

    /// A tapped take-back finds the pod giving the watch's bolus: refused, the loan exactly as it
    /// was, the looper told to wait. The tap after the bolus takes the pod.
    func testATappedTakeBackIsRefusedWhileTheWatchsBolusIsBeingGiven() throws {
        let controller = makeController()
        establishLoan(controller)
        setPodGivingTheWatchsBolus(secondsLeft: 30)
        let readsBefore = MockPumpManager.testForcedReadCount

        controller.reclaimNow()
        waitUntil(timeout: 5, "refused") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.notices.contains("Wait for the Bolus")
        }

        XCTAssertGreaterThan(MockPumpManager.testForcedReadCount, readsBefore, "the pod was read before deciding")
        XCTAssertEqual(controller.state, .loaned, "the loan carries on")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the pump is released again")
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertEqual(revokeCount(), 0, "the watch was never told to stop")
        XCTAssertNil(controller.reclaimProgress)
        XCTAssertNotNil(diagMatching("take-back refused: the pod is giving the watch's bolus"))

        MockPumpManager.testPodBolusEndsAt = nil
        controller.reclaimNow()
        waitForState(controller, .owner)
        XCTAssertEqual(revokeCount(), 1)
    }

    /// A take-over on silence finds the pod giving the watch's bolus: no wait loop on a timer a pocketed
    /// phone would sleep through. It lets go unchanged and says nothing; the first cycle after the bolus
    /// ends tries again and takes the pod.
    func testATakeOverOnSilenceThatMeetsTheWatchsBolusTriesAgainAtTheNextCycle() throws {
        let controller = makeController()
        establishLoan(controller)
        setPodGivingTheWatchsBolus(secondsLeft: 1)

        controller.reclaimNow(onSilence: true)
        waitUntil(timeout: 5, "let go") { self.diagMatching("trying again at the first cycle after it") != nil }
        waitForState(controller, .loaned)
        XCTAssertEqual(revokeCount(), 0)
        XCTAssertFalse(notices.contains("Wait for the Bolus"), "nothing to ask of the looper")

        controller.considerOwedTakeBack()
        XCTAssertEqual(controller.state, .loaned, "a cycle before the bolus ends tries nothing")

        MockPumpManager.testPodBolusEndsAt = nil   // the pod finished
        spinMain(1.2)
        controller.considerOwedTakeBack()
        waitForState(controller, .owner)
        XCTAssertEqual(revokeCount(), 1, "then the watch is told to stop, once")
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "and the phone holds the pump")
    }

    /// A refused take-back from a loan the phone only inferred leaves the phone stood aside.
    func testRefusedTakeBackFromAnInferredLoanStaysStoodAside() throws {
        PodLoanPhoneController.takeBackLinkLimit = 0.5
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "yield engaged") { controller.yieldingToInferredLoan }
        connectionReady = false

        controller.reclaimNow()
        waitUntil(timeout: 5, "refused") { self.diagMatching("take-back refused") != nil }

        XCTAssertEqual(controller.state, .owner)
        XCTAssertTrue(controller.yieldingToInferredLoan, "still stood aside")
        XCTAssertTrue(MockPumpManager.testConnectionReleased)
        XCTAssertTrue(controller.holdsAutomaticDosing)
        XCTAssertFalse(controller.isReclaimSettling, "no settle: the pod did not come home")
        XCTAssertEqual(revokeCount(), 0)
    }

    /// A relaunch in the middle of a take-back finishes the attempt rather than leaving the
    /// pump taken with the loan still running.
    func testATakeBackCutShortByARelaunchIsRefusedWhenThePodIsAway() throws {
        PodLoanPhoneController.takeBackLinkLimit = 60
        let first = makeController()
        establishLoan(first)
        connectionReady = false
        first.reclaimNow()
        waitForState(first, .reclaimPending)
        waitUntil(timeout: 5, "pump taken") { !MockPumpManager.testConnectionReleased }

        PodLoanPhoneController.takeBackLinkLimit = 0.5
        let relaunched = makeController()
        XCTAssertTrue(relaunched.holdsAutomaticDosing, "held from the first moment after the relaunch")
        waitUntil(timeout: 5, "refused after relaunch") { relaunched.state == .loaned }
        waitUntil(timeout: 5, "pump released") { MockPumpManager.testConnectionReleased }
        XCTAssertTrue(relaunched.holdsAutomaticDosing)
    }

    /// A take-back of a faulted pod: the take-back's own read is the pod's last, before the settle
    /// opens, and the pod refuses every read after. Its total is final, so it settles the return and
    /// the take-back check rules on it, instead of the settle reopening every cycle.
    func testATakeBackOfAFaultedPodSettlesOnItsFinalTotal() throws {
        MockPumpManager.testOdometer = 12.0
        let controller = makeController()
        establishLoan(controller)
        MockPumpManager.testOdometerAt = Date().addingTimeInterval(-60)
        MockPumpManager.testPodFaulted = true

        controller.reclaimNow()
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the return settles on the final total") {
            self.diagMatching("its last total is final") != nil
        }
        XCTAssertFalse(controller.isReclaimSettling, "the pump tile is no longer held as reconnecting")
        waitUntil(timeout: 5, "the take-back check ruled") { self.diagMatching("take-back check: delivered") != nil }
        drainMainQueue()
        lock.lock(); let returns = diags.filter { $0.contains("back in control of the pod") }.count; lock.unlock()
        XCTAssertEqual(returns, 1, "one return, one settle window")
    }

    /// The settle after a take-back runs against its own promise and holds at cap.
    func testSettleAfterATakeBackRunsOneStageAgainstItsPromise() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        establishLoan(controller)
        controller.reclaimNow()
        waitUntil(timeout: 5, "link up") { self.diagMatching("pod link up") != nil }
        connectionReady = false                    // nothing verifies — the settle stays open
        waitForState(controller, .owner)

        guard controller.isReclaimSettling else { return }   // the first read already landed
        let early = try XCTUnwrap(controller.reclaimProgress)
        XCTAssertEqual(early.phase, .forceReclaimingPod)
        XCTAssertEqual(early.expectedBy.timeIntervalSince(early.startedAt), 10, accuracy: 0.5)

        clock = clock.addingTimeInterval(20)       // past the promise
        let over = try XCTUnwrap(controller.reclaimProgress)
        XCTAssertEqual(over.phase, .forceReclaimingPod)
        XCTAssertEqual(over.fraction ?? -1, 0.95, accuracy: 0.001, "cap and hold, not restart")
    }

    // MARK: - The BLE settle is the wait the bar draws

    /// A watch-initiated hand-back publishes settle progress.
    func testWatchInitiatedHandbackPublishesSettleProgress() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        let grant = establishLoan(controller)
        connectionReady = false            // the pod's link is not back, so the settle stays open

        let ackSent = expectSend()
        let event = makeEvent(seq: 1, units: 0.4, at: clock.addingTimeInterval(-.minutes(3)))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: clock, finalStatus: nil, odometer: nil,
                          events: [event], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        let atStart = try XCTUnwrap(controller.reclaimProgress,
                                    "a watch-initiated hand-back must publish progress for its settle")
        XCTAssertEqual(atStart.phase, .reconnectingToPod)
        XCTAssertEqual(atStart.fraction ?? -1, 0, accuracy: 0.001, "anchored where the settle began")
        XCTAssertEqual(atStart.expectedBy.timeIntervalSince(atStart.startedAt), 10, accuracy: 0.001,
                       "the settle runs to its own promise, not to the 5-minute ceiling")

        clock = clock.addingTimeInterval(6)
        let later = try XCTUnwrap(controller.reclaimProgress)
        XCTAssertEqual(later.phase, .reconnectingToPod)
        XCTAssertEqual(later.fraction ?? -1, 0.6, accuracy: 0.001, "the bar moves with the clock")
        XCTAssertEqual(later.elapsed, 6, accuracy: 0.001, "and so do the label's ticking seconds")
        XCTAssertGreaterThan(later.fraction ?? -1, atStart.fraction ?? 0)
    }

    /// The settle promise is an expectation: the bar caps at 0.95 and holds; 5 min is the bound.
    func testSettleFractionCapsAndHoldsWhenTheSettleOverruns() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        let grant = establishLoan(controller)
        connectionReady = false

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: clock, finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        // The phase is visible before its observer stamps the settle start; let that land first.
        drainMainQueue()

        clock = clock.addingTimeInterval(9.5)       // 0.95 of the 10 s promise
        let capped = try XCTUnwrap(controller.reclaimProgress)
        XCTAssertEqual(capped.phase, .reconnectingToPod)
        XCTAssertEqual(capped.fraction ?? -1, 0.95, accuracy: 0.001,
                       "the bar never reads done before the round-trip lands")

        clock = clock.addingTimeInterval(50.5)      // 60 s: deep past the promise
        let overrun = try XCTUnwrap(controller.reclaimProgress,
                                    "an overrun is still a live settle, not a cleared one")
        XCTAssertEqual(overrun.phase, .reconnectingToPod, "no slow-mode phase left to re-baseline into")
        XCTAssertEqual(overrun.fraction ?? -1, 0.95, accuracy: 0.001, "held at the cap, not restarted")
        XCTAssertEqual(overrun.elapsed, 60, accuracy: 0.001,
                       "the seconds keep climbing so a capped bar still reads as alive")

        clock = clock.addingTimeInterval(130)       // 190 s: the worst settle ever measured
        let worst = try XCTUnwrap(controller.reclaimProgress)
        XCTAssertEqual(worst.phase, .reconnectingToPod)
        XCTAssertEqual(worst.fraction ?? -1, 0.95, accuracy: 0.001)
        XCTAssertEqual(worst.elapsed, 190, accuracy: 0.001)
    }

    /// Every settle tick forces a real pod read (a cheap read returns the old lastSync); the
    /// in-flight latch keeps reads from stacking. Clock parked an hour ahead to keep the settle open.
    func testSettleForcesARealReadEveryTick() throws {
        clock = Date().addingTimeInterval(.hours(1))
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        let grant = establishLoan(controller)
        connectionReady = true              // the link is up, so the settle can force from tick 0

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: clock, finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        waitUntil(timeout: 5, "the settle forces its first real read") {
            MockPumpManager.testForcedReadCount >= 1
        }

        // Reads must keep being real while the settle is open.
        let ticksPassed = XCTestExpectation(description: "several ticks pass")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { ticksPassed.fulfill() }
        wait(for: [ticksPassed], timeout: 10)
        XCTAssertGreaterThanOrEqual(MockPumpManager.testForcedReadCount, 2,
                                    "an open settle keeps doing REAL round-trips — the cheap no-radio path is what stalled 169 s in the field")
        XCTAssertTrue(controller.isReclaimSettling, "the settle is still open, so ticks are still running")

        // Drop the link so the leftover chase is a no-op for later tests.
        connectionReady = false
    }

    /// The end condition. "The pod is back" is a completed pod round-trip, not a Bluetooth state,
    /// so the bar clears on the verification and not a moment earlier.
    func testSettleProgressClearsOnceTheRoundTripVerifies() throws {
        // Real clock: verification compares the pump's lastSync with the settle start.
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        XCTAssertEqual(controller.reclaimProgress?.phase, .reconnectingToPod)

        connectionReady = true
        waitUntil(timeout: 8, "reclaim verification") { !controller.isReclaimSettling }
        XCTAssertNil(controller.reclaimProgress,
                     "a verified round-trip is the pod being home — there is nothing left to draw")
        // Background holds must balance at rest.
        lock.lock(); let begins = backgroundTaskBegins; let ends = backgroundTaskEnds; lock.unlock()
        XCTAssertGreaterThanOrEqual(begins, 1, "the reclaim held background execution for its wait")
        XCTAssertEqual(ends, begins, "every hold released once the wait resolved")
    }

    // MARK: - Request TTL (queued-channel ghosts)

    /// A request older than the watch's wait earns no grant; a fresh one still grants.
    func testStaleRequestIsIgnoredAndAFreshOneStillGrants() throws {
        let controller = makeController(now: { self.clock })

        // Delivered 30 s late: the watch gave up after its 10 s wait and may have started without this phone.
        controller.handleIncoming(userInfo: try LoanMessage.request(
            LoanRequest(watchBuild: "t", sentAt: clock.addingTimeInterval(-30))).transportDictionary())

        // The rejection is a silent return; stillness is the assertion.
        spinMain(0.4)
        XCTAssertEqual(controller.state, .owner, "a stale request must not move the state machine")
        lock.lock(); let sentDuringGhost = sent; lock.unlock()
        XCTAssertTrue(sentDuringGhost.isEmpty, "a stale request earns NOTHING — no grant, no denial: \(sentDuringGhost)")

        establishLoan(controller)   // fresh (nil-sentAt) request still grants — liveness + back-compat
    }

    // MARK: - Dormant-refresh throttle (seize credential pipe)

    /// The refresh throttle stamps at enqueue, so a burst yields one refresh.
    func testDormantRefreshBurstYieldsOneRefresh() {
        saveState { $0.watchUsesSportMode = true }
        let controller = makeController()

        let firstRefresh = expectSend()
        for _ in 0..<5 { controller.considerDormantRefresh() }
        wait(for: [firstRefresh], timeout: 5)
        // Let any leaked assemblies reach `sent`.
        spinMain(0.4)

        lock.lock()
        let refreshes = sent.filter { if case .dormantGrant = $0 { return true }; return false }
        lock.unlock()
        XCTAssertEqual(refreshes.count, 1, "one burst, one refresh — the throttle stamps at enqueue")
    }

    // MARK: - PHONE MIRROR (the minimum-deviation paradigm)

    private func seizeCredentialOutstanding() -> UUID {
        let token = UUID()
        saveState {
            $0.seizeToken = token
            $0.watchUsesSportMode = true
        }
        return token
    }

    private func futureEpochBatch(epoch: Int) throws -> [String: Any] {
        let now = Date()
        let event = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: now, amount: 0.5), loggedAt: now)
        return try LoanMessage.doseRecordBatch(DoseRecordBatch(epoch: epoch, events: [event], tombstones: [])).transportDictionary()
    }

    /// A future-epoch batch at `.owner` means a loan this phone never granted: yield instead of
    /// dosing on.
    func testFutureEpochBatchAtOwnerYieldsInsteadOfDosingOn() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()

        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "yield engaged") { controller.yieldingToInferredLoan }

        XCTAssertTrue(controller.podIsOnLoan, "the yielded posture IS a loan for every consumer")
        XCTAssertTrue(controller.isPodLoanedOut, "pill reads On Watch")
        XCTAssertEqual(controller.state, .owner, "…while the state machine stays truthful (retro-ack needs .owner)")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "authority and radio travel together — BLE released")
        XCTAssertTrue(controller.holdsAutomaticDosing, "automatic dosing held")

        // An interim offer with a token: retro-ack adopts the loan and `.loaned` holds.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "retro-ack adopted") { controller.state == .loaned && !controller.yieldingToInferredLoan }
        XCTAssertFalse(controller.yieldingToInferredLoan, "the inferred loan became the adopted loan")
    }

    /// The watch's hand-back offer can reach the phone before any other word of a loan it started
    /// alone. While the watch still holds the pod, adopting that loan releases the pump, so the
    /// phone's dosing is held.
    func testAdoptingALiveWatchStartedLoanReleasesThePump() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()

        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "adopted") { controller.state == .loaned }
        drainMainQueue()   // the release follows the state change on the controller's queue

        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the watch has the pod, so the phone releases it")
        XCTAssertTrue(controller.holdsAutomaticDosing, "and the phone's dosing is held")
        lock.lock(); let calls = controlCalls; lock.unlock()
        XCTAssertEqual(calls, [true], "the release is announced once")
    }

    /// The records of a watch-started loan that is already over (the watch died and came back, or
    /// has handed the pod back) come in without the phone giving up the pump.
    func testRecordsOfAFinishedWatchStartedLoanDoNotReleaseThePump() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: true, released: true,
                          seizeToken: token)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)

        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the phone keeps the pod throughout")
        lock.lock(); let calls = controlCalls; lock.unlock()
        XCTAssertFalse(calls.contains(true), "nothing was released")
    }

    /// The comparison both devices use: what the pump's total rose by, less what the records and
    /// the schedule explain. Signed, so a pump that delivered less than the records reads negative.
    func testInsulinNotInRecordsIsSigned() {
        let then = Date(timeIntervalSince1970: 1_790_000_000), now = then.addingTimeInterval(.minutes(10))
        let schedule = BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.2)])!
        func residual(_ totalNow: Double, _ records: [LoanDoseRecord] = []) -> Double {
            LoanReconciler.insulinNotInRecords(totalThen: 10, then: then, totalNow: totalNow, now: now,
                                               records: records, schedule: schedule, pulseUnits: 0.05)
        }
        XCTAssertEqual(residual(10.2), 0, accuracy: 0.001, "ten minutes of 1.2 U/h is 0.2 U")
        XCTAssertEqual(residual(11.2), 1.0, accuracy: 0.001, "a unit the records do not hold")
        XCTAssertEqual(residual(10.0), -0.2, accuracy: 0.001, "the pump delivered less than the schedule")
        let bolus = LoanDoseRecord(kind: .bolus, startDate: then.addingTimeInterval(60), amount: 1.0)
        XCTAssertEqual(residual(11.2, [bolus]), 0, accuracy: 0.001, "a recorded bolus explains it")
    }

    /// A pill tap from the yield is the ordinary take-back.
    func testInferredYieldPillTapTakesTheInheritedRoad() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "yield engaged") { controller.yieldingToInferredLoan }

        controller.reclaimNow()
        // Wait on the terminal condition, since the controller starts at `.owner`.
        waitUntil(timeout: 5, "force landed") {
            controller.state == .owner && !controller.yieldingToInferredLoan && !MockPumpManager.testConnectionReleased
        }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }

        XCTAssertFalse(controller.podIsOnLoan)
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the pod bid re-armed")
    }

    /// The tile tap reaches Take Back from the veto posture, and the reclaim re-arms the bid.
    func testTheTileTapReachesReclaimFromTheVetoPosture() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "yield engaged") { controller.yieldingToInferredLoan }

        XCTAssertTrue(controller.isPodLoanedOutForUI, "the tile's tap predicate includes the yield → Take Back")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "radio released, interlock armed — as a grant")
        controller.reclaimNow()                        // the tile tap
        waitUntil(timeout: 5, "force landed") {
            controller.state == .owner && !controller.yieldingToInferredLoan && !MockPumpManager.testConnectionReleased
        }
        XCTAssertFalse(controller.isPodLoanedOutForUI, "tile is the phone's own again")
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
    }

    /// A stale final offer draining during a live successor loan closes the books but yields
    /// rather than reclaiming.
    func testGhostDrainCloseYieldsInsteadOfStealingFromTheLiveLoan() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()

        // The ghost era: retro-ack adopts e4 (interim first — the drain is in progress).
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 4, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: true, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "ghost adopted") { controller.state == .loaned }

        // The LIVE loan's traffic lands mid-drain — dropped, but remembered as evidence.
        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        spinMain(0.2)

        // The ghost's FINAL offer closes its drain.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 4, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: true, released: true,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "close yielded") { controller.yieldingToInferredLoan }
        // The yield flag is saved before the radio is released, in the same queue turn.
        drainMainQueue()

        XCTAssertEqual(controller.state, .owner, "books closed at .owner…")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "…but custody NOT resumed — the pod stays the live loan's")
        XCTAssertTrue(controller.holdsAutomaticDosing, "and dosing never resumed under the live loan")
    }

    /// Every epoch advance re-issues the dormant credential.
    func testEpochAdvanceRefreshesTheDormantCredential() throws {
        let token = seizeCredentialOutstanding()
        saveState { $0.watchUsesSportMode = true }
        let controller = makeController()

        let first = expectSend()
        controller.considerDormantRefresh()
        wait(for: [first], timeout: 5)

        // Advance the epoch by retro-acking e3 and draining it; wait on the ack.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 3, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: true, released: true,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "ghost drained") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.sent.contains { if case .handbackAck = $0 { return true }; return false }
        }
        waitForState(controller, .owner)

        controller.considerDormantRefresh()
        waitUntil(timeout: 5, "second refresh") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.sent.filter { if case .dormantGrant = $0 { return true }; return false }.count >= 2
        }
        lock.lock()
        let epochs: [Int] = sent.compactMap { if case .dormantGrant(let d) = $0 { return d.grant.epoch }; return nil }
        lock.unlock()
        XCTAssertEqual(epochs, [1, 4], "provisional epochs track the phone's counter (0+1, then adopted-3+1) with no settings change and no 30-minute wait")
    }

    /// The retro-ack anchors the audit window at the offer's era, not the 2-hour default.
    func testRetroAckAnchorsTheAuditWindowAtTheOffersEra() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let eventStart = Date().addingTimeInterval(-1200)
        let event = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: eventStart, amount: 0.5), loggedAt: eventStart)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 4, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [event], tombstones: [], recovered: true, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "adopted") { controller.state == .loaned }

        let anchor = controller.persisted.loanStartedAt
        XCTAssertNotNil(anchor, "the window anchor is SET, never nil-to-default")
        XCTAssertEqual(anchor.map { abs($0.timeIntervalSince(eventStart)) < 1 }, true,
                       "…at the offer's earliest event")
    }

    /// Detector C, phone half: an unsolicited holdsPod status report for a newer epoch
    /// at .owner is books-dirty evidence — yield without waiting for dose traffic.
    func testHoldsPodStatusReportYieldsAtOwner() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: 5, lastDirectGlucoseAge: 60, lastEventSeq: 2,
            podFault: nil, holdsPod: true)).transportDictionary())
        waitUntil(timeout: 5, "yielded on the report") { controller.yieldingToInferredLoan }
        XCTAssertTrue(controller.isPodLoanedOut, "pill reads On Watch off the report alone")
    }

    /// A `holdsPod` report abandons a ghost grant into the yield.
    func testHoldsPodReportAbandonsAGhostGrantIntoTheYield() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()

        // The ghost: a request grants normally (nobody confirms — the "watch" is mid-seize).
        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        guard case .grant(let ghost)? = lastSent() else { throw SetupFailure.noGrant }
        XCTAssertEqual(controller.state, .grantOffered)

        // The answer: the watch holds a NEWER loan. The ghost can never confirm.
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: ghost.epoch + 1, lastDirectGlucoseAge: 30, lastEventSeq: 1,
            podFault: nil, holdsPod: true)).transportDictionary())
        waitUntil(timeout: 5, "ghost abandoned into the yield") {
            controller.state == .owner && controller.yieldingToInferredLoan
        }
        XCTAssertTrue(controller.isPodLoanedOut, "pill reads On Watch, not Handing over…")
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the pod stays released — the live loan needs it")

        // The reunion: the seized loan's offer adopts the burned epoch forward (epoch N+1).
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: ghost.epoch + 1, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "retro-ack adopted past the burned epoch") {
            controller.state == .loaned && !controller.yieldingToInferredLoan
        }
    }

    /// Structural gating holds for the abandon too: without the dormant credential a
    /// holdsPod report cannot move a grant-in-flight — watchless users stay bit-for-bit stock.
    func testGhostGrantAbandonRequiresTheCredential() throws {
        let controller = makeController()
        let grantSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        wait(for: [grantSent], timeout: 5)
        guard case .grant(let ghost)? = lastSent() else { throw SetupFailure.noGrant }

        controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
            epoch: ghost.epoch + 1, lastDirectGlucoseAge: 30, lastEventSeq: 1,
            podFault: nil, holdsPod: true)).transportDictionary())
        spinMain(0.3)
        XCTAssertEqual(controller.state, .grantOffered, "no credential — the report changes nothing")
        XCTAssertFalse(controller.yieldingToInferredLoan)
    }

    /// A take-back from the yield aims its revoke at the live loan, and the watch's answer is
    /// booked as that loan's records.
    func testTakeBackFromYieldAimsTheRevokeAtTheLiveLoanAndBooksItsAnswer() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController(now: { self.clock })

        controller.handleIncoming(userInfo: try futureEpochBatch(epoch: 5))
        waitUntil(timeout: 5, "yield engaged") { controller.yieldingToInferredLoan }

        let revokeSent = expectSend()
        controller.reclaimNow()
        wait(for: [revokeSent], timeout: 5)
        guard case .revoke(let aimed)? = lastSent() else {
            return XCTFail("expected the take-back's revoke, got \(String(describing: lastSent()))")
        }
        XCTAssertEqual(aimed.epoch, 5, "aimed at the live loan the evidence names, not this phone's stale epoch")
        waitUntil(timeout: 5, "pod taken") { controller.state == .owner && !controller.yieldingToInferredLoan }

        // The watch answers the revoke with that loan's final records, token attached.
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: clock, finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: true, released: nil,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "answer adopted") { self.diagMatching("adopting the loan the watch started") != nil }
        waitUntil(timeout: 8, "closed back to owner") {
            controller.state == .owner && !controller.yieldingToInferredLoan
        }
        XCTAssertFalse(MockPumpManager.testConnectionReleased, "the phone keeps the pod it took")
    }

    // MARK: - Grant anchor

    /// A failed takeover's `grantOfferedAt` does not leak into the next grant.
    func testANewGrantDoesNotInheritAFailedTakeoversClock() throws {
        clock = Date()
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })

        // Grant once, then abandon it: the watch says the grant never
        // arrived, which reclaims to owner — and under the old code never cleared the anchor.
        let g1 = offerGrant(controller)
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(
            StatusReport(epoch: g1.epoch, lastDirectGlucoseAge: nil,
                         lastEventSeq: 0, podFault: nil, holdsPod: false, knowsGrant: false)
        ).transportDictionary())
        waitForState(controller, .owner)

        // The phone refuses a grant until the pod has answered its reclaim: wait for that answer.
        waitUntil(timeout: 8, "reclaim verification") { controller.reclaimVerifiedAt != nil }

        // Six minutes: past the 5-minute settle window, which is asynchronous.
        clock = clock.addingTimeInterval(360)
        lock.lock(); diags.removeAll(); lock.unlock()
        let g2 = offerGrant(controller)
        XCTAssertNotEqual(g1.epoch, g2.epoch)

        // Ten seconds into the SECOND takeover, the watch reports progress.
        clock = clock.addingTimeInterval(10)
        controller.handleIncoming(userInfo: try LoanMessage.statusReport(
            StatusReport(epoch: g2.epoch, lastDirectGlucoseAge: nil,
                         lastEventSeq: 0, podFault: nil, holdsPod: false, knowsGrant: true)
        ).transportDictionary())

        waitUntil(timeout: 5, "in-progress diag") {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.diags.contains { $0.contains("taking the pod over") }
        }
        lock.lock()
        let line = diags.first { $0.contains("taking the pod over") } ?? ""
        lock.unlock()

        // Measured from THIS grant (10 s), not from the abandoned one (130 s).
        XCTAssertTrue(line.contains("over, 10 s after"),
                      "elapsed must be measured from the second grant; got: \(line)")
        XCTAssertFalse(line.contains("370 s after"),
                       "the abandoned takeover's clock leaked into the new grant: \(line)")
    }


    // MARK: - The grant carries the phone's own dosing strategy

    /// The watch now runs automatic bolus itself, so the grant passes the phone's strategy through.
    func testGrantCarriesThePhonesAutomaticBolusStrategy() {
        settings.automaticDosingStrategy = .automaticBolus
        let controller = makeController()
        let grant = establishLoan(controller)

        guard let carried = LoopSettings(rawValue: try! PropertyListSerialization.propertyList(
                from: grant.therapySettingsRaw, options: [], format: nil) as! LoopSettings.RawValue) else {
            return XCTFail("grant's therapy settings did not decode")
        }
        XCTAssertEqual(carried.automaticDosingStrategy, .automaticBolus,
                       "the wrist runs the phone's strategy, automatic bolus included")
    }

    /// A loan never writes the phone's own dosing strategy.
    func testTheLoanDoesNotTouchThePhonesOwnSetting() {
        settings.automaticDosingStrategy = .automaticBolus
        let controller = makeController()
        establishLoan(controller)

        XCTAssertEqual(settings.automaticDosingStrategy, .automaticBolus,
                       "the phone's own strategy must survive the loan untouched")
    }

    /// A phone already on temps is unaffected — no override, nothing to log, same grant as before.
    func testTempBasalOnlyPhoneIsPassedThroughUnchanged() {
        settings.automaticDosingStrategy = .tempBasalOnly
        let controller = makeController()
        let grant = establishLoan(controller)

        guard let carried = LoopSettings(rawValue: try! PropertyListSerialization.propertyList(
                from: grant.therapySettingsRaw, options: [], format: nil) as! LoopSettings.RawValue) else {
            return XCTFail("grant's therapy settings did not decode")
        }
        XCTAssertEqual(carried.automaticDosingStrategy, .tempBasalOnly)
        XCTAssertEqual(settings.automaticDosingStrategy, .tempBasalOnly)
    }

}

// MARK: - A silent watch is asked, then taken from (control rows 10 and 14)

extension PodLoanPhoneControllerTests {

    /// One phone cycle, as `podLoanConsiderRefresh` runs it.
    private func tick(_ controller: PodLoanPhoneController) {
        controller.judgeOpenQuestion()
        controller.considerUnconfirmedTakeover()
        controller.considerOwedTakeBack()
        controller.considerStuckHandback()
        controller.considerHoldLapse()
        drainMainQueue()
    }

    /// A real-time test's next cycle, once the (shortened) answer wait has passed.
    private func cycleAfterTheAnswerWait(_ controller: PodLoanPhoneController) {
        spinMain(PodLoanPhoneController.answerWait + 0.1)
        controller.judgeOpenQuestion()
        drainMainQueue()
    }

    private func sentCount(_ kind: (LoanMessage) -> Bool) -> Int {
        lock.lock(); defer { lock.unlock() }
        return sent.filter(kind).count
    }

    private func statusQueries() -> Int { sentCount { if case .statusQuery = $0 { return true }; return false } }
    private func revokes() -> Int { sentCount { if case .revoke = $0 { return true }; return false } }

    /// The question the phone sent last.
    private func lastQuestion() -> UUID? {
        lock.lock(); defer { lock.unlock() }
        for message in sent.reversed() { if case .statusQuery(let query) = message { return query.id } }
        return nil
    }

    private func withShortAnswerWait(_ body: () throws -> Void) rethrows {
        PodLoanPhoneController.answerWait = 0.2
        defer { PodLoanPhoneController.answerWait = LoanControl.Wait.inBackground.seconds }
        try body()
    }

    /// The watch's report overdue with this phone beside the body: the phone asks at each cycle; once the
    /// silence has lasted `watchSilenceWarning` and nothing answers, it tells the looper, once, and keeps
    /// the loan. No timer: nothing happens between cycles.
    func testAnOverdueWatchIsAskedAndTheLooperToldOnceWhenItDoesNotAnswer() throws {
        withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            _ = establishLoan(controller)

            clock = clock.addingTimeInterval(.minutes(5))
            tick(controller)
            XCTAssertEqual(statusQueries(), 0, "inside a cycle: nothing")

            clock = clock.addingTimeInterval(.minutes(2))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1, "overdue: the watch is asked")

            spinMain(0.5)
            drainMainQueue()
            XCTAssertEqual(revokes(), 0, "no countdown: silence waits for the next cycle")

            clock = clock.addingTimeInterval(.minutes(5))
            tick(controller)
            spinMain(0.5)
            drainMainQueue()
            lock.lock(); var titles = urgentNotices; lock.unlock()
            XCTAssertFalse(titles.contains("Watch May Not Be Looping"), "12 minutes: a reading or two missed, nobody told")

            for _ in 0..<3 {
                clock = clock.addingTimeInterval(.minutes(5))
                tick(controller)
                spinMain(0.5)
                drainMainQueue()
            }
            lock.lock(); titles = urgentNotices; lock.unlock()
            XCTAssertEqual(titles.filter { $0 == "Watch May Not Be Looping" }.count, 1, "past 20 minutes: the looper is told")
            XCTAssertEqual(controller.state, .loaned, "the choice is the looper's: the loan stays")
            XCTAssertEqual(revokes(), 0)

            clock = clock.addingTimeInterval(.minutes(5))
            tick(controller)
            clock = clock.addingTimeInterval(.minutes(5))
            tick(controller)
            drainMainQueue()
            lock.lock(); titles = urgentNotices; lock.unlock()
            XCTAssertEqual(titles.filter { $0 == "Watch May Not Be Looping" }.count, 1, "once for the silent stretch")
            XCTAssertEqual(controller.state, .loaned)
        }
    }

    /// A watch that answers "I hold nothing" has let the pod go: the phone takes it at once.
    func testAnOverdueWatchThatHoldsNothingHasThePodTaken() throws {
        try withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            let grant = establishLoan(controller)

            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1)
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, holdsPod: false))
            waitUntil(timeout: 5, "taken back") { self.revokes() > 0 }
        }
    }

    /// Reports ride both channels, and the queued copy can arrive long after the other. A late copy of
    /// "I hold nothing", the answer to an earlier question, must not be taken for the answer to the
    /// question open now: the phone would take the pod from a watch that is looping it. Only the answer
    /// naming the open question settles it.
    func testALateAnswerToAnEarlierQuestionDoesNotSettleALaterOne() throws {
        try withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            let grant = establishLoan(controller)

            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            let earlier = try XCTUnwrap(lastQuestion())
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, answering: earlier))
            drainMainQueue()

            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            let later = try XCTUnwrap(lastQuestion())
            XCTAssertNotEqual(earlier, later)
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, holdsPod: false, answering: earlier))
            drainMainQueue()
            XCTAssertEqual(revokes(), 0, "the late copy answers nothing open now")
            XCTAssertEqual(controller.state, .loaned)

            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, holdsPod: false, answering: later))
            waitUntil(timeout: 5, "taken back on the answer to the open question") { self.revokes() > 0 }
        }
    }

    /// The watch's pump report rides its reports, records and offers, and queued copies can arrive out of
    /// order: an older one does not replace the newer one kept.
    func testAnOlderPumpReportDoesNotReplaceANewerOne() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        let newer = try XCTUnwrap(watchPumpState(hasPod: true, asOf: Date()))
        let older = try XCTUnwrap(watchPumpState(hasPod: false, asOf: Date().addingTimeInterval(-.minutes(5))))

        controller.handleIncoming(userInfo: try report(epoch: grant.epoch, pumpState: newer))
        controller.handleIncoming(userInfo: try report(epoch: grant.epoch, pumpState: older))
        drainMainQueue()
        XCTAssertEqual(controller.persisted.watchPumpState?.state, newer)
    }

    /// A question's silence belongs to the loan it asked about. The loan ends and another starts
    /// inside the wait: the verdict is dropped, and nothing is taken from the new loan.
    func testAQuestionsVerdictIsDroppedWhenTheLoanChanged() throws {
        PodLoanPhoneController.answerWait = 3
        defer { PodLoanPhoneController.answerWait = LoanControl.Wait.inBackground.seconds }
        let controller = makeController()
        let first = establishLoan(controller)

        // Real time throughout: the hand-back's pod verification compares real clocks.
        controller.holdRenewedAt = Date().addingTimeInterval(-.minutes(7))
        tick(controller)
        XCTAssertEqual(statusQueries(), 1, "overdue: the watch is asked")

        // The watch hands back inside the wait, and a new loan starts.
        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: first.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: true)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "settled") { !controller.isReclaimSettling }
        let second = establishLoan(controller)
        XCTAssertNotEqual(second.epoch, first.epoch)

        spinMain(3.5)
        controller.judgeOpenQuestion()
        drainMainQueue()
        XCTAssertEqual(revokes(), 0, "the old question's silence takes nothing from the new loan")
        XCTAssertEqual(controller.state, .loaned)
    }

    /// A change of the loan's state ends the open question, so the next loan can be asked at once.
    func testALoanChangeClearsTheOpenQuestion() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        controller.holdRenewedAt = Date().addingTimeInterval(-.minutes(7))
        tick(controller)
        XCTAssertEqual(statusQueries(), 1)
        XCTAssertNotNil(controller.watchAskedAt, "a question is open")

        let ackSent = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(HandbackOffer(
            epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
            events: [], tombstones: [], recovered: false, released: true)).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        XCTAssertNil(controller.watchAskedAt, "the hand-back ended it")
    }

    /// An answer inside the wait keeps the loan where it is.
    func testAnOverdueWatchThatAnswersKeepsThePod() throws {
        try withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            let grant = establishLoan(controller)

            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1)
            controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
                epoch: grant.epoch, lastDirectGlucoseAge: 60, lastEventSeq: 1,
                podFault: nil, holdsPod: true, knowsGrant: true)).transportDictionary())
            drainMainQueue()
            spinMain(0.5)
            drainMainQueue()
            XCTAssertEqual(controller.state, .loaned, "the watch answered: the pod stays with it")
            XCTAssertEqual(revokes(), 0)
        }
    }

    /// A loan the watch ANNOUNCED (a seized pod) is anchored at this phone's own last pod read, and a
    /// silent one is asked, and the looper told, like any other.
    func testALoanTheWatchAnnouncedIsAnchoredHereAndTheLooperToldWhenSilent() throws {
        try withShortAnswerWait {
            _ = seizeCredentialOutstanding()
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            MockPumpManager.testOdometer = 20.0
            controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
                epoch: 5, lastDirectGlucoseAge: 60, lastEventSeq: 2,
                podFault: nil, holdsPod: true)).transportDictionary())
            waitUntil(timeout: 5, "standing aside on the watch's word") { controller.yieldingToInferredLoan }
            drainMainQueue()
            XCTAssertEqual(controller.ledgerLast?.units, 20.0, "anchored at this phone's own last pod read")

            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1, "silent: asked")
            for _ in 0..<4 {
                clock = clock.addingTimeInterval(.minutes(5))
                tick(controller)
                spinMain(0.5)
                drainMainQueue()
            }
            lock.lock(); let titles = urgentNotices; lock.unlock()
            XCTAssertTrue(titles.contains("Watch May Not Be Looping"), "past 20 minutes: the looper is told")
            XCTAssertEqual(revokes(), 0)
            XCTAssertTrue(controller.yieldingToInferredLoan, "still standing aside until the looper taps")
        }
    }

    /// The core use: the phone is left at home. It hears nothing from the watch for the same reason it
    /// cannot reach the pod, so it asks nothing; home again, it asks.
    func testAPhoneAwayFromTheBodyAsksNothing() throws {
        withShortAnswerWait {
            var lastReading = Date()
            let controller = makeController(latestGlucose: { lastReading },
                                            now: { [weak self] in self?.clock ?? Date() })
            _ = establishLoan(controller)
            lastReading = clock                                   // the last reading before leaving

            clock = clock.addingTimeInterval(.minutes(40))        // out for a run; the app happens to wake
            tick(controller)
            XCTAssertEqual(statusQueries(), 0, "no sensor, no pod, nobody here to ask about")

            lastReading = clock                                   // home again: the phone reads the sensor
            tick(controller)
            XCTAssertEqual(statusQueries(), 1, "now the watch is asked")
        }
    }

    /// A reading that shows another device's insulin asks the watch whether it holds the pod.
    func testAReadingShowingAnotherDevicesInsulinAsksTheWatch() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(5)))
        readPod(controller, units: 11.0, at: back)
        waitUntil(timeout: 5, "asked") { self.statusQueries() == 1 }
    }

    private func report(epoch: Int, holdsPod: Bool = true, podReachable: Bool? = nil, loanStartedAt: Date? = nil,
                        pumpState: Data? = nil, answering: UUID? = nil) throws -> [String: Any] {
        try LoanMessage.statusReport(StatusReport(epoch: epoch, lastDirectGlucoseAge: 60, lastEventSeq: 1,
                                                  podFault: nil, holdsPod: holdsPod, knowsGrant: true,
                                                  podReachable: podReachable, loanStartedAt: loanStartedAt,
                                                  pumpState: pumpState, answering: answering)).transportDictionary()
    }

    /// The watch's report of its pump: with the pod (a delivered total), or after it was deactivated there.
    private func watchPumpState(hasPod: Bool, asOf: Date = Date()) -> Data? {
        let report = DeviceStateReport(managerIdentifier: "MockPumpManager", asOf: asOf,
                                       state: hasPod ? ["deliveredUnits": 10.0] : [:])
        return try? PropertyListSerialization.data(fromPropertyList: report.rawValue, format: .binary, options: 0)
    }

    // MARK: - The watch's report of its pump, taken on at the return to the pod (rows 26 and 27)

    /// Row 26: the watch deactivated the pod and handed back. The phone's pump takes on the watch's
    /// report, has no pod after it, and the phone does not reconnect, opens no settle window, and checks
    /// the insulin on the watch's last reading.
    func testAPodDeactivatedOnTheWatchIsForgottenAtTheHandBack() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 10),
                                  events: [], tombstones: [], recovered: false, released: true,
                                  pumpState: watchPumpState(hasPod: false))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "told") { self.urgentNotices.contains("MockPumpManager Deactivated on the Watch") }

        XCTAssertEqual(MockPumpManager.testSyncCount, 1)
        XCTAssertTrue(MockPumpManager.testConnectionReleased, "the phone does not reach for a pod that is gone")
        XCTAssertNil(controller.reclaimProgress, "no settle window: there is no pod to reach")
        XCTAssertNotNil(diagMatching("hand-back check on the watch's last reading"))
        XCTAssertNil(controller.persisted.watchPumpState, "used once")
    }

    /// A hand-back of a working pod: the phone's pump takes on the watch's report, then the phone takes
    /// the pod and reads it as before.
    func testTheWatchsReportIsTakenOnBeforeThePodIsTakenBack() throws {
        let controller = makeController()
        let grant = establishLoan(controller)

        let ackSent = expectSend()
        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil,
                                  odometer: LoanOdometerSnapshot(deliveredAtStart: 10, deliveredLatest: 10),
                                  events: [], tombstones: [], recovered: false, released: true,
                                  pumpState: watchPumpState(hasPod: true))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        wait(for: [ackSent], timeout: 5)
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "taken") { !MockPumpManager.testConnectionReleased }

        XCTAssertEqual(MockPumpManager.testSyncCount, 1)
        XCTAssertFalse(urgentNotices.contains("MockPumpManager Deactivated on the Watch"))
        XCTAssertNil(controller.persisted.watchPumpState, "used once")
    }

    /// Row 27: the phone was away when the watch deactivated the pod. The report that reaches it later
    /// ends nothing by itself: it is kept, and a take-back then finds no pod to reach for.
    func testAReportWithNoPodIsKeptAndATakeBackDoesNotReachForThePod() throws {
        PodLoanPhoneController.takeBackLinkLimit = 60
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false

        controller.handleIncoming(userInfo: try report(epoch: grant.epoch, pumpState: watchPumpState(hasPod: false)))
        drainMainQueue()
        XCTAssertEqual(controller.state, .loaned, "a report moves nothing")
        XCTAssertEqual(revokeCount(), 0)
        XCTAssertNotNil(controller.persisted.watchPumpState)

        controller.reclaimNow()
        waitForState(controller, .owner)

        XCTAssertEqual(MockPumpManager.testSyncCount, 1)
        XCTAssertEqual(revokeCount(), 1, "the watch is told to stop")
        XCTAssertFalse(notices.contains("Couldn't Reach MockPumpManager"))
        XCTAssertTrue(urgentNotices.contains("MockPumpManager Deactivated on the Watch"))
    }

    /// The watch's final offer, queued while the phone was away, can land after the phone took the loan
    /// back. Its report must not be kept: the next pod paired here would be forgotten at its own loan's
    /// End (rig, 2026-11-02).
    func testAQueuedOfferAfterTheTakeBackLeavesNoReportForTheNextPod() throws {
        PodLoanPhoneController.takeBackLinkLimit = 60
        let controller = makeController()
        let grant = establishLoan(controller)
        connectionReady = false
        controller.handleIncoming(userInfo: try report(epoch: grant.epoch, pumpState: watchPumpState(hasPod: false)))
        controller.reclaimNow()
        waitForState(controller, .owner)

        let late = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                 events: [], tombstones: [], recovered: false, released: true,
                                 pumpState: watchPumpState(hasPod: false))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(late).transportDictionary())
        drainMainQueue()

        XCTAssertNil(controller.persisted.watchPumpState, "no report is left for the next pod")
    }

    /// A pod paired on this phone since is not the watch's to speak for: only a released pump takes a report on.
    func testAReportForAPodThisPhoneNoLongerLendsIsNotTakenOn() throws {
        let controller = makeController()
        let grant = establishLoan(controller)
        MockPumpManager.testConnectionReleased = false

        let offer = HandbackOffer(epoch: grant.epoch, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                                  events: [], tombstones: [], recovered: false, released: true,
                                  pumpState: watchPumpState(hasPod: false))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(offer).transportDictionary())
        waitForState(controller, .owner)
        drainMainQueue()

        XCTAssertEqual(MockPumpManager.testSyncCount, 0)
        XCTAssertFalse(urgentNotices.contains("MockPumpManager Deactivated on the Watch"))
    }

    /// A watch that answers it holds the loan but cannot reach the pod is answered like silence:
    /// the looper is told, and the take-back is a tap (control document, row 14).
    func testAWatchThatCannotReachThePodIsReportedToTheLooper() throws {
        try withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            let grant = establishLoan(controller)
            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1)
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, podReachable: false))
            drainMainQueue()
            spinMain(0.5)
            drainMainQueue()
            lock.lock(); var titles = urgentNotices; lock.unlock()
            XCTAssertFalse(titles.contains("Watch May Not Be Looping"), "7 minutes: nobody told yet")

            // Its report moved the clock of the silence; 20 minutes on, the question again, the same answer.
            clock = clock.addingTimeInterval(.minutes(21))
            tick(controller)
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, podReachable: false))
            drainMainQueue()
            spinMain(0.5)
            drainMainQueue()
            lock.lock(); titles = urgentNotices; lock.unlock()
            XCTAssertTrue(titles.contains("Watch May Not Be Looping"), "answered like silence: the looper is told")
            XCTAssertEqual(revokes(), 0, "the take-back is the looper's tap")
            XCTAssertNil(controller.persisted.tookOverOnSilenceAt)
        }
    }

    /// A watch that let the pod go (a hand-back whose final offer went unacknowledged) answers that it
    /// holds nothing: the phone takes the pod (control document, transfer H).
    func testAWatchThatHoldsNothingIsTakenFrom() throws {
        try withShortAnswerWait {
            let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
            let grant = establishLoan(controller)
            clock = clock.addingTimeInterval(.minutes(7))
            tick(controller)
            XCTAssertEqual(statusQueries(), 1)
            controller.handleIncoming(userInfo: try report(epoch: grant.epoch, holdsPod: false))
            drainMainQueue()
            waitUntil(timeout: 5, "taken back") { self.revokes() > 0 }
        }
    }

    /// A watch back from off claiming a loan that started before this phone took over on silence is
    /// refused; one started after is a fresh Start and the phone stands aside (control document, row 19).
    func testARevivedClaimOlderThanTheTakeoverIsRefusedAndANewerOneHonoured() throws {
        _ = seizeCredentialOutstanding()
        let tookOver = Date().addingTimeInterval(-.minutes(10))
        saveState { $0.tookOverOnSilenceAt = tookOver }
        let controller = makeController()

        controller.handleIncoming(userInfo: try report(epoch: 40, loanStartedAt: tookOver.addingTimeInterval(-.minutes(20))))
        drainMainQueue()
        XCTAssertEqual(revokes(), 1, "the revived claim gets the stop")
        XCTAssertFalse(controller.yieldingToInferredLoan, "and the phone keeps the pod")

        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: 40, events: [], tombstones: [], sentAt: Date())).transportDictionary())
        drainMainQueue()
        XCTAssertFalse(controller.yieldingToInferredLoan, "its records do not make the phone stand aside either")

        controller.handleIncoming(userInfo: try report(epoch: 41, loanStartedAt: tookOver.addingTimeInterval(.minutes(5))))
        waitUntil(timeout: 5, "a fresh Start honoured") { controller.yieldingToInferredLoan }
    }

    /// Records from a loan begun before this phone took over on silence, arriving before the watch's
    /// own report (they were queued while the phone was away), get the stop; the phone keeps the pod
    /// (control document, row 19). Seen in the Simulator run of T19, 2026-10-19.
    func testRecordsOfALoanOlderThanTheTakeoverArrivingFirstAreRefused() throws {
        _ = seizeCredentialOutstanding()
        let tookOver = Date().addingTimeInterval(-.minutes(1))
        saveState { $0.tookOverOnSilenceAt = tookOver }
        let controller = makeController()

        // The first to land can be empty: its send time bounds the loan's start.
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: 40, events: [], tombstones: [], sentAt: tookOver.addingTimeInterval(-.minutes(9)))).transportDictionary())
        drainMainQueue()
        XCTAssertEqual(revokes(), 1, "the revived loan's records get the stop")
        XCTAssertFalse(controller.yieldingToInferredLoan, "and the phone keeps the pod")
    }

    /// As above, with records and no send time: the first record bounds the loan's start.
    func testRecordsWithoutASendTimeOfALoanOlderThanTheTakeoverAreRefused() throws {
        _ = seizeCredentialOutstanding()
        let tookOver = Date().addingTimeInterval(-.minutes(1))
        saveState { $0.tookOverOnSilenceAt = tookOver }
        let controller = makeController()

        let bolus = makeEvent(seq: 1, units: 0.5, at: tookOver.addingTimeInterval(-.minutes(10)))
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: 40, events: [bolus], tombstones: [], sentAt: nil)).transportDictionary())
        drainMainQueue()
        XCTAssertEqual(revokes(), 1, "the revived loan's records get the stop")
        XCTAssertFalse(controller.yieldingToInferredLoan, "and the phone keeps the pod")
    }

    /// A grant the watch never confirms: no countdown and no question; the first cycle past the lease
    /// takes the pod back, with one notice (control document, transfer G).
    func testAnUnconfirmedGrantIsTakenBackAtTheFirstCycleAfterTheLease() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitForState(controller, .grantOffered)
        waitUntil(timeout: 5, "the grant has left") { if case .grant? = self.lastSent() { return true }; return false }

        clock = clock.addingTimeInterval(LoanControl.takeoverLease - 5)
        tick(controller)
        XCTAssertEqual(controller.state, .grantOffered, "inside the lease the watch may still take the pod")

        clock = clock.addingTimeInterval(10)
        tick(controller)
        waitForState(controller, .owner)
        XCTAssertEqual(statusQueries(), 0, "nothing asked: the watch refuses a grant past its lease")
        // The state changes first, then the notice goes out.
        waitUntil(timeout: 5, "the notice") { self.lock.lock(); defer { self.lock.unlock() }; return self.notices.contains("Sport Mode Didn't Start") }
    }

    /// The takeover's confirmation acts when it arrives; a later cycle past the lease takes nothing.
    func testAConfirmedGrantIsNotTakenBackAfterTheLease() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        _ = establishLoan(controller)
        XCTAssertEqual(controller.state, .loaned)
        clock = clock.addingTimeInterval(LoanControl.takeoverLease + 60)
        tick(controller)
        XCTAssertEqual(controller.state, .loaned)
        XCTAssertEqual(revokes(), 0)
    }

    /// An audit consumes its anchors.
    func testAnAuditConsumesItsAnchors() throws {
        let controller = makeController()
        _ = establishLoan(controller)
        XCTAssertNotNil(controller.ledgerLast, "a live loan has its window's start")

        MockPumpManager.testOdometer = 10.0
        controller.forceReclaimToOwner(reason: "test: the loan is over")
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "verdict") { self.diagMatching("take-back check:") != nil }
        drainMainQueue()

        XCTAssertEqual(controller.ledgerLast?.units, 10.0, "the return's reading starts the next window")
        XCTAssertNil(controller.loanStartedAt)
    }

    /// Records from a closed session are answered with the revoke again.
    func testRecordsFromAClosedSessionAreAnsweredWithTheRevoke() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        let grant = establishLoan(controller)
        MockPumpManager.testOdometer = 10.0
        controller.forceReclaimToOwner(reason: "test: pod tile, watch powered off")
        waitForState(controller, .owner)
        drainMainQueue()
        func revokes() -> Int {
            lock.lock(); defer { lock.unlock() }
            return sent.filter { if case .revoke(let r) = $0 { return r.epoch == grant.epoch }; return false }.count
        }
        let before = revokes()

        let batch = try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [])).transportDictionary()
        controller.handleIncoming(userInfo: batch)
        controller.handleIncoming(userInfo: batch)   // the watch sends two per cycle
        drainMainQueue()
        XCTAssertEqual(revokes(), before + 1, "one revoke per cycle's worth of records, not one per batch")

        clock = clock.addingTimeInterval(.minutes(5))
        controller.handleIncoming(userInfo: batch)
        drainMainQueue()
        XCTAssertEqual(revokes(), before + 2, "and again at the next cycle, for as long as the watch keeps reporting")
        XCTAssertEqual(controller.state, .owner, "the phone keeps the pod throughout")
    }

    /// A watch that reports holding the pod on a loan the phone has ended is told again to stop.
    func testAHoldsPodReportFromAClosedSessionIsAnsweredWithTheRevoke() throws {
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        let grant = establishLoan(controller)
        controller.reclaimNow()
        waitForState(controller, .owner)
        drainMainQueue()
        func revokes() -> Int {
            lock.lock(); defer { lock.unlock() }
            return sent.filter { if case .revoke(let r) = $0 { return r.epoch == grant.epoch }; return false }.count
        }
        XCTAssertEqual(revokes(), 1, "the take-back's own")

        let report = try LoanMessage.statusReport(StatusReport(
            epoch: grant.epoch, lastDirectGlucoseAge: 30, lastEventSeq: 1,
            podFault: nil, holdsPod: true)).transportDictionary()
        controller.handleIncoming(userInfo: report)
        drainMainQueue()
        XCTAssertEqual(revokes(), 2, "the watch never heard the first one")
        XCTAssertEqual(controller.state, .owner, "the phone keeps the pod")

        let idle = try LoanMessage.statusReport(StatusReport(
            epoch: grant.epoch, lastDirectGlucoseAge: 30, lastEventSeq: 1,
            podFault: nil, holdsPod: false)).transportDictionary()
        clock = clock.addingTimeInterval(.minutes(5))
        controller.handleIncoming(userInfo: idle)
        drainMainQueue()
        XCTAssertEqual(revokes(), 2, "a watch that no longer holds the pod is left alone")
    }

    /// The standing copy refreshes on a bolus or carb, collapses bursts, and loses nothing.
    func testTheStandingCopyFollowsTheBook() {
        saveState { $0.watchUsesSportMode = true }
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        func copies() -> Int {
            lock.lock(); defer { lock.unlock() }
            return sent.filter { if case .dormantGrant = $0 { return true }; return false }.count
        }
        controller.considerDormantRefresh()
        waitUntil(timeout: 5, "first copy") { copies() == 1 }

        clock = clock.addingTimeInterval(.minutes(2))          // far inside the 30-minute floor
        controller.considerDormantRefresh()
        drainMainQueue()
        spinMain(0.3)
        XCTAssertEqual(copies(), 1, "nothing changed — the periodic floor still holds")

        for _ in 0..<5 { controller.considerDormantRefresh(bookChanged: true) }   // carbs, then the bolus, in a burst
        waitUntil(timeout: 5, "the book changed") { copies() == 2 }
        spinMain(0.4)
        XCTAssertEqual(copies(), 2, "one burst, one copy")
    }

    /// The copy starts a loan on the phone's pod: with no pod, none is sent.
    func testNoStandingCopyGoesOutWithoutAPod() {
        saveState { $0.watchUsesSportMode = true }
        MockPumpManager.testHasDevice = false
        let controller = makeController()
        controller.considerDormantRefresh()
        drainMainQueue()
        spinMain(0.3)
        lock.lock(); let copies = sent.filter { if case .dormantGrant = $0 { return true }; return false }.count; lock.unlock()
        XCTAssertEqual(copies, 0)
    }

    /// A glucose alert change reaches the standing copy at once, like a therapy change: neither
    /// the 30-minute periodic floor nor the book's short floor holds it.
    func testAGlucoseAlertChangeRefreshesTheStandingCopyAtOnce() {
        saveState { $0.watchUsesSportMode = true }
        let controller = makeController(now: { [weak self] in self?.clock ?? Date() })
        func copies() -> Int {
            lock.lock(); defer { lock.unlock() }
            return sent.filter { if case .dormantGrant = $0 { return true }; return false }.count
        }
        var alerts = GlucoseAlertSettings(profiles: [.makePrimary()], activeProfileID: UUID(),
                                          cgmProvidesOwnAlerts: false, loopAlertsOverrideForOwnAlertingCGM: false)
        alerts.activeProfileID = alerts.profiles[0].id
        controller.noteGlucoseAlertSettings(alerts)
        waitUntil(timeout: 5, "first copy") { copies() == 1 }

        controller.noteGlucoseAlertSettings(alerts)
        controller.considerDormantRefresh()
        drainMainQueue()
        spinMain(0.3)
        XCTAssertEqual(copies(), 1, "the same settings again: nothing to send")

        alerts.profiles[0].configuration.lowThresholdMgDL = 80   // seconds after the last copy
        controller.noteGlucoseAlertSettings(alerts)
        waitUntil(timeout: 5, "the low threshold changed") { copies() == 2 }

        controller.considerDormantRefresh(bookChanged: true)      // a bolus right after: the book's floor holds
        drainMainQueue()
        spinMain(0.3)
        XCTAssertEqual(copies(), 2, "a book change inside its floor waits for the trailing refresh")
    }

}

extension PodLoanPhoneController {
    /// The tests' view of the reclaim's settle window.
    var isReclaimSettling: Bool {
        guard state == .owner, let started = reclaimStartedAt else { return false }
        if deps.now().timeIntervalSince(started) >= Self.reclaimSettleTimeout { return false }
        return reclaimVerifiedAt == nil
    }
}

// MARK: - Back with the pod after a gap
// The forced take-back's check, run when the phone reads the pod again after a gap, on a phone a
// watch could have started Sport Mode without.
extension PodLoanPhoneControllerTests {

    /// Reads the pod at `at`, then waits for the check to have run.
    private func readPod(_ controller: PodLoanPhoneController, units: Double, at: Date) {
        MockPumpManager.testOdometer = units
        MockPumpManager.testOdometerAt = at
        controller.checkOwnPumpTotal()
        waitUntil(timeout: 5, "reading kept") { controller.ledgerLast?.at == at }
    }

    /// Row 28, silence: the pod shows the watch ran it and the watch does not answer. Silence never moves
    /// the pod: the phone stays off it, shows the loan as probable, and tells the looper at once. The
    /// watch's word, when it comes, turns the banner to its usual words.
    func testAnotherControllerAndASilentWatchStandAsideAndTellAtOnce() throws {
        try withShortAnswerWait {
            _ = seizeCredentialOutstanding()
            let controller = makeController()
            MockPumpManager.testOtherControllerAt = Date()

            controller.considerOtherController()
            waitUntil(timeout: 5, "the watch is asked") { self.statusQueries() == 1 }
            XCTAssertFalse(controller.yieldingToInferredLoan, "nothing moves before the answer is due")

            cycleAfterTheAnswerWait(controller)
            XCTAssertTrue(controller.yieldingToInferredLoan, "silence: the phone stands aside")
            XCTAssertTrue(controller.isWatchUnheardForUI, "the banner says the loan is probable")
            XCTAssertTrue(controller.isPodLoanedOutForUI)
            XCTAssertTrue(controller.holdsAutomaticDosing, "the phone does not dose")
            XCTAssertNotNil(MockPumpManager.testOtherControllerAt, "the phone did not take control again")
            lock.lock(); let titles = urgentNotices; lock.unlock()
            XCTAssertEqual(titles.filter { $0 == "Watch Probably Looping" }.count, 1, "told at once")

            // The 20-minute notice stays quiet for the silent stretch this notice covered.
            controller.carryOut(.tell(.watchMayNotBeLooping), why: "test: still silent")
            lock.lock(); let after = urgentNotices; lock.unlock()
            XCTAssertFalse(after.contains("Watch May Not Be Looping"))

            controller.handleIncoming(userInfo: try LoanMessage.statusReport(StatusReport(
                epoch: 5, lastDirectGlucoseAge: nil, lastEventSeq: 0, podFault: nil, holdsPod: true, knowsGrant: false)).transportDictionary())
            waitUntil(timeout: 5, "the watch's word") { !controller.isWatchUnheardForUI }
            XCTAssertTrue(controller.yieldingToInferredLoan, "still standing aside, now for a loan the watch claims")
        }
    }

    /// Row 28 then Take Back: the phone never heard the watch's loan number, so its stop may not name it.
    /// The take-back keeps the time, and a revived claim to a loan started before it is refused (row 19).
    func testTakingBackALoanOnlyThePodShowedKeepsTheTakeoverTime() throws {
        try withShortAnswerWait {
            _ = seizeCredentialOutstanding()
            let controller = makeController()
            MockPumpManager.testOtherControllerAt = Date()
            controller.considerOtherController()
            waitUntil(timeout: 5, "the watch is asked") { self.statusQueries() == 1 }
            cycleAfterTheAnswerWait(controller)
            XCTAssertTrue(controller.yieldingToInferredLoan)
            XCTAssertNil(controller.persisted.tookOverOnSilenceAt, "standing aside is not a takeover")

            controller.takeBackTapped()
            drainMainQueue()
            XCTAssertNotNil(controller.persisted.tookOverOnSilenceAt, "the take-back's time is kept for row 19")
            let claim = LoanControl.Claim(loan: .newer, startedAt: Date().addingTimeInterval(-.minutes(30)), refusedBefore: false)
            XCTAssertEqual(LoanControl.decide(LoanControl.Situation(device: .phone, trigger: .watchClaims(claim), phoneRole: .holdsPod,
                                                                    tookOverOnSilenceAt: controller.persisted.tookOverOnSilenceAt,
                                                                    sensorFresh: true, offlineCopyOut: true)),
                           .sendStop, "a loan started before the take-back is a revived claim")
        }
    }

    /// Row 28, the watch says it holds nothing: nobody is looping, so the phone takes the pod again and
    /// doses nothing until it has read the pod and counted the insulin, since its last reading may still
    /// count as fresh.
    func testTakingThePodAgainAfterAnotherControllerHoldsDosingUntilThePodIsCounted() throws {
        let controller = makeController()
        readPod(controller, units: 10, at: Date().addingTimeInterval(-120))
        MockPumpManager.testOtherControllerAt = Date()
        MockPumpManager.testOdometer = 10.5
        MockPumpManager.testOdometerAt = Date()

        controller.carryOut(.keepPodOnSilence, why: "test: the watch holds nothing")
        XCTAssertTrue(controller.holdsAutomaticDosing, "no dose before the pod is read and counted")
        XCTAssertNil(MockPumpManager.testOtherControllerAt, "the take lifted the driver's stop")

        waitUntil(timeout: 5, "the pod read and its insulin counted") { !controller.readingAfterTake }
        XCTAssertEqual(controller.ledgerLast?.units, 10.5, "the reading after the take was counted")
    }

    /// An estimate as the ledger keeps it, over the half hour before it was booked.
    private func estimate(sync: String, units: Double, bookedAt: Date = Date(), deleteFailed: Bool = false) -> PodLoanPhoneState.Ledger.Booking {
        .init(sync: sync, units: units, bookedAt: bookedAt,
              window: DateInterval(start: bookedAt.addingTimeInterval(-.minutes(30)), end: bookedAt), deleteFailed: deleteFailed)
    }

    func testBackWithThePodAfterAGapBooksWhatTheRecordsCannotExplain() throws {
        try withShortAnswerWait { try backWithThePodAfterAGapBooksWhatTheRecordsCannotExplain() }
    }

    private func backWithThePodAfterAGapBooksWhatTheRecordsCannotExplain() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)   // the schedule explains 0.5 U of the 2.0

        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        lock.lock(); let booked = bookedGapDoses; let titles = urgentNotices; let bodies = urgentNoticeBodies; lock.unlock()
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 1.5, accuracy: 0.05)
        XCTAssertTrue(booked.first?.syncIdentifier?.hasPrefix("LOAN-AUDIT-GAP-e") ?? false)
        XCTAssertTrue(titles.contains("Insulin Estimated After Sport Mode"))
        XCTAssertTrue(bodies.contains { $0.contains("probably from Sport Mode started on the watch") })
        waitUntil(timeout: 5, "the watch is asked") { self.statusQueries() == 1 }
        cycleAfterTheAnswerWait(controller)
        waitUntil(timeout: 5, "no answer from the watch: looping continues") { !controller.holdsAutomaticDosing }
    }

    /// Past insulin's action time an estimate leaves the ledger when the next one is booked; its dose stays.
    func testAnAgedEstimateLeavesTheLedgerWhenTheNextIsBooked() throws {
        _ = seizeCredentialOutstanding()
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e3-1", units: 0.34, bookedAt: Date().addingTimeInterval(-.hours(9)))] }
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)

        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        lock.lock(); let booked = bookedGapDoses; let deleted = deletedGapSyncs; lock.unlock()
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 1.5, accuracy: 0.05)
        waitUntil(timeout: 5, "one standing") { controller.persisted.ledger.bookings.count == 1 }
        XCTAssertNotEqual(controller.persisted.ledger.bookings.first?.sync, "LOAN-AUDIT-GAP-e3-1")
        XCTAssertTrue(deleted.isEmpty, "the aged dose stays in the books")
    }

    /// Two gaps, two estimates: each is retired by its own window's records.
    func testASecondEstimateStandsBesideTheFirst() throws {
        _ = seizeCredentialOutstanding()
        saveState { $0.ledger.bookings = [self.estimate(sync: "LOAN-AUDIT-GAP-e3-1", units: 0.34, bookedAt: Date().addingTimeInterval(-.hours(1)))] }
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)

        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        waitUntil(timeout: 5, "two standing") { controller.persisted.ledger.bookings.count == 2 }
    }

    /// A booked estimate stands for insulin given before it, so the next reading does not count it.
    func testABookedEstimateIsNotCountedInTheNextReadingsWindow() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        let estimate = DoseEntry(type: .bolus, startDate: back.addingTimeInterval(-.minutes(11)), endDate: back.addingTimeInterval(-.minutes(11)),
                                 value: 2.0, unit: .units, doseId: nil, deliveredUnits: 2.0, syncIdentifier: "LOAN-AUDIT-GAP-e3-7", manuallyEntered: true)
        lock.lock(); phoneDoseHistory = [estimate]; lock.unlock()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(12)))
        readPod(controller, units: 10.2, at: back)   // the schedule explains the 0.2 U

        drainMainQueue()
        spinMain(0.3)
        drainMainQueue()
        lock.lock(); let titles = urgentNotices; let booked = bookedGapDoses; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "clean")
        XCTAssertFalse(titles.contains("Insulin On Board May Be Overstated"))
    }

    /// After a take-back the next reading starts from the return's reading, so the loan's insulin,
    /// already judged and booked by the take-back, is not counted a second time.
    func testAfterATakeBackTheNextReadingStartsFromTheReturn() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let grant = establishLoan(controller)   // the takeover reading is 10
        MockPumpManager.testOdometer = 12.5     // 2.5 U the records cannot explain
        controller.forceReclaimToOwner(reason: "test: watch dead")
        waitForState(controller, .owner)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        waitUntil(timeout: 5, "dosing resumed") { !controller.holdsAutomaticDosing }
        XCTAssertEqual(controller.ledgerLast?.units, 12.5, "the return's reading")

        // The next own reading, a long gap later: only what the pod delivered since the return.
        readPod(controller, units: 12.6, at: Date().addingTimeInterval(.minutes(15)))
        drainMainQueue()
        spinMain(0.3)
        drainMainQueue()
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertEqual(booked.count, 1, "the take-back's estimate, and nothing for the same insulin again (epoch \(grant.epoch))")
    }

    func testNoCheckOnAPhoneNotSetUpForSportModeAwayFromIt() throws {
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)
        drainMainQueue()
        spinMain(0.3)
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertTrue(booked.isEmpty)
    }

    /// A short loan started away from the phone is caught at the next reading, however close: a gap is
    /// not required.
    func testAShortWindowIsCheckedToo() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(5)))
        readPod(controller, units: 11.0, at: back)   // the schedule explains about 0.08 U of the 1.0
        waitUntil(timeout: 5, "booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
        lock.lock(); let booked = bookedGapDoses; lock.unlock()
        XCTAssertEqual(booked.first?.deliveredUnits ?? 0, 0.92, accuracy: 0.05)
    }

    /// The phone's ordinary readings, a few minutes apart and explained by the schedule, book nothing.
    func testOrdinaryReadingsBookNothing() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(10)))
        readPod(controller, units: 10.1, at: back.addingTimeInterval(-.minutes(5)))
        readPod(controller, units: 10.15, at: back)
        drainMainQueue()
        spinMain(0.3)
        drainMainQueue()
        lock.lock(); let booked = bookedGapDoses; let titles = urgentNotices; lock.unlock()
        XCTAssertTrue(booked.isEmpty)
        XCTAssertTrue(titles.isEmpty)
    }

    /// A pump replaced by one whose total is higher: the difference is not insulin this phone's records
    /// missed, so nothing is booked, and the new pump is checked from its first reading on.
    func testANewPumpWithAHigherTotalBooksNothing() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 0.55, at: back.addingTimeInterval(-.minutes(6)))
        controller.pumpWasRemoved()
        XCTAssertNil(controller.ledgerLast)
        readPod(controller, units: 3.39, at: back.addingTimeInterval(-.minutes(5)))
        drainMainQueue()
        spinMain(0.3)
        drainMainQueue()
        lock.lock(); let booked = bookedGapDoses; let titles = urgentNotices; lock.unlock()
        XCTAssertTrue(booked.isEmpty, "the two pumps' totals are not compared")
        XCTAssertTrue(titles.isEmpty)
        XCTAssertEqual(controller.ledgerLast?.units, 3.39, "the new pump's window opens")

        readPod(controller, units: 4.39, at: back)   // the schedule explains about 0.08 U of the 1.0
        waitUntil(timeout: 5, "booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }
    }

    /// The pump goes while a take-back's check still waits for the watch: nothing is left to check against,
    /// so the check ends and nothing is booked from the next pump's total.
    func testRemovingThePumpEndsACheckStillOwed() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        _ = establishLoan(controller)
        controller.pendingHandbackAudit = .init(epoch: controller.epoch, deliveredAtStart: 10,
                                                windowStart: Date().addingTimeInterval(-.minutes(30)), expected: nil,
                                                loanMinutes: 30, watchLatest: nil, flavor: .forceReclaim)
        controller.pumpWasRemoved()
        XCTAssertNil(controller.pendingHandbackAudit)
        XCTAssertNil(controller.persisted.pendingForceAudit)
        XCTAssertNil(controller.ledgerLast)
    }

    /// The pump's report completes only once the reading's verdict is in the store, so the cycle the
    /// report feeds sees the estimate.
    func testTheReportCompletesOnlyOnceTheEstimateIsInTheStore() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        MockPumpManager.testOdometer = 12.0
        MockPumpManager.testOdometerAt = back
        let completed = expectation(description: "report completed")
        var bookedWhenCompleted = 0
        controller.checkOwnPumpTotal {
            self.lock.lock(); bookedWhenCompleted = self.bookedGapDoses.count; self.lock.unlock()
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(bookedWhenCompleted, 1, "the estimate was in the store before the report completed")
    }

    func testTheWatchStartedLoansRecordsRetireTheGapBooking() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        // The watch comes back with the records of the loan it started alone.
        let realTail = tempEvent(seq: 1, rate: 4.0, start: back.addingTimeInterval(-.minutes(30)), durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: back, finalStatus: nil, odometer: nil,
                          events: [realTail], tombstones: [], recovered: true, released: true,
                          seizeToken: token)).transportDictionary())

        waitUntil(timeout: 5, "gap retired") { self.lock.lock(); defer { self.lock.unlock() }; return !self.deletedGapSyncs.isEmpty }
        lock.lock(); let deleted = deletedGapSyncs; lock.unlock()
        XCTAssertTrue(deleted.first?.hasPrefix("LOAN-AUDIT-GAP-e") ?? false)
    }

    func testAGapBookingStandsAgainstRecordsOutsideTheGap() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        readPod(controller, units: 12.0, at: back)
        waitUntil(timeout: 5, "gap booked") { self.lock.lock(); defer { self.lock.unlock() }; return !self.bookedGapDoses.isEmpty }

        // A later loan whose insulin was all given after the gap.
        let later = tempEvent(seq: 1, rate: 2.0, start: back.addingTimeInterval(.minutes(60)), durationMinutes: 30)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: back.addingTimeInterval(.minutes(90)), finalStatus: nil, odometer: nil,
                          events: [later], tombstones: [], recovered: true, released: true,
                          seizeToken: token)).transportDictionary())

        waitUntil(timeout: 5, "the estimate stands") { self.diagMatching("estimate stands: these records") != nil }
        lock.lock(); let deleted = deletedGapSyncs; lock.unlock()
        XCTAssertTrue(deleted.isEmpty)
    }

    /// The phone dosed while it held the pod (the watch was off), then adopted the watch's loan: the
    /// audit starts from the phone's last reading, so its own doses are not taken for the watch's.
    func testAnAdoptedLoansAuditStartsFromThePhonesLastReading() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let lastRead = Date().addingTimeInterval(-.minutes(2))
        readPod(controller, units: 38.5, at: lastRead)   // after the phone's own bolus

        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: nil,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "adopted") { controller.state == .loaned }
        drainMainQueue()

        let base = controller.ledgerLast
        XCTAssertEqual(base?.units ?? 0, 38.5, accuracy: 0.001)
        XCTAssertEqual(base?.at, lastRead)
    }

    /// The watch's takeover reading is older than the phone's last reading (the
    /// phone held the pod and dosed after the watch took over). The later reading keeps the window.
    func testAnOlderTakeoverReadingDoesNotMoveTheWindowBack() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        let lastRead = Date().addingTimeInterval(-.minutes(2))
        readPod(controller, units: 38.5, at: lastRead)   // after the phone's own bolus

        let takeover = LoanOdometerSnapshot(deliveredAtStart: 36.0, deliveredLatest: 38.6,
                                            asOf: Date(), deliveredAtStartAt: Date().addingTimeInterval(-.minutes(40)))
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: takeover,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "adopted") { controller.state == .loaned }
        drainMainQueue()

        XCTAssertEqual(controller.ledgerLast?.units ?? 0, 38.5, accuracy: 0.001, "the phone's later reading keeps the window")
        XCTAssertEqual(controller.ledgerLast?.at, lastRead)
    }

    /// An ordinary offline start: the watch took over after the phone's last reading, so its window starts there.
    func testANewerTakeoverReadingStartsTheWatchsWindow() throws {
        let token = seizeCredentialOutstanding()
        let controller = makeController()
        readPod(controller, units: 30.0, at: Date().addingTimeInterval(-.minutes(40)))

        let takeoverAt = Date().addingTimeInterval(-.minutes(30))
        let takeover = LoanOdometerSnapshot(deliveredAtStart: 30.2, deliveredLatest: 31.0,
                                            asOf: Date(), deliveredAtStartAt: takeoverAt)
        controller.handleIncoming(userInfo: try LoanMessage.handbackOffer(
            HandbackOffer(epoch: 5, handedBackAt: Date(), finalStatus: nil, odometer: takeover,
                          events: [], tombstones: [], recovered: false, released: false,
                          seizeToken: token)).transportDictionary())
        waitUntil(timeout: 5, "adopted") { controller.state == .loaned }
        drainMainQueue()

        XCTAssertEqual(controller.ledgerLast?.units ?? 0, 30.2, accuracy: 0.001)
        XCTAssertEqual(controller.ledgerLast?.at.timeIntervalSince(takeoverAt) ?? 1, 0, accuracy: 0.001)
    }
}


// MARK: - Asking about unexplained insulin
// Row 17 seen from the pod first: the phone back in range reads insulin it cannot explain and asks the
// watch. Until the answer, the cycle that reading feeds must not dose: the watch may be looping the pod.
extension PodLoanPhoneControllerTests {

    func testThePhoneDosesNothingWhileItAsksAboutUnexplainedInsulin() throws {
        _ = seizeCredentialOutstanding()
        let controller = makeController()
        let back = Date()
        readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
        MockPumpManager.testOdometer = 12.0
        MockPumpManager.testOdometerAt = back
        let completed = expectation(description: "report completed")
        var heldWhenCompleted = false
        controller.checkOwnPumpTotal {
            heldWhenCompleted = controller.holdsAutomaticDosing
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(statusQueries(), 1, "the watch is asked")
        XCTAssertTrue(heldWhenCompleted, "the cycle this reading feeds doses nothing until the watch answers")
    }

    func testSilenceAfterUnexplainedInsulinLetsThePhoneLoopAgain() throws {
        try withShortAnswerWait {
            _ = seizeCredentialOutstanding()
            let controller = makeController()
            let back = Date()
            readPod(controller, units: 10.0, at: back.addingTimeInterval(-.minutes(30)))
            readPod(controller, units: 12.0, at: back)
            waitUntil(timeout: 5, "the watch is asked") { self.statusQueries() == 1 }
            XCTAssertTrue(controller.holdsAutomaticDosing, "no countdown: dosing waits for the next cycle")
            cycleAfterTheAnswerWait(controller)
            waitUntil(timeout: 5, "silence: looping resumes") { !controller.holdsAutomaticDosing }
            XCTAssertNotNil(controller.persisted.tookOverOnSilenceAt, "row 18: the phone keeps the pod")
        }
    }
}

// MARK: - The watch's records in a real dose store
//
// The tests above check what the controller hands to the store. These write to a real dose store as
// the app does, with a stand-in for Apple Health, and read back what dosing, Event History and Apple
// Health are filled from.
extension PodLoanPhoneControllerTests {

    /// A real dose store on its own folder, saving to a stand-in for Apple Health; from here on the
    /// controller's store closures write to it. Scheduled basal is 1 U/h.
    private func useRealDoseStore() -> DoseStore {
        let cache = PersistenceController(directoryURL: stateDir.appendingPathComponent("doses"))
        let ready = expectation(description: "persistent store attached")
        cache.onReady { error in
            XCTAssertNil(error, "store failed to come up")
            ready.fulfill()
        }
        wait(for: [ready], timeout: 10)

        let health = HKHealthStoreMock()
        health.setSaveHandler { [weak self] objects, _, _ in
            guard let self = self else { return }
            self.lock.lock(); self.healthSamples += objects.compactMap { $0 as? HKQuantitySample }; self.lock.unlock()
        }
        let samples = HealthKitSampleStore(healthStore: health, observeHealthKitSamplesFromCurrentApp: false,
                                           observeHealthKitSamplesFromOtherApps: false,
                                           type: HealthKitSampleStore.insulinQuantityType, observationEnabled: false)
        var built: DoseStore?
        let done = expectation(description: "dose store built")
        Task {
            built = await DoseStore(healthKitSampleStore: samples, cacheStore: cache,
                                    longestEffectDuration: ExponentialInsulinModelPreset.rapidActingAdult.effectDuration,
                                    provenanceIdentifier: "PodLoanPhoneControllerTests")
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        guard let store = built else { fatalError("dose store must build") }
        let delegate = LoanBooksDoseStoreDelegate(rate: 1.0)
        store.delegate = delegate
        realDoseStoreDelegate = delegate
        realDoseStore = store
        return store
    }

    private func read<T>(_ what: String, _ body: @escaping () async throws -> T) -> T? {
        var out: T?
        let done = expectation(description: what)
        Task {
            do { out = try await body() } catch { XCTFail("\(what) threw: \(error)") }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return out
    }

    /// What dosing counts: what `LoopDataManager` reads for insulin on board.
    private func dosesDosingCounts(in store: DoseStore, since start: Date, _ type: DoseType) -> [DoseEntry] {
        (read("doses") { try await store.getNormalizedDoseEntries(start: start.addingTimeInterval(-60), end: nil) } ?? [])
            .filter { $0.type == type }.sorted { $0.startDate < $1.startDate }
    }

    /// The pump events: what Event History shows, and what Apple Health is filled from once finished.
    private func pumpEvents(in store: DoseStore, since start: Date, _ type: DoseType) -> [DoseEntry] {
        (read("pump events") { try await store.getPumpEventValues(since: start.addingTimeInterval(-60)) } ?? [])
            .compactMap(\.dose).filter { $0.type == type }.sorted { $0.startDate < $1.startDate }
    }

    /// Units saved to Apple Health as boluses, or as temp basals (scheduled basal left out).
    private func unitsInHealth(bolus: Bool) -> [Double] {
        lock.lock(); let samples = healthSamples; lock.unlock()
        return samples.filter { sample in
            let reason = (sample.metadata?[HKMetadataKeyInsulinDeliveryReason] as? NSNumber)?.intValue
            let scheduled = (sample.metadata?[HKMetadataKeySyncIdentifier] as? String)?.hasPrefix("BasalRateSchedule") ?? false
            return bolus ? reason == HKInsulinDeliveryReason.bolus.rawValue
                         : reason == HKInsulinDeliveryReason.basal.rawValue && !scheduled
        }
        .sorted { $0.startDate < $1.startDate }
        .map { ($0.quantity.doubleValue(for: .internationalUnit()) * 1000).rounded() / 1000 }
    }

    private func pumpEvent(_ type: DoseType, _ raw: String, from start: Date, to end: Date, _ value: Double,
                           pending: Bool = false) -> NewPumpEvent {
        let unit: DoseUnit = type == .bolus ? .units : .unitsPerHour
        let identifier: String = Data(raw.utf8).map { String(format: "%02x", $0) }.joined()
        let dose = DoseEntry(type: type, startDate: start, endDate: end, value: value, unit: unit, doseId: nil,
                             syncIdentifier: identifier, isMutable: pending)
        return NewPumpEvent(date: start, dose: dose, raw: Data(raw.utf8), title: raw)
    }

    /// The phone's pod driver reporting, as stock's pump drivers report.
    private func phoneReports(_ events: [NewPumpEvent], to store: DoseStore, completeUpTo: Date) {
        _ = read("the phone's own report") {
            try await store.addPumpEvents(events, lastReconciliation: completeUpTo, replacePendingEvents: true)
        }
    }

    /// The phone's pod driver once it has the pod back: its own temp basal, still running, replacing
    /// the pending events.
    private func phoneReportsItsOwnPumpEvents(to store: DoseStore) {
        let now = Date()
        phoneReports([pumpEvent(.tempBasal, "phone temp \(now)", from: now, to: now.addingTimeInterval(.minutes(30)), 0.5, pending: true)],
                     to: store, completeUpTo: now)
    }

    private func saveLoanRecords(_ events: [NewPumpEvent], in store: DoseStore, completeUpTo: Date,
                                 phoneHasReleasedThePod: Bool = true, loanEndsNow: Bool = false) -> [DoseEntry] {
        read("the watch's records saved") {
            try await store.saveLoanRecords(events, completeUpTo: completeUpTo, phoneHasReleasedThePod: phoneHasReleasedThePod,
                                            loanEndsNow: loanEndsNow)
        } ?? []
    }

    /// The watch gives `units` now and relays the record while the pod is still giving it.
    private func relayABolusBeingGiven(_ controller: PodLoanPhoneController, epoch: Int, units: Double,
                                       lasting seconds: TimeInterval) throws -> Date {
        let start = Date()
        let bolus = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                              record: LoanDoseRecord(kind: .bolus, startDate: start, endDate: start.addingTimeInterval(seconds),
                                                     amount: units),
                              loggedAt: start)
        let ack = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: epoch, events: [bolus], tombstones: [], sentAt: start)).transportDictionary())
        wait(for: [ack], timeout: 5)
        waitUntil(timeout: 5, "the records are saved") { !controller.commitInFlight }
        return start
    }

    /// The watch gives a bolus and relays its record while the pod is still giving it: nothing is
    /// stored yet. Before the watch checks in again the looper takes the pod back. Dosing, Event
    /// History and Apple Health must have the bolus, finished, and keep it after the phone's pod
    /// driver's first own report (which deletes pending records).
    func testAWatchBolusBeingGivenAtATakeBackIsSavedFinishedEverywhere() throws {
        let store = useRealDoseStore()
        let controller = makeController()
        let grant = establishLoan(controller)                      // the pod's total at the start is 10 U

        let start = try relayABolusBeingGiven(controller, epoch: grant.epoch, units: 0.1, lasting: 3)
        XCTAssertEqual(pumpEvents(in: store, since: start, .bolus).count, 0, "nothing is stored while it is being given")

        spinMain(3.5)                                              // the pod finishes the bolus
        MockPumpManager.testOdometer = 10.1                        // and its total shows it
        controller.reclaimNow()
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the take-back has saved the watch's records") {
            !controller.holdsUnsavedWatchRecords && !controller.commitInFlight
        }
        phoneReportsItsOwnPumpEvents(to: store)

        let counted = dosesDosingCounts(in: store, since: start, .bolus)
        XCTAssertEqual(counted.map(\.programmedUnits), [0.1], "dosing counts the bolus")
        XCTAssertEqual(counted.map(\.isMutable), [false], "as finished")
        XCTAssertEqual(pumpEvents(in: store, since: start, .bolus).map(\.isMutable), [false], "Event History has it")
        XCTAssertEqual(unitsInHealth(bolus: true), [0.1], "Apple Health has it")
    }

    /// With the phone in reach the watch checks in every cycle: a bolus relayed while being given is
    /// saved at the first check-in after it finished, and stays after the phone's own first report.
    func testAWatchBolusBeingGivenIsSavedFinishedAtTheNextCheckIn() throws {
        let store = useRealDoseStore()
        let controller = makeController()
        let grant = establishLoan(controller)

        let start = try relayABolusBeingGiven(controller, epoch: grant.epoch, units: 0.1, lasting: 3)
        spinMain(3.5)                                              // the pod finishes the bolus
        let ack = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: grant.epoch, events: [], tombstones: [], sentAt: Date())).transportDictionary())
        wait(for: [ack], timeout: 5)
        waitUntil(timeout: 5, "the records are saved") { !controller.commitInFlight }

        XCTAssertEqual(pumpEvents(in: store, since: start, .bolus).map(\.isMutable), [false], "a finished pump event")
        XCTAssertEqual(unitsInHealth(bolus: true), [0.1], "in Apple Health")

        phoneReportsItsOwnPumpEvents(to: store)
        XCTAssertEqual(pumpEvents(in: store, since: start, .bolus).map(\.programmedUnits), [0.1], "still a pump event")
        XCTAssertEqual(dosesDosingCounts(in: store, since: start, .bolus).map(\.programmedUnits), [0.1], "still counted")
    }

    /// The watch gives `units` and goes silent before the record reaches the phone; the phone takes
    /// the pump back. Returns the boluses dosing then counts for the loan, an estimate among them.
    private func bolusesCountedAfterATakeBack(of units: Double, pumpDriverReportsIt: Bool) throws -> [DoseEntry] {
        let store = useRealDoseStore()
        let controller = makeController()
        establishLoan(controller)                                  // the pump's total at the start is 10 U
        let given = Date()
        MockPumpManager.testOdometer = 10 + units

        if pumpDriverReportsIt {
            // A pump that keeps its own history: this phone's driver, reading the pump back, stores the
            // bolus from it before its sync completes.
            phoneReports([pumpEvent(.bolus, "pump history bolus 7", from: given, to: given, units)], to: store, completeUpTo: given)
        }
        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the take-back check ruled") { self.diagMatching("take-back check: delivered") != nil }
        waitUntil(timeout: 8, "dosing resumed") { !controller.holdsAutomaticDosing }
        if !pumpDriverReportsIt {
            waitUntil(timeout: 5, "estimate on the ledger") { !controller.persisted.ledger.bookings.isEmpty }
        }
        return dosesDosingCounts(in: store, since: given, .bolus)
    }

    /// After a take-back the insulin dosing counts for the watch's window is what the pump delivered,
    /// whichever way it got on the books. A pod keeps no history: the estimate is the only record.
    func testAfterATakeBackOfAPodTheBooksHoldWhatItDelivered() throws {
        let counted = try bolusesCountedAfterATakeBack(of: 1.15, pumpDriverReportsIt: false)
        XCTAssertEqual(counted.count, 1, "the estimate")
        XCTAssertEqual(counted.reduce(0) { $0 + ($1.deliveredUnits ?? $1.programmedUnits) }, 1.15, accuracy: 0.01)
    }

    /// A pump that keeps its own history has the bolus on the books from its driver: no estimate is
    /// added, or dosing would count it twice.
    func testAfterATakeBackOfAPumpWithHistoryTheBooksHoldWhatItDelivered() throws {
        let counted = try bolusesCountedAfterATakeBack(of: 1.15, pumpDriverReportsIt: true)
        XCTAssertEqual(counted.count, 1, "the pump driver's record, and no estimate")
        XCTAssertEqual(counted.reduce(0) { $0 + ($1.deliveredUnits ?? $1.programmedUnits) }, 1.15, accuracy: 0.01)
    }

    /// The pump stopped by itself during the loan. Its suspend is open: the store counts nothing after
    /// it, so the check must not expect the scheduled basal for the rest of the loan.
    func testATakeBackOfAPumpThatStoppedExpectsNoBasalAfterTheStop() throws {
        let store = useRealDoseStore()
        let started = Date().addingTimeInterval(-.hours(2))
        let stopped = started.addingTimeInterval(.minutes(30))
        saveState {
            $0.phase = .loaned
            $0.epoch = 5
            $0.loanStartedAt = started
            $0.ledger.last = .init(units: 10, at: started)
        }
        let controller = makeController()
        let suspend = LoanEvent(id: UUID(), seq: 1, provenance: .confirmed,
                                record: LoanDoseRecord(kind: .suspend, startDate: stopped, endDate: .distantFuture, unitsPerHour: 0),
                                loggedAt: stopped)
        let ack = expectSend()
        controller.handleIncoming(userInfo: try LoanMessage.doseRecordBatch(
            DoseRecordBatch(epoch: 5, events: [suspend], tombstones: [], sentAt: Date())).transportDictionary())
        wait(for: [ack], timeout: 5)
        waitUntil(timeout: 5, "the suspend is saved") { !controller.commitInFlight }
        XCTAssertEqual(dosesDosingCounts(in: store, since: started, .suspend).count, 1, "the store holds the open suspend")

        MockPumpManager.testOdometer = 10.5                        // half an hour of 1 U/h, then nothing
        controller.forceReclaimToOwner(reason: "test: watch off")
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the take-back check ruled") { self.diagMatching("take-back check: delivered") != nil }
        waitUntil(timeout: 8, "dosing resumed") { !controller.holdsAutomaticDosing }

        XCTAssertNotNil(diagMatching("insulin after take-back is clean"), diagMatching("take-back check: delivered") ?? "")
        XCTAssertTrue(controller.persisted.ledger.bookings.isEmpty, "nothing is booked")
        lock.lock(); let notices = urgentNotices; lock.unlock()
        XCTAssertFalse(notices.contains(PodLoanPhoneController.overstatedTitle), "no warning that insulin on board is overstated")
    }

    /// A Start request is answered at once with "request received", before the grant.
    func testAStartRequestIsAnsweredWithReceivedBeforeTheGrant() throws {
        let controller = makeController()
        var receiptsAtGrant: Int?
        onSend = { message in
            if case .grant = message, receiptsAtGrant == nil {
                self.lock.lock(); receiptsAtGrant = self.requestReceipts.count; self.lock.unlock()
            }
        }
        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t", requestID: "r9", sentAt: Date())).transportDictionary())
        waitUntil(timeout: 5, "the grant is sent") { if case .grant? = self.lastSent() { return true }; return false }
        lock.lock(); let receipts = requestReceipts; lock.unlock()
        XCTAssertEqual(receipts, [RequestReceived(requestID: "r9")])
        XCTAssertEqual(receiptsAtGrant, 1, "the receipt went out before the grant")
    }

    /// The take-back's save fails. The phone holds automatic dosing and refuses a new Start until its
    /// retry has saved the records.
    func testATakeBackWhoseSaveFailsHoldsDosingUntilTheRetrySaves() throws {
        let store = useRealDoseStore()
        let controller = makeController()
        let grant = establishLoan(controller)
        let start = try relayABolusBeingGiven(controller, epoch: grant.epoch, units: 0.1, lasting: 3)
        spinMain(3.5)
        MockPumpManager.testOdometer = 10.1
        lock.lock(); pumpEventWriteError = NSError(domain: "test", code: 1); lock.unlock()

        controller.reclaimNow()
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the failed save has returned") { !controller.commitInFlight }
        XCTAssertTrue(controller.holdsUnsavedWatchRecords, "the records are still to be saved")
        XCTAssertTrue(controller.holdsAutomaticDosing, "no automatic dosing on an incomplete history")
        XCTAssertEqual(dosesDosingCounts(in: store, since: start, .bolus).count, 0)

        controller.handleIncoming(userInfo: try LoanMessage.request(LoanRequest(watchBuild: "t")).transportDictionary())
        waitUntil(timeout: 5, "the Start is refused") { if case .denied? = self.lastSent() { return true }; return false }
        guard case .denied(let denied)? = lastSent() else { return XCTFail("no refusal") }
        XCTAssertTrue(denied.reason.contains("Tap Start again"), denied.reason)

        // The refused Start retried the save itself; that attempt fails too.
        waitUntil(timeout: 8, "the refused Start's retry has returned") { !controller.commitInFlight }
        lock.lock(); pumpEventWriteError = nil; lock.unlock()
        controller.saveUnsavedRecords()
        waitUntil(timeout: 8, "the retry has saved") { !controller.holdsUnsavedWatchRecords && !controller.commitInFlight }
        XCTAssertFalse(controller.holdsAutomaticDosing)
        XCTAssertEqual(dosesDosingCounts(in: store, since: start, .bolus).map(\.isMutable), [false], "counted, finished")
        XCTAssertEqual(unitsInHealth(bolus: true), [0.1])
    }

    /// Records arriving in order (the phone has not reported past them): everything is derived by
    /// stock from the pump events, Apple Health included, and nothing is written to the cache directly.
    func testRecordsArrivingInOrderReachHealthThroughThePumpEvents() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        phoneReports([], to: store, completeUpTo: now.addingTimeInterval(.minutes(-40)))

        let amended = saveLoanRecords([
            pumpEvent(.tempBasal, "A", from: now.addingTimeInterval(.minutes(-30)), to: now.addingTimeInterval(.minutes(-10)), 3.0),
            pumpEvent(.bolus, "B", from: now.addingTimeInterval(.minutes(-20)), to: now.addingTimeInterval(.minutes(-19)), 0.5),
        ], in: store, completeUpTo: now.addingTimeInterval(.minutes(-5)))

        XCTAssertEqual(amended.count, 0, "nothing written to the cache directly")
        XCTAssertEqual(unitsInHealth(bolus: true), [0.5])
        XCTAssertEqual(unitsInHealth(bolus: false), [1.0], "the temp basal: 3 U/h for 20 min")
        XCTAssertEqual(dosesDosingCounts(in: store, since: now.addingTimeInterval(.minutes(-40)), .tempBasal).count, 1)
    }

    /// Records arriving after the phone has reported past them (a take-back on silence; a loan started
    /// without the phone). Stock has filled the stretch with scheduled basal and does not derive older
    /// doses, so the cache is made to agree: insulin on board counts the temp basal and the bolus, and
    /// the reported time does not move back.
    func testRecordsArrivingLateStillCountForDosing() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        // The phone's own finished temp basal, then history complete up to five minutes ago.
        phoneReports([pumpEvent(.tempBasal, "P", from: now.addingTimeInterval(.minutes(-8)), to: now.addingTimeInterval(.minutes(-5)), 0.5)],
                     to: store, completeUpTo: now.addingTimeInterval(.minutes(-5)))

        let amended = saveLoanRecords([
            pumpEvent(.tempBasal, "A", from: now.addingTimeInterval(.minutes(-30)), to: now.addingTimeInterval(.minutes(-10)), 3.0),
            pumpEvent(.bolus, "B", from: now.addingTimeInterval(.minutes(-20)), to: now.addingTimeInterval(.minutes(-19)), 0.5),
        ], in: store, completeUpTo: now.addingTimeInterval(.minutes(-10)))

        XCTAssertEqual(amended.filter { $0.type == .tempBasal }.count, 1, "the late temp basal is written to the cache")
        let since = now.addingTimeInterval(.minutes(-40))
        XCTAssertEqual(dosesDosingCounts(in: store, since: since, .bolus).map(\.programmedUnits), [0.5])
        XCTAssertEqual(dosesDosingCounts(in: store, since: since, .tempBasal).map(\.unitsPerHour), [3.0, 0.5])
        XCTAssertEqual(store.lastPumpEventsReconciliation, now.addingTimeInterval(.minutes(-5)), "the reported time does not move back")
    }

    /// A loan started without the phone: the phone's own temp basal and bolus were running when its
    /// driver released the pod, and are pending in its history. The watch reports the temp basal
    /// finished and never reports the bolus. Both must be stored finished, and still count after the
    /// phone's driver's next report deletes pending records.
    func testThePhonesOwnPendingDosesAreFinishedWhileTheWatchHasThePod() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let tempStart = now.addingTimeInterval(.minutes(-20)), bolusStart = now.addingTimeInterval(.minutes(-18))
        phoneReports([
            pumpEvent(.tempBasal, "T", from: tempStart, to: tempStart.addingTimeInterval(.minutes(30)), 3.0, pending: true),
            pumpEvent(.bolus, "B", from: bolusStart, to: bolusStart.addingTimeInterval(60), 1.0, pending: true),
        ], to: store, completeUpTo: now.addingTimeInterval(.minutes(-17)))

        // With the pod still this phone's, pending doses are its driver's to finish: nothing changes.
        _ = saveLoanRecords([], in: store, completeUpTo: now.addingTimeInterval(.minutes(-5)), phoneHasReleasedThePod: false)
        XCTAssertEqual(pumpEvents(in: store, since: tempStart, .bolus).map(\.isMutable), [true])

        // The watch took over 15 minutes ago and reports the phone's temp basal as it ended.
        _ = saveLoanRecords([pumpEvent(.tempBasal, "T", from: tempStart, to: now.addingTimeInterval(.minutes(-15)), 3.0)],
                            in: store, completeUpTo: now.addingTimeInterval(.minutes(-5)))
        phoneReportsItsOwnPumpEvents(to: store)

        let temps = pumpEvents(in: store, since: tempStart, .tempBasal).filter { $0.startDate == tempStart }
        XCTAssertEqual(temps.map(\.isMutable), [false], "the temp basal is stored finished")
        XCTAssertEqual(temps.first?.endDate, now.addingTimeInterval(.minutes(-15)), "as the watch reported it")
        let boluses = dosesDosingCounts(in: store, since: tempStart, .bolus)
        XCTAssertEqual(boluses.map(\.programmedUnits), [1.0], "the bolus the watch never reported still counts, in full")
        XCTAssertEqual(boluses.map(\.isMutable), [false])
        XCTAssertEqual(dosesDosingCounts(in: store, since: tempStart, .tempBasal).filter { $0.startDate == tempStart }.map(\.unitsPerHour), [3.0],
                       "and so does the temp basal")
        XCTAssertEqual(unitsInHealth(bolus: true), [1.0], "Apple Health has the bolus")
    }

    /// A loan started without the phone while the phone's bolus and temp basal were running, and
    /// ended before either's programmed end. The save that ends the loan stores both finished, ending
    /// there, the bolus in full, so the phone's driver's next report does not delete them.
    func testThePhonesOwnDosesStillRunningWhenTheLoanEndsAreStoredFinished() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let tempStart = now.addingTimeInterval(.minutes(-10)), bolusStart = now.addingTimeInterval(-30)
        phoneReports([
            pumpEvent(.tempBasal, "T", from: tempStart, to: tempStart.addingTimeInterval(.minutes(30)), 3.0, pending: true),
            pumpEvent(.bolus, "B", from: bolusStart, to: bolusStart.addingTimeInterval(120), 3.0, pending: true),
        ], to: store, completeUpTo: bolusStart)

        // A check-in during the loan leaves both: they are still running.
        _ = saveLoanRecords([], in: store, completeUpTo: now)
        XCTAssertEqual(pumpEvents(in: store, since: tempStart, .bolus).map(\.isMutable), [true])

        // The take-back: the driver already has the pod again.
        _ = saveLoanRecords([], in: store, completeUpTo: now, phoneHasReleasedThePod: false, loanEndsNow: true)
        phoneReportsItsOwnPumpEvents(to: store)

        let boluses = dosesDosingCounts(in: store, since: tempStart, .bolus)
        XCTAssertEqual(boluses.map(\.programmedUnits), [3.0], "the bolus counts in full")
        XCTAssertEqual(boluses.map(\.isMutable), [false])
        XCTAssertEqual(boluses.first?.endDate, now, "ending at the take-back")
        let temps = pumpEvents(in: store, since: tempStart, .tempBasal).filter { $0.startDate == tempStart }
        XCTAssertEqual(temps.map(\.isMutable), [false], "the temp basal is stored finished")
        XCTAssertEqual(temps.first?.endDate, now, "cut at the take-back")
        XCTAssertEqual(unitsInHealth(bolus: true), [3.0], "Apple Health has the bolus")
    }

    /// A loan started without the phone: the watch cancels a temp basal it does not know and records the
    /// cancel as a zero-length rate record. The phone's own temp basal ends there.
    func testTheWatchsTakeoverCancelEndsThePhonesOwnTempBasal() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let tempStart = now.addingTimeInterval(.minutes(-20)), takeover = now.addingTimeInterval(.minutes(-15))
        phoneReports([pumpEvent(.tempBasal, "T", from: tempStart, to: tempStart.addingTimeInterval(.minutes(30)), 3.0, pending: true)],
                     to: store, completeUpTo: tempStart)

        _ = saveLoanRecords([pumpEvent(.tempBasal, "takeover-cancel-7", from: takeover, to: takeover, 0)],
                            in: store, completeUpTo: now.addingTimeInterval(.minutes(-5)))
        phoneReportsItsOwnPumpEvents(to: store)

        let temps = pumpEvents(in: store, since: tempStart, .tempBasal).filter { $0.startDate == tempStart }
        XCTAssertEqual(temps.map(\.isMutable), [false])
        XCTAssertEqual(temps.first?.endDate, takeover, "the phone's temp basal ends at the watch's takeover")
        XCTAssertEqual(dosesDosingCounts(in: store, since: tempStart, .tempBasal).filter { $0.startDate == tempStart }.map(\.endDate), [takeover],
                       "for dosing too")
    }

    /// The take-back saves even when it holds no watch records, telling the store the loan has ended.
    func testATakeBackWithNoWatchRecordsStillFinishesThePhonesOwnPendingBolus() {
        let store = useRealDoseStore()
        let bolusStart = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        phoneReports([pumpEvent(.bolus, "B", from: bolusStart, to: bolusStart.addingTimeInterval(.minutes(5)), 3.0, pending: true)],
                     to: store, completeUpTo: bolusStart)
        let controller = makeController()
        _ = establishLoan(controller)

        controller.reclaimNow()
        waitForState(controller, .owner)
        waitUntil(timeout: 8, "the take-back's save has returned") { !controller.commitInFlight }
        phoneReportsItsOwnPumpEvents(to: store)

        let boluses = dosesDosingCounts(in: store, since: bolusStart, .bolus)
        XCTAssertEqual(boluses.map(\.programmedUnits), [3.0], "the phone's bolus still counts, in full")
        XCTAssertEqual(boluses.map(\.isMutable), [false])
    }

    /// An empty save with an earlier time leaves "history complete up to here" where it was.
    func testAnEarlierTimeNeverMovesTheReportedTimeBack() {
        let store = useRealDoseStore()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        phoneReports([], to: store, completeUpTo: now)
        _ = saveLoanRecords([], in: store, completeUpTo: now.addingTimeInterval(.minutes(-30)))
        XCTAssertEqual(store.lastPumpEventsReconciliation, now)
    }
}
