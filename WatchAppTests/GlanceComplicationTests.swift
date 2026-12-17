//
//  GlanceComplicationTests.swift
//  WatchAppTests
//
//  The glance complication: its snapshot comes from the glance's own sources and formats, each value
//  dashes once it is older than 15 min, and the timeline carries those moments.
//

import XCTest
import LoopKit
import LoopAlgorithm
import LoopCore
@testable import WatchApp

@MainActor
final class GlanceComplicationTests: XCTestCase {

    private let now = Date()

    private func mgdl(_ value: Double) -> LoopQuantity { LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: value) }

    private func glanceData(glucoseAge: TimeInterval = 60, loopAge: TimeInterval = 60, iob: Double? = 2.345,
                            tempRate: Double? = 0.75, closed: Bool = true, overrideLabel: String? = nil) -> WatchLoopManager.GlanceData {
        WatchLoopManager.GlanceData(
            glucose: mgdl(106), glucoseDate: now.addingTimeInterval(-glucoseAge),
            directG7At: now.addingTimeInterval(-glucoseAge), phoneRelayAt: nil,
            trend: .up, eventual: mgdl(112.4), iob: iob,
            dosingEventual: nil, dosingIOB: nil, dosingCOB: nil,
            tempRate: tempRate, lastLoopCompleted: now.addingTimeInterval(-loopAge),
            suspendThreshold: mgdl(70), closedLoopEnabled: closed,
            recommendedTempRate: nil, lastLoopErrorText: nil, predictionBreakdown: nil,
            retrospectiveCorrectionIsIntegral: false, retrospectiveDiscrepancyCount: 0,
            overrideLabel: overrideLabel)
    }

    // MARK: - Sources

    /// During a loan the numbers are the glance's own strings, so the two can never disagree.
    func testALoanPublishesTheGlancesOwnNumbers() {
        let data = glanceData(overrideLabel: "🏃 70% 140")
        let glance = GlanceViewModel.activeState(data: data, cob: 15.4, now: now)
        let s = GlanceComplicationPublisher.snapshot(loan: data, cob: 15.4, unit: .milligramsPerDeciliter, now: now)

        XCTAssertEqual(s.iobText, glance.iobText)
        XCTAssertEqual(s.cobText, glance.cobText)
        XCTAssertEqual(s.tempText, glance.tempText)
        XCTAssertEqual(s.overrideLabel, glance.overrideLabel)
        XCTAssertEqual(s.bg(at: now), glance.bgText)
        XCTAssertEqual(s.trend(at: now), glance.trendSymbol)
        XCTAssertEqual(s.eventual(at: now), glance.eventualText)
        XCTAssertEqual(s.bgRange, .inRange)
        XCTAssertTrue(s.watchHasPod)
    }

    /// A value the loop has not produced is a dash, not the glance's placeholder string.
    func testAMissingLoanValueIsADash() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(iob: nil, tempRate: nil), cob: nil,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.text([.iob, .cob], at: now), "—U · —g", "the unit stays, so a dash still says what it stands for")
        XCTAssertEqual(s.text(.temp, at: now), "—U/h")
    }

    /// Outside a loan: the phone's context, formatted as the glance formats, and its override.
    func testThePhonesContextIsFormattedAsTheGlance() {
        let context = WatchContext(glucose: mgdl(173), displayGlucoseUnit: .milligramsPerDeciliter, glucoseTrend: .flat,
                                   glucoseDate: now.addingTimeInterval(-60), loopLastRunDate: now.addingTimeInterval(-120),
                                   lastNetTempBasalDose: -0.4, cob: 22.6, iob: 0.04, isClosedLoop: true)
        let override = TemporaryScheduleOverride(context: .custom,
                                                 settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil,
                                                                                   insulinNeedsScaleFactor: 0.7),
                                                 startDate: now.addingTimeInterval(-600), duration: .indefinite,
                                                 enactTrigger: .local, syncIdentifier: UUID())
        let s = GlanceComplicationPublisher.snapshot(phone: context, override: override)

        XCTAssertEqual(s.text(.bg, at: now), "173→")
        XCTAssertEqual(s.text([.iob, .cob], at: now), "0.0U · 23g")
        XCTAssertEqual(s.text(.temp, at: now), "-0.40U/h")
        var nearZero = s
        nearZero.iobText = "-0.0"
        XCTAssertEqual(nearZero.text(.iob, at: now), "0.0U", "a tiny negative IOB is not shown as -0.0")
        XCTAssertEqual(s.overrideLabel, "70%", "no clock in place of a symbol")
        XCTAssertNil(s.overrideSymbol)
        XCTAssertEqual(s.bgRange, .inRange, "coloured as during a loan; the icon says who holds the pod")
        XCTAssertFalse(s.watchHasPod)

        // The phone's suspend threshold sets the low line, as the glance's own rule; 180 the high one.
        let low = WatchContext(glucose: mgdl(78), displayGlucoseUnit: .milligramsPerDeciliter, glucoseTrend: .flat,
                               glucoseDate: now.addingTimeInterval(-60), loopLastRunDate: now.addingTimeInterval(-120),
                               lastNetTempBasalDose: 0, cob: 0, iob: 0, isClosedLoop: true)
        XCTAssertEqual(GlanceComplicationPublisher.snapshot(phone: low, override: nil, suspendThreshold: mgdl(80)).bgRange, .low)
        XCTAssertEqual(GlanceComplicationPublisher.snapshot(phone: low, override: nil).bgRange, .inRange, "70 when unknown")
        XCTAssertEqual(GlanceComplicationPublisher.range(mgdl: 181, suspendThreshold: nil), .high)
    }

    // MARK: - Staleness

    /// As stock's complication: a reading older than 15 min shows a dash, and so does the eventual.
    func testAStaleReadingDashesWithItsEventual() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 16 * 60), cob: 10,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.text([.bg, .eventual], at: now), "— →—")
        XCTAssertNotNil(s.iob(at: now), "the loop's values stand on their own clock")
    }

    /// A frozen IOB on a face with no ring would be read as current; past 15 min it dashes.
    func testTheLoopsValuesDashWhenItsCycleIsOld() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(loopAge: 15.5 * 60), cob: 10,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.text([.iob, .cob], at: now), "—U · —g")
        XCTAssertEqual(s.text(.temp, at: now), "—U/h")
        XCTAssertEqual(s.freshness(at: now), .aging)
    }

    /// Stock's HUD: an open loop always reads fresh, and its ring never schedules a change.
    func testAnOpenLoopRingReadsFresh() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(loopAge: 20 * 60, closed: false), cob: nil,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.freshness(at: now), .fresh)
    }

    func testTheTimelineMarksEachChangeMoment() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 30, loopAge: 120), cob: 10,
                                                     unit: .milligramsPerDeciliter, now: now)
        let moments = s.changeMoments(after: now)
        XCTAssertEqual(moments.count, 4, "loop aging, loop values stale, loop stale, reading stale")
        XCTAssertEqual(s.freshness(at: moments[0]), .aging, "4 min: the ring turns")
        XCTAssertNil(s.iob(at: moments[1]), "13 min: the cycle's values dash")
        XCTAssertNotNil(s.bg(at: moments[1]))
        XCTAssertEqual(s.freshness(at: moments[2]), .stale, "14 min: the ring goes red")
        XCTAssertNil(s.bg(at: moments[3]), "14.5 min: the reading dashes")
    }

    // MARK: - Catalogue

    /// Each shape offers its own options, every one led by the reading and each with its own name.
    func testEachShapeOffersItsOwnOptions() {
        for shape in GlanceOption.Shape.allCases {
            let options = GlanceOption.options(for: shape)
            XCTAssertFalse(options.isEmpty, "\(shape)")
            XCTAssertEqual(Set(options.map(\.title)).count, options.count, "\(shape): names are distinct")
            XCTAssertTrue(options.allSatisfy { $0.values.first == .bg }, "\(shape): the reading leads")
        }
        XCTAssertEqual(GlanceOption.options(for: .corner).map(\.title), ["BG · Age", "BG · IOB", "BG · COB", "BG · IOB · Age", "BG · COB · Age", "BG · IOB · COB"])
        XCTAssertEqual(GlanceOption.options(for: .rectangular).map(\.title), ["Big BG", "BG · Age · IOB · COB", "Glance"])
    }

    /// An option saved for one shape falls back to that shape's first when the slot is another shape.
    func testAnOptionFromAnotherShapeFallsBack() {
        XCTAssertEqual(GlanceOption.chosen("cornerIOB", for: .corner), .cornerIOB)
        XCTAssertEqual(GlanceOption.chosen("cornerIOB", for: .rectangular), .bigBG)
        XCTAssertEqual(GlanceOption.chosen("iob", for: .inline), .inlineAge, "a pre-10-09 preset name falls back")
        XCTAssertEqual(GlanceOption.chosen(nil, for: .circular), .circleAge)
    }

    func testTheSnapshotRoundTripsThroughDefaults() {
        let defaults = UserDefaults(suiteName: "GlanceComplicationTests")!
        defaults.removePersistentDomain(forName: "GlanceComplicationTests")
        let s = GlanceComplicationSnapshot.sample
        s.save(to: defaults)
        XCTAssertEqual(GlanceComplicationSnapshot.load(from: defaults), s)
    }

    /// The confirmation runs count what the widget served, read back by the app.
    func testServedTimelinesAreReadBackAfterADate() {
        let defaults = UserDefaults(suiteName: "GlanceComplicationServed")!
        defaults.removePersistentDomain(forName: "GlanceComplicationServed")
        GlanceComplicationSnapshot.noteServed("iob", at: now.addingTimeInterval(-120), defaults: defaults)
        GlanceComplicationSnapshot.noteServed("bg", at: now.addingTimeInterval(-30), defaults: defaults)
        let served = GlanceComplicationSnapshot.served(after: now.addingTimeInterval(-60), defaults: defaults)
        XCTAssertEqual(served.map(\.metric), ["bg"])
    }

    /// The loop's age reads in whole minutes, with a timeline mark at each, and stops counting at 30.
    func testTheLoopAgeCountsWholeMinutes() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(loopAge: 30), cob: 10,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.loopAge(at: now), "now")
        XCTAssertEqual(s.loopAge(at: now.addingTimeInterval(4 * 60)), "4m")
        XCTAssertEqual(s.loopAge(at: now.addingTimeInterval(45 * 60)), "30m+")
        let marks = s.loopAgeMarks(after: now)
        XCTAssertEqual(marks.count, 30)
        XCTAssertEqual(s.loopAge(at: marks[0]), "1m")
    }

    /// Units label the values; the age and the eventual sit beside the reading, the rest set apart.
    func testValuesAreLabelledByTheirUnits() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 130), cob: 15, unit: .milligramsPerDeciliter, now: now)
        let up = GlucoseTrend.up.symbol
        XCTAssertEqual(s.text(GlanceOption.inlineAll.values, at: now), "106\(up) 2m · 2.3U · 15g")
        XCTAssertEqual(s.text(GlanceOption.cornerIOBAge.values, at: now, tight: true), "106\(up) 2.3U 2m")
        XCTAssertEqual(s.text([.bg, .eventual], at: now), "106\(up) →112")
        XCTAssertEqual(s.text(GlanceOption.inlineAllOverride.values, at: now, capitalised: true),
                       "106\(up) 2m · 2.3U · 15 g", "a slot in capitals spaces the grams, so 15g never reads as 15G")
        XCTAssertEqual(s.text(GlanceOption.circleIOB.bezelValues, at: now), "15g 2m", "no override: the bezel carries what the circle leaves out")
    }

    /// An active override joins the lines that offer it; none, and nothing is drawn for it.
    func testAnOverrideAppearsOnlyWhenActive() {
        let off = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 130), cob: 15, unit: .milligramsPerDeciliter, now: now)
        XCTAssertNil(off.text(.override, at: now))
        let on = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 130, overrideLabel: "🏃 70% 140"), cob: 15,
                                                      unit: .milligramsPerDeciliter, now: now)
        XCTAssertTrue(on.text(GlanceOption.inlineAllOverride.values, at: now).hasSuffix(" · 🏃 70% 140"))
    }

    /// A preset drawn with an Apple symbol: the symbol travels beside the label, which has no clock.
    func testAPresetsAppleSymbolIsCarried() {
        let preset = TemporaryPreset(symbol: PresetSymbol(symbolType: .systemImage, value: "figure.run"), name: "Run",
                                     settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil,
                                                                       insulinNeedsScaleFactor: 0.5),
                                     duration: .indefinite)
        let override = TemporaryScheduleOverride(context: .preset(preset), settings: preset.settings,
                                                 startDate: now.addingTimeInterval(-600), duration: .indefinite,
                                                 enactTrigger: .local, syncIdentifier: UUID())
        let context = WatchContext(glucose: mgdl(120), displayGlucoseUnit: .milligramsPerDeciliter, glucoseTrend: .flat,
                                   glucoseDate: now.addingTimeInterval(-60), loopLastRunDate: now.addingTimeInterval(-120),
                                   lastNetTempBasalDose: 0, cob: 0, iob: 0, isClosedLoop: true)
        let s = GlanceComplicationPublisher.snapshot(phone: context, override: override)
        XCTAssertEqual(s.overrideSymbol, "figure.run")
        XCTAssertEqual(s.overrideLabel, "50%")

        let emoji = TemporaryScheduleOverride(context: .preset(TemporaryPreset(symbol: PresetSymbol(symbolType: .emoji, value: "🏃"),
                                                  name: "Run", settings: preset.settings, duration: .indefinite)),
                                              settings: preset.settings, startDate: now.addingTimeInterval(-600),
                                              duration: .indefinite, enactTrigger: .local, syncIdentifier: UUID())
        XCTAssertNil(WatchLoopManager.overrideSymbol(for: emoji))
        XCTAssertEqual(WatchLoopManager.overrideLabel(for: emoji), "🏃 50%")
    }

    /// A reload is served within a second of the publish that asked for it: still counted.
    func testATimelineServedInTheSameSecondIsCounted() {
        let defaults = UserDefaults(suiteName: "GlanceComplicationServedSubsecond")!
        defaults.removePersistentDomain(forName: "GlanceComplicationServedSubsecond")
        let publish = Date(timeIntervalSince1970: 1_000_000.4)
        GlanceComplicationSnapshot.noteServed("bigBG", at: publish.addingTimeInterval(0.5), defaults: defaults)
        XCTAssertEqual(GlanceComplicationSnapshot.served(after: publish, defaults: defaults).map(\.metric), ["bigBG"])
    }

    /// Big BG's age counts from the reading, and goes with it once the reading dashes.
    func testTheReadingsAgeCountsFromTheReading() {
        let s = GlanceComplicationPublisher.snapshot(loan: glanceData(glucoseAge: 130), cob: 10,
                                                     unit: .milligramsPerDeciliter, now: now)
        XCTAssertEqual(s.bgAge(at: now), "2m")
        XCTAssertEqual(s.bgAge(at: now.addingTimeInterval(16 * 60)), "")
        XCTAssertEqual(s.bgAgeMarks(after: now).first, s.bgDate?.addingTimeInterval(3 * 60))
    }

    // MARK: - Redraw rule

    private func reading(_ mgdl: Double, trend: String = "→", holder: Bool = false, takenAgo: TimeInterval = 0,
                         iob: String = "1.0", at base: Date? = nil) -> GlanceComplicationSnapshot {
        var s = GlanceComplicationSnapshot()
        s.bgText = String(Int(mgdl))
        s.trendSymbol = trend
        s.bgDate = (base ?? now).addingTimeInterval(-takenAgo)
        s.bgStaleAt = s.bgDate?.addingTimeInterval(15 * 60)
        s.iobText = iob
        s.watchHasPod = holder
        return s
    }

    private func offset(_ d: Date?, from base: Date) -> TimeInterval { d.map { $0.timeIntervalSince(base) } ?? -1 }

    /// A reading goes just after its link settles when the last confirmed request is 300.1 s back.
    func testAReadingGoesWhenItsLinkSettles() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(100), at: now.addingTimeInterval(0.4))
        let plan = policy.plan(now: now.addingTimeInterval(0.4), inFront: false, opened: false, sensorLinkUp: now,
                               inLoan: false, lastRenderAt: now.addingTimeInterval(-400))
        XCTAssertEqual(offset(plan?.at, from: now), 1.2, accuracy: 0.001)
    }

    /// An early reading waits inside its link to be 300.1 s after the last confirmed request.
    func testAnEarlyReadingWaitsInsideItsLink() {
        var policy = GlanceReloadPolicy()
        policy.confirmed(at: now.addingTimeInterval(1.2), attached: true)
        let early = now.addingTimeInterval(298.5)
        _ = policy.save(reading(103, at: early), at: early.addingTimeInterval(0.3))
        let plan = policy.plan(now: early.addingTimeInterval(0.3), inFront: false, opened: false, sensorLinkUp: early,
                               inLoan: false, lastRenderAt: now.addingTimeInterval(1.5))
        XCTAssertEqual(offset(plan?.at, from: early), 2.8, accuracy: 0.001, "1.2 + 300.1 - 298.5")
    }

    /// Off a loan the link is the only connected window: a reading too early for it waits for the next one.
    func testOffALoanAReadingTooEarlyForItsLinkWaits() {
        var policy = GlanceReloadPolicy()
        policy.confirmed(at: now.addingTimeInterval(1.2), attached: true)
        let early = now.addingTimeInterval(296.0)
        _ = policy.save(reading(99, at: early), at: early.addingTimeInterval(0.3))
        XCTAssertNil(policy.plan(now: early.addingTimeInterval(0.3), inFront: false, opened: false, sensorLinkUp: early,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(1.5)))
    }

    /// In a loan the pod exchange after the reading is a second connected window.
    func testInALoanThePodExchangeIsASecondWindow() {
        var policy = GlanceReloadPolicy()
        policy.confirmed(at: now.addingTimeInterval(1.2), attached: true)
        let early = now.addingTimeInterval(296.0)
        _ = policy.save(reading(99, at: early), at: early.addingTimeInterval(9))
        let plan = policy.plan(now: early.addingTimeInterval(9), inFront: false, opened: false, sensorLinkUp: early,
                               inLoan: true, lastRenderAt: now.addingTimeInterval(1.5))
        XCTAssertEqual(offset(plan?.at, from: early), 9.0, accuracy: 0.001)
    }

    /// Only a connected, built request starts the period: a draw from opening the app while disconnected doesn't.
    func testOnlyAConfirmedConnectedRequestStartsThePeriod() {
        var policy = GlanceReloadPolicy()
        policy.confirmed(at: now.addingTimeInterval(1.2), attached: true)
        policy.confirmed(at: now.addingTimeInterval(120), attached: false)       // foreground draw
        let next = now.addingTimeInterval(300.5)
        _ = policy.save(reading(110, at: next), at: next.addingTimeInterval(0.3))
        let plan = policy.plan(now: next.addingTimeInterval(0.3), inFront: false, opened: false, sensorLinkUp: next,
                               inLoan: false, lastRenderAt: now.addingTimeInterval(120.5))
        XCTAssertEqual(offset(plan?.at, from: next), 1.2, accuracy: 0.001)
    }

    /// A change outside this cycle's windows waits for the next reading instead of spending its slot.
    func testAChangeBetweenReadingsWaits() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(100, iob: "2.0"), at: now.addingTimeInterval(120))
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(120), inFront: false, opened: false, sensorLinkUp: now,
                                 inLoan: true, lastRenderAt: now.addingTimeInterval(2)))
        XCTAssertTrue(policy.behind(lastRenderAt: now.addingTimeInterval(2)))
    }

    /// In front, any change the face hasn't drawn is requested — an override or an IOB change as well as a reading.
    func testInFrontAnyUnbuiltChangeIsRequested() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(100), at: now)
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(10), inFront: true, opened: true, sensorLinkUp: now,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(2)), "already drawn")
        _ = policy.save(reading(100, iob: "2.0"), at: now.addingTimeInterval(30))
        XCTAssertEqual(policy.plan(now: now.addingTimeInterval(60), inFront: true, opened: false, sensorLinkUp: now,
                                   inLoan: false, lastRenderAt: now.addingTimeInterval(2))?.reason, "free")
    }

    /// A wake publishes many times; while a request awaits its build check, no second one is planned.
    func testOneRequestAtATime() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(100), at: now.addingTimeInterval(1.3))
        let first = policy.plan(now: now.addingTimeInterval(1.3), inFront: false, opened: false, sensorLinkUp: now,
                                inLoan: false, lastRenderAt: now.addingTimeInterval(-400))
        XCTAssertNotNil(first)
        policy.asked(at: now.addingTimeInterval(1.3))
        _ = policy.save(reading(100, iob: "2.0"), at: now.addingTimeInterval(2.0))
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(2.0), inFront: false, opened: false, sensorLinkUp: now,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(-400)), "the first is still out")
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(2.0), inFront: true, opened: false, sensorLinkUp: now,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(-400)), "in front too")
        XCTAssertNotNil(policy.plan(now: now.addingTimeInterval(3.9), inFront: true, opened: false, sensorLinkUp: now,
                                    inLoan: false, lastRenderAt: now.addingTimeInterval(-400)), "after its check")
    }

    /// Connected by timing: the link's first seconds and, in a loan, the pod exchange; not the gap after.
    func testAttachedFollowsTheLinkAndThePodExchange() {
        XCTAssertTrue(GlanceReloadPolicy.attached(at: now.addingTimeInterval(2), sensorLinkUp: now, inLoan: false))
        XCTAssertFalse(GlanceReloadPolicy.attached(at: now.addingTimeInterval(9), sensorLinkUp: now, inLoan: false))
        XCTAssertTrue(GlanceReloadPolicy.attached(at: now.addingTimeInterval(9), sensorLinkUp: now, inLoan: true))
        XCTAssertFalse(GlanceReloadPolicy.attached(at: now.addingTimeInterval(36), sensorLinkUp: now, inLoan: true))
    }

    // MARK: - Fed by the phone (no sensor link on the watch)

    /// With no link of its own the app runs only when the phone's data arrives, and a request made then is free:
    /// any saved change the face has not drawn is asked for at once.
    func testFedByThePhoneAnUnbuiltChangeIsAskedAtOnce() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(140), at: now)
        let plan = policy.plan(now: now, inFront: false, opened: false, sensorLinkUp: nil, inLoan: false,
                               lastRenderAt: now.addingTimeInterval(-300))
        XCTAssertEqual(plan?.reason, "phone")
        XCTAssertEqual(offset(plan?.at, from: now), 0, accuracy: 0.001)
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(3), inFront: false, opened: false, sensorLinkUp: nil,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(0.5)), "drawn since it was saved")
    }

    /// The phone's updates arrive two or three within a second. One that lands while a request is out is asked for
    /// at that request's check, unless the build already drew it.
    func testAChangeDuringARequestIsAskedAtItsCheck() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(140), at: now)
        policy.asked(at: now)
        _ = policy.save(reading(140, iob: "2.0"), at: now.addingTimeInterval(1.0))
        XCTAssertNil(policy.plan(now: now.addingTimeInterval(1.0), inFront: false, opened: false, sensorLinkUp: nil,
                                 inLoan: false, lastRenderAt: now.addingTimeInterval(0.4)), "the first is still out")
        let check = now.addingTimeInterval(GlanceReloadPolicy.renderCheck)
        XCTAssertEqual(policy.plan(now: check, inFront: false, opened: false, sensorLinkUp: nil, inLoan: false,
                                   lastRenderAt: now.addingTimeInterval(0.4))?.reason, "phone", "built before the change")
        XCTAssertNil(policy.plan(now: check, inFront: false, opened: false, sensorLinkUp: nil, inLoan: false,
                                 lastRenderAt: now.addingTimeInterval(1.2)), "built after it")
    }

    /// Nothing is asked at night, in a loan, or while the watch's own sensor link is recent.
    func testThePhoneFeedAsksNothingAtNightInALoanOrWithARecentLink() {
        var policy = GlanceReloadPolicy()
        _ = policy.save(reading(140), at: now)
        let last = now.addingTimeInterval(-300)
        XCTAssertNil(policy.plan(now: now, inFront: false, opened: false, sensorLinkUp: nil, inLoan: false,
                                 lastRenderAt: last, night: true))
        XCTAssertNil(policy.plan(now: now, inFront: false, opened: false, sensorLinkUp: nil, inLoan: true,
                                 lastRenderAt: last))
        XCTAssertNil(policy.plan(now: now, inFront: false, opened: false, sensorLinkUp: now.addingTimeInterval(-120),
                                 inLoan: false, lastRenderAt: last))
        XCTAssertEqual(policy.plan(now: now, inFront: false, opened: false, sensorLinkUp: now.addingTimeInterval(-900),
                                   inLoan: false, lastRenderAt: last)?.reason, "phone")
    }

    // MARK: - The night

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// 2026-12-16 was a Wednesday.
    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 16) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testTheNightRunsPastMidnight() {
        let night = ComplicationNight.fallback
        XCTAssertFalse(night.contains(at(22, 59), calendar: utc))
        XCTAssertTrue(night.contains(at(23), calendar: utc))
        XCTAssertTrue(night.contains(at(3, day: 17), calendar: utc))
        XCTAssertFalse(night.contains(at(7, day: 17), calendar: utc))
        // A night set for Wednesdays only covers Thursday's early hours, not Wednesday's.
        let wednesdays = ComplicationNight(startMinute: 22 * 60, stopMinute: 6 * 60, days: [3])
        XCTAssertTrue(wednesdays.contains(at(2, day: 17), calendar: utc))
        XCTAssertFalse(wednesdays.contains(at(2), calendar: utc))
    }
}
