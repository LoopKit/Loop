import ActivityKit
import XCTest
import LoopKit
import LoopCore
import UIKit

@testable import Loop

@available(iOS 16.2, *)
@MainActor
final class LiveActivityTests: XCTestCase {
    func testCGMOnlyActivityPublishesCompleteSnapshotsOnCreationAndNotification() async throws {
        let h = Harness()
        h.store.samples = [h.sample(118, minutesAgo: 5), h.sample(123, trend: .flat)]
        let manager = try h.makeManager()
        await manager.refresh()

        let initial = try XCTUnwrap(h.client.states.first)
        XCTAssertEqual(h.client.states.count, 1)
        XCTAssertEqual(initial.currentGlucose, 123)
        XCTAssertEqual(initial.glucoseSamples.map(\.y), [118, 123])
        XCTAssertEqual(initial.delta, "+5")
        XCTAssertEqual(initial.bottomRow.first?.value, "123")
        XCTAssertNil(initial.eventualGlucose)
        XCTAssertNil(initial.lastCompleted)

        let published = expectation(description: "New CGM reading published without a loop calculation")
        h.client.onPublish = { _ in published.fulfill() }
        h.store.samples.append(h.sample(125, trend: .up))
        h.center.post(name: GlucoseStore.glucoseSamplesDidChange, object: h.store)
        await fulfillment(of: [published], timeout: 2)

        let updated = try XCTUnwrap(h.client.states.last)
        XCTAssertEqual(updated.currentGlucose, 125)
        XCTAssertEqual(updated.delta, "+2")
        XCTAssertEqual(updated.trendType, .up)
        XCTAssertEqual(updated.bottomRow.first?.value, "125")
        XCTAssertEqual(updated.glucoseSamples.last?.y, 125)
        XCTAssertEqual(h.client.states.count, 2)
        XCTAssertEqual(h.client.adoptCount, 1)
        XCTAssertEqual(h.client.endCount, 0)
        withExtendedLifetime(manager) {}
    }

    func testCGMUpdatesDoNotDependOnLoopCompletionAdvancing() async throws {
        let h = Harness()
        let lastCompleted = h.date.addingTimeInterval(-.hours(1))
        // Loop-completion metadata can lag behind fresh CGM data. Glucose
        // freshness must use the reading's date independently.
        var context = StatusExtensionContext()
        context.isClosedLoop = true
        context.lastLoopCompleted = lastCompleted
        h.context = context
        h.store.samples = [h.sample(100)]
        let manager = try h.makeManager()
        await manager.refresh()

        for value in [125.0, 130.0] {
            h.date = h.date.addingTimeInterval(.minutes(5))
            h.store.samples.append(h.sample(value))
            let published = expectation(description: "CGM reading published while loop completion is frozen")
            h.client.onPublish = { _ in published.fulfill() }
            h.center.post(name: GlucoseStore.glucoseSamplesDidChange, object: h.store)
            await fulfillment(of: [published], timeout: 2)

            let state = try XCTUnwrap(h.client.states.last)
            XCTAssertEqual(state.currentGlucose, value)
            XCTAssertEqual(state.glucoseSamples.last?.y, value)
            XCTAssertEqual(state.date, h.date)
            XCTAssertEqual(state.lastCompleted, lastCompleted)
            XCTAssertTrue(state.isCloseLoop)
            XCTAssertFalse(state.ended)
        }
        XCTAssertEqual(h.client.states.count, 3)
        XCTAssertEqual(h.client.endCount, 0)
        withExtendedLifetime(manager) {}
    }

    func testRefreshReadsLatestDisplayUnit() async throws {
        let h = Harness()
        h.store.samples = [h.sample(108)]
        let manager = try h.makeManager()
        await manager.refresh()
        XCTAssertEqual(h.client.states.last?.currentGlucose, 108)

        h.unit = .millimolesPerLiter
        await manager.refresh()

        let state = try XCTUnwrap(h.client.states.last)
        XCTAssertTrue(state.isMmol)
        XCTAssertEqual(try XCTUnwrap(state.currentGlucose), 6.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(state.glucoseSamples.last?.y), 6.0, accuracy: 0.01)
        let formatter = NumberFormatter.glucoseFormatter(for: h.unit)
        let displayed = try XCTUnwrap(formatter.number(from: try XCTUnwrap(state.bottomRow.first?.value)))
        XCTAssertEqual(displayed.doubleValue, 6.0, accuracy: 0.05)
    }

