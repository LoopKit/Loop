//
//  NoPodStartTests.swift
//  WatchAppTests
//
//  The phone says whether its pump has a pod to lend; with none, the idle page greys Start and
//  says why, before any tap.
//

import XCTest
import LoopKit
import LoopCore
@testable import WatchApp

@MainActor
final class NoPodStartTests: XCTestCase {

    func testThePhonesWordOnItsPodSurvivesTheTrip() {
        let context = WatchContext()
        context.pumpHasDevice = false
        XCTAssertEqual(WatchContext(rawValue: context.rawValue)?.pumpHasDevice, false)
        context.pumpHasDevice = true
        XCTAssertEqual(WatchContext(rawValue: context.rawValue)?.pumpHasDevice, true)
        XCTAssertNil(WatchContext(rawValue: WatchContext().rawValue)?.pumpHasDevice, "a phone that does not say")
        context.pumpTitle = "Omnipod DASH"
        XCTAssertEqual(WatchContext(rawValue: context.rawValue)?.pumpTitle, "Omnipod DASH")
    }

    func testStartIsGreyedWithANoteWhileThePhoneHasNoPod() {
        let context = WatchContext()
        context.pumpHasDevice = false
        context.pumpTitle = "Omnipod DASH"
        let note = GlanceViewModel.noPodNote(context)
        XCTAssertEqual(note, "No Omnipod DASH on the iPhone. Pair a new one there first.", "the device named by its pump manager")
        let idle = GlanceViewModel.idleState(context: context, note: note)
        XCTAssertTrue(idle.startUnavailable)
        XCTAssertEqual(idle.idleNote, note)
    }

    func testStartIsOfferedWithAPodOrWhenThePhoneDoesNotSay() {
        let withPod = WatchContext()
        withPod.pumpHasDevice = true
        XCTAssertFalse(GlanceViewModel.idleState(context: withPod).startUnavailable)
        XCTAssertNil(GlanceViewModel.noPodNote(withPod))
        XCTAssertFalse(GlanceViewModel.idleState(context: WatchContext()).startUnavailable)
        XCTAssertFalse(GlanceViewModel.idleState(context: nil).startUnavailable)
    }
}
