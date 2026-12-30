//
//  PumpStatusHUDViewTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
import LoopKitUI
@testable import LoopUI

@MainActor
final class PumpStatusHUDViewTests: XCTestCase {

    private struct Highlight: DeviceStatusHighlight {
        var localizedMessage = "Signal Loss"
        var imageName = "exclamationmark.circle.fill"
        var state = DeviceStatusHighlightState.critical
    }

    /// The status bar as the status screen leaves it before asking a pump manager for its view: the placeholder
    /// from the nib is gone.
    private func makeStatusBar() -> StatusBarHUDView {
        let statusBar = StatusBarHUDView(frame: CGRect(x: 0, y: 0, width: 375, height: 100))
        statusBar.removePumpManagerProvidedView()
        return statusBar
    }

    /// A pump added while a highlight is up, such as "Add Pump" or a signal loss, hands over a view that can't be
    /// shown yet. Nothing else holds that view, and it has to be there when the highlight clears.
    func testPumpViewAddedUnderAHighlightIsShownWhenTheHighlightClears() throws {
        let statusBar = makeStatusBar()
        let pumpStatusHUD = try XCTUnwrap(statusBar.pumpStatusHUD)
        pumpStatusHUD.presentStatusHighlight(Highlight())

        autoreleasepool {
            statusBar.addPumpManagerProvidedHUDView(BaseHUDView(frame: .zero))
        }
        pumpStatusHUD.presentStatusHighlight(nil)

        let pumpView = try XCTUnwrap(pumpStatusHUD.pumpManagerProvidedHUD)
        XCTAssertNotNil(pumpView.superview)
        XCTAssertFalse(pumpView.isHidden)
    }

    /// With no pump there is no pump view, and a highlight clearing has nothing to put back.
    func testHighlightClearsWithNoPumpView() throws {
        let statusBar = makeStatusBar()
        let pumpStatusHUD = try XCTUnwrap(statusBar.pumpStatusHUD)
        pumpStatusHUD.presentStatusHighlight(Highlight())

        pumpStatusHUD.presentStatusHighlight(nil)

        XCTAssertNil(pumpStatusHUD.pumpManagerProvidedHUD)
    }

    /// A removed pump's view doesn't come back when a highlight clears.
    func testRemovedPumpViewStaysRemovedWhenTheHighlightClears() throws {
        let statusBar = makeStatusBar()
        let pumpStatusHUD = try XCTUnwrap(statusBar.pumpStatusHUD)
        let pumpView = BaseHUDView(frame: .zero)
        statusBar.addPumpManagerProvidedHUDView(pumpView)
        XCTAssertNotNil(pumpView.superview)

        statusBar.removePumpManagerProvidedView()
        pumpStatusHUD.presentStatusHighlight(Highlight())
        pumpStatusHUD.presentStatusHighlight(nil)

        XCTAssertNil(pumpView.superview)
        XCTAssertNil(pumpStatusHUD.pumpManagerProvidedHUD)
    }
}
