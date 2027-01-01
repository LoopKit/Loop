//
//  PresetsPerformanceHistoryViewModelTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
@testable import Loop

class PresetsPerformanceHistoryViewModelTests: XCTestCase {
    let now = Date()

    private func override(startedAgo: TimeInterval, duration: TemporaryScheduleOverride.Duration, endedEarlyAgo: TimeInterval? = nil) -> TemporaryScheduleOverride {
        var override = TemporaryScheduleOverride(
            context: .custom,
            settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil, insulinNeedsScaleFactor: 1.5),
            startDate: now.addingTimeInterval(-startedAgo),
            duration: duration,
            enactTrigger: .local,
            syncIdentifier: UUID()
        )
        if let endedEarlyAgo {
            override.actualEnd = .early(now.addingTimeInterval(-endedEarlyAgo))
        }
        return override
    }

    func testActivePresetEndsNow() {
        let active = override(startedAgo: .hours(1), duration: .finite(.hours(4)))
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: active, add6Hours: false, now: now), now)
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: active, add6Hours: true, now: now), now)
    }

    func testIndefinitePresetEndsNow() {
        let active = override(startedAgo: .hours(1), duration: .indefinite)
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: active, add6Hours: false, now: now), now)
    }

    func testEndedPresetUsesActualEnd() {
        let ended = override(startedAgo: .hours(10), duration: .finite(.hours(4)), endedEarlyAgo: .hours(8))
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: ended, add6Hours: false, now: now), now.addingTimeInterval(-.hours(8)))
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: ended, add6Hours: true, now: now), now.addingTimeInterval(-.hours(2)))
    }

    func testRecentlyEndedPresetPlus6HoursEndsNow() {
        let ended = override(startedAgo: .hours(3), duration: .finite(.hours(2)))
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: ended, add6Hours: false, now: now), now.addingTimeInterval(-.hours(1)))
        XCTAssertEqual(PresetsPerformanceHistoryViewModel.dataEndDate(for: ended, add6Hours: true, now: now), now)
    }
}
