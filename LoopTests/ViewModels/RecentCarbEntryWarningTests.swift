//
//  RecentCarbEntryWarningTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopCore
import LoopKit
@testable import Loop

final class RecentCarbEntryWarningTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func entry(minutesFromNow minutes: Double, grams: Double = 40) -> StoredCarbEntry {
        StoredCarbEntry(
            startDate: now.addingTimeInterval(.minutes(minutes)),
            quantity: LoopQuantity(unit: .gram, doubleValue: grams),
            uuid: UUID(),
            provenanceIdentifier: "provenanceIdentifier",
            syncIdentifier: UUID().uuidString,
            syncVersion: 0,
            foodType: nil,
            absorptionTime: nil,
            createdByCurrentApp: true,
            userCreatedDate: now,
            userUpdatedDate: nil)
    }

    private func recent(in entries: [StoredCarbEntry]) -> StoredCarbEntry? {
        RecentCarbEntryWarning.entry(in: entries, nearest: now)
    }

    func testTheWindowIsFifteenMinutes() {
        XCTAssertEqual(RecentCarbEntryWarning.window, .minutes(15))
    }

    func testNoSavedEntriesMeansNoRecentEntry() {
        XCTAssertNil(recent(in: []))
    }

    func testAnEntrySecondsAgoIsRecent() {
        // LoopKit/Loop#2415: the same 40 g meal entered three times within 25 seconds.
        let first = entry(minutesFromNow: -25.0 / 60)
        XCTAssertEqual(recent(in: [first]), first)
    }

    func testADifferentAmountIsStillRecent() {
        // 45 g after 40 g is the same mistake, so the amount is not compared.
        let first = entry(minutesFromNow: -2, grams: 45)
        XCTAssertEqual(recent(in: [first]), first)
    }

    func testAnEntryAtTheEdgeOfTheWindowIsRecent() {
        let before = entry(minutesFromNow: -15)
        let after = entry(minutesFromNow: 15)
        XCTAssertEqual(recent(in: [before]), before)
        XCTAssertEqual(recent(in: [after]), after)
    }

    func testAnEntryOutsideTheWindowIsNotRecent() {
        XCTAssertNil(recent(in: [entry(minutesFromNow: -16), entry(minutesFromNow: 16)]))
    }

    func testTheMessageNamesTheSavedEntry() {
        let message = RecentCarbEntryWarning.message(for: entry(minutesFromNow: -2, grams: 40))
        XCTAssert(message.contains("40 g"), message)
    }

    func testTheNearestEntryIsTheOneNamed() {
        let far = entry(minutesFromNow: -12, grams: 20)
        let near = entry(minutesFromNow: 3, grams: 60)
        let outside = entry(minutesFromNow: -40, grams: 80)
        XCTAssertEqual(recent(in: [far, outside, near]), near)
    }

    // MARK: - Watch

    func testTheWatchIsToldAboutARecentEntry() throws {
        let context = WatchContext()
        context.recentCarbEntry = WatchContext.RecentCarbEntry(grams: 40, startDate: now)

        let received = try XCTUnwrap(WatchContext(rawValue: context.rawValue))

        XCTAssertEqual(received.recentCarbEntry, WatchContext.RecentCarbEntry(grams: 40, startDate: now))
    }

    func testTheWatchIsToldNothingWhenThereIsNoRecentEntry() throws {
        let received = try XCTUnwrap(WatchContext(rawValue: WatchContext().rawValue))

        XCTAssertNil(received.recentCarbEntry)
    }
}
