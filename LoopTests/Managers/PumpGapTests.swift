//
//  PumpGapTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
@testable import Loop

final class PumpGapTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func event(_ type: PumpEventType, after interval: TimeInterval) -> NewPumpEvent {
        let date = start.addingTimeInterval(interval)
        return NewPumpEvent(date: date, dose: nil, raw: Data("\(type) \(interval)".utf8), title: "", type: type)
    }

    func testPumpAddedMoreThanAnHourAfterRemovalIsAskedAbout() {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0)])
        XCTAssertNil(gap.unansweredSince)

        gap.record([event(.pumpAdded, after: .minutes(61))])
        XCTAssertEqual(gap.unansweredSince, start)

        gap.markAnswered()
        XCTAssertNil(gap.unansweredSince)
    }

    func testQuickPumpChangeIsNotAskedAbout() {
        var gap = PumpGap()
        gap.record([event(.pumpAdded, after: .minutes(20)), event(.pumpRemoved, after: 0)])
        XCTAssertNil(gap.unansweredSince)

        // The removal has been used up: a later pump added alone doesn't ask.
        gap.record([event(.pumpAdded, after: .hours(3))])
        XCTAssertNil(gap.unansweredSince)
    }

    func testGapStartsAtTheFirstRemoval() {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0)])
        gap.record([event(.pumpRemoved, after: .hours(2))])
        gap.record([event(.pumpAdded, after: .hours(2) + .minutes(10))])
        XCTAssertEqual(gap.unansweredSince, start)
    }

    func testPumpAddedWithNoRemovalIsNotAskedAbout() {
        var gap = PumpGap()
        gap.record([event(.pumpAdded, after: 0)])
        XCTAssertNil(gap.unansweredSince)
    }

    func testAnUnansweredGapIsKeptThroughAnotherPumpChange() {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0), event(.pumpAdded, after: .hours(2))])
        gap.record([event(.pumpRemoved, after: .hours(3)), event(.pumpAdded, after: .hours(3) + .minutes(5))])
        XCTAssertEqual(gap.unansweredSince, start)
    }

    private func bolus(startingAfter interval: TimeInterval) -> NewPumpEvent {
        let date = start.addingTimeInterval(interval)
        let dose = DoseEntry(type: .bolus, startDate: date, endDate: date.addingTimeInterval(.minutes(1)), value: 1, unit: .units)
        return NewPumpEvent(date: date, dose: dose, raw: Data("bolus \(interval)".utf8), title: "", type: .bolus)
    }

    func testFirstDoseFromAPumpThatDoesNotReportBeingAddedEndsTheGap() {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0)])
        gap.record([bolus(startingAfter: .hours(5))])
        XCTAssertEqual(gap.unansweredSince, start)

        // The removal has been used up, so a pump added weeks later doesn't reach back to it.
        gap.markAnswered()
        gap.record([event(.pumpAdded, after: .hours(24 * 14))])
        XCTAssertNil(gap.unansweredSince)
    }

    func testDoseFromBeforeTheRemovalDoesNotEndTheGap() {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0)])
        gap.record([bolus(startingAfter: .minutes(-10))])
        XCTAssertNil(gap.unansweredSince)

        gap.record([event(.pumpAdded, after: .hours(2))])
        XCTAssertEqual(gap.unansweredSince, start)
    }

    func testSurvivesEncoding() throws {
        var gap = PumpGap()
        gap.record([event(.pumpRemoved, after: 0)])
        let decoded = try JSONDecoder().decode(PumpGap.self, from: JSONEncoder().encode(gap))
        XCTAssertEqual(decoded, gap)
    }
}