    func testMissingGlucoseStaysOptionalInBothUnits() async throws {
        for unit in [LoopUnit.milligramsPerDeciliter, .millimolesPerLiter] {
            let h = Harness()
            h.unit = unit
            let manager = try h.makeManager()
            await manager.refresh()

            let state = try XCTUnwrap(h.client.states.last)
            XCTAssertNil(state.currentGlucose)
            XCTAssertNil(state.trendType)
            XCTAssertEqual(state.bottomRow.first?.value, "??")
            XCTAssertEqual(state.delta, "??")
            XCTAssertFalse(state.ended)
            XCTAssertTrue(state.glucoseSamples.isEmpty)
        }
    }

    func testOverlappingRequestsDiscardOldFetchAndCoalesceNewRequests() async throws {
        let h = Harness()
        let started = expectation(description: "First fetch started")
        var pending: CheckedContinuation<[StoredGlucoseSample], Error>?
        defer { h.store.fetch = nil }
        h.store.fetch = {
            if h.store.fetchCount == 1 {
                return try await withCheckedThrowingContinuation {
                    pending = $0
                    started.fulfill()
                }
            }
            return [h.sample(125)]
        }
        let manager = try h.makeManager()
        await fulfillment(of: [started], timeout: 2)

        for _ in 0..<5 {
            manager.requestRefresh()
        }
        try XCTUnwrap(pending).resume(returning: [h.sample(100)])
        await manager.refresh()

        XCTAssertEqual(h.store.fetchCount, 2)
        XCTAssertEqual(h.client.states.map(\.currentGlucose), [125])
    }

    func testPublicationIsSerializedAcrossSuspension() async throws {
        let h = Harness()
        h.store.samples = [h.sample(100)]
        let started = expectation(description: "First publication started")
        let premature = expectation(description: "Second publication started before the first finished")
        premature.isInverted = true
        var pending: CheckedContinuation<Void, Never>?
        var firstReleased = false
        h.client.onPublish = { state in
            if state.currentGlucose == 100 {
                await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
            } else if !firstReleased {
                premature.fulfill()
            }
        }
        let manager = try h.makeManager()
        await fulfillment(of: [started], timeout: 2)

        h.store.samples = [h.sample(125)]
        manager.requestRefresh()
        await fulfillment(of: [premature], timeout: 0.1)
        firstReleased = true
        try XCTUnwrap(pending).resume()
        await manager.refresh()

        XCTAssertEqual(h.client.maxConcurrentPublications, 1)
        XCTAssertEqual(h.client.states.map(\.currentGlucose), [100, 125])
    }

    func testDisablingDuringFetchPreventsPublication() async throws {
        let h = Harness()
        let started = expectation(description: "Fetch started")
        var pending: CheckedContinuation<[StoredGlucoseSample], Error>?
        h.store.fetch = {
            try await withCheckedThrowingContinuation {
                pending = $0
                started.fulfill()
            }
        }
        let manager = try h.makeManager()
        await fulfillment(of: [started], timeout: 2)

        h.settings.enabled = false
        manager.requestRefresh()
        try XCTUnwrap(pending).resume(returning: [h.sample(100)])
        await manager.refresh()

        XCTAssertTrue(h.client.states.isEmpty)
        XCTAssertEqual(h.store.fetchCount, 1)
        XCTAssertEqual(h.client.endCount, 1)
    }

