//
//  PresetsScreenTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopAlgorithm
import LoopKit
import XCTest
@testable import Loop

final class PresetsScreenTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let mgdl = GlucoseUnitStyle(isMmol: false)

    private func range(_ lower: Double, _ upper: Double) -> ClosedRange<LoopQuantity> {
        LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: lower)...LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: upper)
    }

    private func preset(_ name: String = "Test", insulin: Double? = nil, target: ClosedRange<LoopQuantity>? = nil, duration: TemporaryScheduleOverride.Duration = .finite(.hours(1))) -> TemporaryPreset {
        TemporaryPreset(id: name, symbol: nil, name: name, settings: TemporaryPresetSettings(targetRange: target, insulinNeedsScaleFactor: insulin), duration: duration)
    }

    private func run(_ preset: TemporaryPreset, at start: Date) -> TemporaryScheduleOverride {
        preset.createOverride(enactTrigger: .local, beginningAt: start)
    }

    /// Without the invisible characters that keep a range on one line.
    private func plan(_ preset: TemporaryPreset) -> String? {
        effect(preset).plan(unit: mgdl)?.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{00a0}", with: " ")
    }

    private func effect(_ preset: TemporaryPreset) -> PresetEffect {
        PresetEffect(run(preset, at: now), usualTarget: range(100, 110), guardrail: .temporaryPresetCorrectionRange)
    }

    private func settings(saved: [TemporaryPreset] = [], closedLoop: Bool = true) -> StoredSettings {
        StoredSettings(dosingEnabled: closedLoop, overridePresets: saved)
    }

    // MARK: What can be done

    func testOnlyThePresetThatIsOnCanBeEndedAndTheOthersWait() {
        let walk = preset("Walk"), run = preset("Run")
        let active = self.run(walk, at: now)
        let settings = settings(saved: [walk, run])

        let running = PresetControl(preset: .custom(walk), activeOverride: active, settings: settings)
        XCTAssertEqual(running.operation, .end)
        XCTAssertTrue(running.canChangeEndTime)

        let other = PresetControl(preset: .custom(run), activeOverride: active, settings: settings)
        XCTAssertEqual(other.operation, .start)
        XCTAssertEqual(other.startBlocker, .anotherPresetIsOn)
        XCTAssertNil(PresetControl(preset: .custom(run), activeOverride: nil, settings: settings).startBlocker)
    }

    func testPreMealNeedsClosedLoopAndNothingElseDoes() {
        let preMeal = SelectablePreset.preMeal(range: range(80, 90))
        XCTAssertEqual(PresetControl(preset: preMeal, activeOverride: nil, settings: settings(closedLoop: false)).startBlocker, .closedLoopIsOff)
        XCTAssertNil(PresetControl(preset: preMeal, activeOverride: nil, settings: settings()).startBlocker)
        let walk = preset("Walk")
        XCTAssertNil(PresetControl(preset: .custom(walk), activeOverride: nil, settings: settings(saved: [walk], closedLoop: false)).startBlocker)
        XCTAssertFalse(PresetControl(preset: preMeal, activeOverride: preMeal.createOverride(beginningAt: now), settings: settings()).canChangeEndTime)
    }

    func testAFinishedOneOffPresetCannotStartAgain() {
        XCTAssertNil(PresetControl(preset: .custom(preset("Once")), activeOverride: nil, settings: settings()).operation)
    }

    func testHighInsulinWarningUsesThePersonsUnit() {
        XCTAssertEqual(PresetControl.highInsulinNeedsWarning(for: .start, appName: "Loop", limit: "6.1 mmol/L"),
                       "Loop will set your correction range to 6.1 mmol/L or higher when this preset is enabled.")
        XCTAssertEqual(PresetControl.highInsulinNeedsWarning(for: .end, appName: "Loop", limit: "6.1 mmol/L"),
                       "Loop has set your correction range to 6.1 mmol/L or higher.")
    }

    // MARK: What it changes

    func testThePlanSaysOnlyWhatChanges() {
        XCTAssertEqual(plan(preset(insulin: 0.5, target: range(150, 170))),
                       "Loop will plan for 50% of your usual insulin and aim for 150–170 mg/dL instead of 100–110.")
        XCTAssertEqual(plan(preset(insulin: 1.2)),
                       "Loop will plan for 120% of your usual insulin. Your target stays the same.")
        XCTAssertEqual(plan(preset(target: range(80, 90))),
                       "Loop will aim for 80–90 mg/dL instead of 100–110. Your insulin settings stay the same.")
    }

    func testAPresetThatRaisesInsulinALotShowsTheTargetLoopWillUseAndKeepsItsWarnings() {
        let effect = effect(preset(insulin: 1.8, target: range(60, 90)))
        XCTAssertEqual(effect.target, 110...110)
        XCTAssertNotNil(effect.insulinWarning)
        XCTAssertNotNil(effect.lowerWarning, "the range the person chose is still outside the recommended one")
    }

    func testWarningsFollowTheGuardrail() {
        let ordinary = effect(preset(insulin: 0.5, target: range(150, 170)))
        XCTAssertFalse(ordinary.hasWarning)
        XCTAssertEqual(effect(preset(insulin: 1.7)).insulinWarning, .caution)
        XCTAssertEqual(effect(preset(insulin: 1.95)).insulinWarning, .critical)
    }

    func testEveryRowSharesAScaleThatHoldsTheLargestPreset() {
        let scale = PresetScale([effect(preset(insulin: 0.5)), effect(preset(insulin: 1.5, target: range(190, 200)))])
        XCTAssertEqual(scale.insulinTop, 1.5)
        XCTAssertEqual(scale.insulin(1.5).upperBound, 1)
        XCTAssertEqual(scale.insulin(1).upperBound, 2 / 3, accuracy: 0.001)
        XCTAssertLessThan(scale.target(190...200).upperBound, 1)
        XCTAssertGreaterThan(scale.target(100...110).lowerBound, 0)
        XCTAssertEqual(PresetScale([effect(preset(insulin: 0.5))]).insulinTop, 1, "usual insulin always fits")
    }

    // MARK: When it ends

    func testPreMealEndsWithCarbsOrAfterAnHour() {
        XCTAssertEqual(PresetEnd(SelectablePreset.preMeal(range: range(80, 90)).createOverride(beginningAt: now)), .carbs(latest: now.addingTimeInterval(.hours(1))))
        XCTAssertEqual(PresetEnd(run(preset(duration: .indefinite), at: now)), .whenTurnedOff)
        XCTAssertEqual(PresetEnd(run(preset(duration: .finite(.hours(2))), at: now)), .at(now.addingTimeInterval(.hours(2))))
    }

    func testANewEndTimeIsTheNextTimeTheClockShowsIt() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: minute))!
        }
        XCTAssertEqual(PresetEnd.nextTime(like: date(1, 23, 30), after: date(1, 22), calendar: calendar), date(1, 23, 30))
        XCTAssertEqual(PresetEnd.nextTime(like: date(1, 7), after: date(1, 22), calendar: calendar), date(2, 7))
        // A preset that ends after midnight, moved back to before it: tonight, not a day later.
        XCTAssertEqual(PresetEnd.nextTime(like: date(2, 23, 30), after: date(1, 22), calendar: calendar), date(1, 23, 30))
    }

    // MARK: Chart

    func testTargetStepsWhileThePresetIsOn() {
        let schedule = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [.init(startTime: 0, value: DoubleRange(minValue: 100, maxValue: 110))])
        let run = run(preset(target: range(150, 170)), at: now)
        let window = DateInterval(start: now.addingTimeInterval(.minutes(-30)), end: now.addingTimeInterval(.hours(2)))
        let bands = PresetRunChart.targetBands(for: run, schedule: schedule, in: window)
        XCTAssertEqual(bands.first?.range, 100...110)
        XCTAssertEqual(bands.last?.range, 100...110)
        let on = bands.filter { $0.range == 150...170 }
        XCTAssertEqual(on.first?.start, run.startDate)
        XCTAssertEqual(on.last?.end, run.actualEndDate)
    }

    func testALongRunShowsItsLastSixHours() {
        let window = PresetRunChart.window(whileOn: run(preset(duration: .indefinite), at: now.addingTimeInterval(.days(-3))), now: now)
        XCTAssertEqual(window, DateInterval(start: now.addingTimeInterval(.hours(-6)), end: now.addingTimeInterval(.hours(1))))
    }

    // MARK: History

    private func readings(_ values: [Double], from start: Date) -> [GlucosePoint] {
        values.enumerated().map { GlucosePoint(date: start.addingTimeInterval(.minutes(5) * Double($0.offset)), mgdl: $0.element) }
    }

    func testOutcomeNamesTheLowBeforeTheHigh() throws {
        let hour = DateInterval(start: now, duration: .hours(1))
        let steady = try XCTUnwrap(PresetOutcome(readings: readings([120, 130, 110], from: now), over: hour))
        XCTAssertEqual(steady.title(unit: mgdl), "Stayed in range")
        XCTAssertEqual(steady.change(unit: mgdl), "From 120 to 110 mg/dL")

        let low = try XCTUnwrap(PresetOutcome(readings: readings([200, 65, 100], from: now), over: hour))
        XCTAssertEqual(low.title(unit: mgdl), "Was as low as 65 and as high as 200")
        XCTAssertEqual(low.band, .low)
        XCTAssertNil(PresetOutcome(readings: readings([100], from: now.addingTimeInterval(.hours(2))), over: hour))
    }

    func testUsesAreGroupedByPresetLatestFirst() {
        let walk = preset("Walk"), ride = preset("Ride")
        let runs = [run(walk, at: now), run(ride, at: now.addingTimeInterval(.hours(-5))), run(walk, at: now.addingTimeInterval(.days(-1)))]
        let groups = PresetUses.grouped(runs)
        XCTAssertEqual(groups.map(\.preset.name), ["Walk", "Ride"])
        XCTAssertEqual(groups[0].runs.map(\.startDate), [runs[0].startDate, runs[2].startDate])
    }

    func testAPresetThatIsStillOnIsSummedUpToNow() {
        let run = run(preset(duration: .indefinite), at: now.addingTimeInterval(.hours(-2)))
        XCTAssertEqual(run.cutOff(at: now).actualEndDate, now)
        XCTAssertEqual(run.interval(until: now).duration, .hours(2))
        let finished = self.run(preset(), at: now.addingTimeInterval(.hours(-5)))
        XCTAssertEqual(finished.cutOff(at: now), finished)
    }
}
