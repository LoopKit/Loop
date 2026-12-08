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
    }

    func testStartIsGreyedWithANoteWhileThePhoneHasNoPod() {
        let context = WatchContext()
        context.pumpHasDevice = false
        let note = GlanceViewModel.noPodNote(context)
        XCTAssertNotNil(note)
        XCTAssertTrue(note?.contains("Pair a new pod") == true)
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