    func testRequestDuringAdoptionInvalidatesPreparedSnapshot() async throws {
        let h = Harness()
        h.store.samples = [h.sample(100)]
        let started = expectation(description: "Initial adoption started")
        var pending: CheckedContinuation<Void, Never>?
        defer { h.client.onAdopt = nil }
        h.client.onAdopt = {
            if h.client.adoptCount == 1 {
                await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
            }
        }
        let manager = try h.makeManager()
        await fulfillment(of: [started], timeout: 2)

        h.store.samples = [h.sample(125)]
        manager.requestRefresh()
        try XCTUnwrap(pending).resume()
        await manager.refresh()

        XCTAssertEqual(h.client.states.map(\.currentGlucose), [125])
        XCTAssertEqual(h.client.adoptCount, 1)
        XCTAssertEqual(h.client.endCount, 0)
    }

    func testSettingsNotificationReenablesWithCompleteSnapshot() async throws {
        let h = Harness()
        h.settings.enabled = false
        h.store.samples = [h.sample(100, minutesAgo: 5), h.sample(125)]
        let manager = try h.makeManager()
        await manager.refresh()
        XCTAssertTrue(h.client.states.isEmpty)
        XCTAssertEqual(h.store.fetchCount, 0)
        let published = expectation(description: "Reenabled activity published")
        h.client.onPublish = { _ in published.fulfill() }

        h.settings.enabled = true
        h.center.post(name: .LiveActivitySettingsChanged, object: nil)
        await fulfillment(of: [published], timeout: 2)

        XCTAssertEqual(h.client.states.count, 1)
        XCTAssertEqual(h.client.states.last?.glucoseSamples.count, 2)
        XCTAssertEqual(h.client.states.last?.currentGlucose, 125)
        withExtendedLifetime(manager) {}
    }

    func testForegroundRefreshHonorsClientRecreationDecision() async throws {
        let h = Harness()
        h.store.samples = [h.sample(100)]
        let manager = try h.makeManager()
        await manager.refresh()
        let reused = expectation(description: "Existing activity refreshed on foreground")
        h.client.onPublish = { _ in reused.fulfill() }
        h.center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [reused], timeout: 2)
        XCTAssertEqual(h.client.endCount, 0)

        h.client.recreationNeeded = true
        h.store.samples = [h.sample(125)]
        let published = expectation(description: "Recreated activity published")
        h.client.onPublish = { _ in published.fulfill() }
        h.center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [published], timeout: 2)

        XCTAssertEqual(h.client.endCount, 1)
        XCTAssertEqual(h.client.states.last?.glucoseSamples.last?.y, 125)
        withExtendedLifetime(manager) {}
    }

    func testBackgroundAdoptionTransitionsToForegroundRecreation() async throws {
        for activityState in [ActivityState.active, .stale] {
            let h = Harness()
            h.store.samples = [h.sample(125)]
            let survivor = TestActivityHandle(attributes: GlucoseActivityAttributes(h.settings), state: activityState)
            let extra = TestActivityHandle(
                attributes: GlucoseActivityAttributes(h.settings),
                state: activityState == .active ? .stale : .ended
            )
            // Put the extra first so retaining the first returned activity is insufficient.
            var activities = [extra, survivor]
            var isAppActive = false
            var replacements: [TestActivityHandle] = []
            let replacementRequested = expectation(description: "Foreground replacement for \(activityState)")
            let client = ActivityKitLiveActivityClient(
                existingActivities: { activities },
                isAppActive: { isAppActive },
                activitiesEnabled: { true },
                requestActivity: { attributes, content in
                    XCTAssertTrue(isAppActive, "Background refresh must reuse the survivor")
                    XCTAssertTrue(survivor.wasEnded, "End the adopted activity before requesting its replacement")
                    let replacement = TestActivityHandle(
                        attributes: attributes, state: .active, initialState: content.state
                    )
                    activities.append(replacement)
                    replacements.append(replacement)
                    replacementRequested.fulfill()
                    return replacement
                }
            )
            let manager = try XCTUnwrap(LiveActivityManager(
                glucoseStore: h.store,
                glucoseUnit: { h.unit },
                client: client,
                notificationCenter: h.center,
                settings: { h.settings },
                statusContext: { nil },
                now: { h.date }
            ))
            await manager.refresh()

            XCTAssertEqual(survivor.updates.map(\.currentGlucose), [125])
            XCTAssertFalse(survivor.wasEnded)
            XCTAssertTrue(extra.wasEnded)
            XCTAssertTrue(replacements.isEmpty)
            XCTAssertTrue(client.needsRecreation(settings: h.settings))

            // Foregrounding must replace an adopted activity whose creation time
            // is unknown, using the latest complete snapshot.
            h.date = h.date.addingTimeInterval(.minutes(5))
            h.store.samples.append(h.sample(130))
            isAppActive = true
            h.center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            await fulfillment(of: [replacementRequested], timeout: 2)

            let replacement = try XCTUnwrap(replacements.first)
            XCTAssertEqual(replacements.count, 1)
            XCTAssertTrue(survivor.wasEnded)
            XCTAssertEqual(survivor.updates.map(\.currentGlucose), [125])
            XCTAssertEqual(replacement.attributes, GlucoseActivityAttributes(h.settings))
            XCTAssertEqual(replacement.initialState?.currentGlucose, 130)
            XCTAssertEqual(replacement.initialState?.glucoseSamples.last?.y, 130)
            XCTAssertFalse(client.needsRecreation(settings: h.settings))

            // Subsequent refreshes must update the replacement, not create
            // another activity or publish to the ended survivor.
            h.date = h.date.addingTimeInterval(.minutes(5))
            h.store.samples.append(h.sample(135))
            await manager.refresh()
            XCTAssertEqual(replacements.count, 1)
            XCTAssertEqual(replacement.updates.map(\.currentGlucose), [135])

            // Unchanged content is not sent again.
            await manager.refresh()
            XCTAssertEqual(replacement.updates.map(\.currentGlucose), [135])
        }
    }

    func testReadingThenForecastPublishOnceEach() async throws {
        let h = Harness()
        let schedule = try XCTUnwrap(GlucoseRangeSchedule(
            unit: .milligramsPerDeciliter,
            dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: 100, maxValue: 110))]
        ))
        h.store.samples = [h.sample(100)]
        var activity: TestActivityHandle?
        let client = ActivityKitLiveActivityClient(
            existingActivities: { activity.map { [$0] } ?? [] },
            isAppActive: { true },
            activitiesEnabled: { true },
            requestActivity: { attributes, content in
                let handle = TestActivityHandle(attributes: attributes, state: .active, initialState: content.state)
                activity = handle
                return handle
            }
        )
        let manager = try XCTUnwrap(LiveActivityManager(
            glucoseStore: h.store,
            glucoseUnit: { h.unit },
            client: client,
            notificationCenter: h.center,
            settings: { h.settings },
            statusContext: { h.context },
            now: { h.date }
        ))
        manager.update(scheduleOverride: nil, preMealOverride: nil, glucoseTargetRangeSchedule: schedule, activeInsulin: nil)
        await manager.refresh()
        let handle = try XCTUnwrap(activity)
        XCTAssertFalse(try XCTUnwrap(handle.initialState).glucoseRanges.isEmpty)

        h.date = h.date.addingTimeInterval(.minutes(5))
        h.store.samples.append(h.sample(105))
        h.center.post(name: GlucoseStore.glucoseSamplesDidChange, object: h.store)
        await manager.refresh()
        XCTAssertEqual(handle.updates.map(\.currentGlucose), [105])

        // A repeated glucose notification and a display update change nothing shown.
        h.center.post(name: GlucoseStore.glucoseSamplesDidChange, object: h.store)
        manager.update(scheduleOverride: nil, preMealOverride: nil, glucoseTargetRangeSchedule: schedule, activeInsulin: nil)
        await manager.refresh()
        XCTAssertEqual(handle.updates.count, 1)

        var context = StatusExtensionContext()
        context.predictedGlucose = PredictedGlucoseContext(
            values: [110, 115], unit: .milligramsPerDeciliter, startDate: h.date, interval: .minutes(5)
        )
        h.context = context
        h.center.post(name: .StatusExtensionContextChanged, object: nil)
        await manager.refresh()

        XCTAssertEqual(handle.updates.map(\.currentGlucose), [105, 105])
        XCTAssertEqual(handle.updates.map(\.eventualGlucose), [nil, 115])
        withExtendedLifetime(manager) {}
    }

    func testFailedQueryPreservesPublishedSnapshot() async throws {
        let h = Harness()
        h.store.samples = [h.sample(100)]
        let manager = try h.makeManager()
        await manager.refresh()
        h.store.fetch = { throw TestError.failed }

        await manager.refresh()

        XCTAssertEqual(h.client.states.map(\.currentGlucose), [100])
    }

    private enum TestError: Error { case failed }

    @MainActor
    private final class Harness {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        let center = NotificationCenter()
        let store = TestGlucoseStore()
        let client = TestActivityClient()
        var unit: LoopUnit = .milligramsPerDeciliter
        var settings = LiveActivitySettings()
        var context: StatusExtensionContext?

        func sample(_ value: Double, minutesAgo: Double = 0, trend: GlucoseTrend? = nil) -> StoredGlucoseSample {
            StoredGlucoseSample(
                startDate: date.addingTimeInterval(-.minutes(minutesAgo)),
                quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: value),
                trend: trend
            )
        }

        func makeManager() throws -> LiveActivityManager {
            try XCTUnwrap(LiveActivityManager(
                glucoseStore: store,
                glucoseUnit: { self.unit },
                client: client,
                notificationCenter: center,
                settings: { self.settings },
                statusContext: { self.context },
                now: { self.date }
            ))
        }
    }

    private final class TestGlucoseStore: MockGlucoseStore {
        var samples: [StoredGlucoseSample] = []
        var fetch: (@MainActor () async throws -> [StoredGlucoseSample])?
        @MainActor private(set) var fetchCount = 0

        override func getGlucoseSamples(start: Date?, end: Date?) async throws -> [StoredGlucoseSample] {
            try await fetchOnMainActor()
        }

        @MainActor
        private func fetchOnMainActor() async throws -> [StoredGlucoseSample] {
            fetchCount += 1
            if let fetch { return try await fetch() }
            return samples
        }
    }

    @MainActor
    private final class TestActivityClient: LiveActivityClient {
        var activitiesEnabled = true
        var canCreateActivity = true
        var recreationNeeded = false
        var states: [GlucoseActivityAttributes.ContentState] = []
        var endCount = 0
        var maxConcurrentPublications = 0
        private var concurrentPublications = 0
        var onPublish: ((GlucoseActivityAttributes.ContentState) async -> Void)?

        func needsRecreation(settings: LiveActivitySettings) -> Bool { recreationNeeded }

        var adoptCount = 0
        var onAdopt: (() async -> Void)?

        func adoptExistingActivity(settings: LiveActivitySettings) async {
            adoptCount += 1
            await onAdopt?()
        }

        func endActivities() async {
            endCount += 1
            recreationNeeded = false
        }

        func publish(_ state: GlucoseActivityAttributes.ContentState, settings: LiveActivitySettings) async throws {
            concurrentPublications += 1
            maxConcurrentPublications = max(maxConcurrentPublications, concurrentPublications)
            await onPublish?(state)
            states.append(state)
            concurrentPublications -= 1
        }
    }

    @MainActor
    private final class TestActivityHandle: LiveActivityHandle {
        let id = UUID().uuidString
        let attributes: GlucoseActivityAttributes
        let initialState: GlucoseActivityAttributes.ContentState?
        private(set) var activityState: ActivityState
        private(set) var wasEnded = false
        private(set) var updates: [GlucoseActivityAttributes.ContentState] = []

        init(
            attributes: GlucoseActivityAttributes,
            state: ActivityState,
            initialState: GlucoseActivityAttributes.ContentState? = nil
        ) {
            self.attributes = attributes
            self.activityState = state
            self.initialState = initialState
        }

        func update(_ content: ActivityContent<GlucoseActivityAttributes.ContentState>) async {
            guard activityState == .active || activityState == .stale else {
                XCTFail("Publishing to an ended or dismissed activity cannot update its reading")
                return
            }
            updates.append(content.state)
            activityState = .active
        }

        func end() async {
            wasEnded = true
            activityState = .ended
        }
    }
}
