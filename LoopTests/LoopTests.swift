//
//  LoopTests.swift
//  LoopTests
//
//  Created by Darin Krauss on 9/18/19.
//  Copyright © 2019 LoopKit Authors. All rights reserved.
//

import XCTest

@testable import Loop

class LoopTests: XCTestCase {
    func testTestFlightExpirationUsesBuildDate() throws {
        let formatter = ISO8601DateFormatter()
        let buildDate = try XCTUnwrap(formatter.date(from: "2026-12-14T16:19:24Z"))
        let expectedExpiration = try XCTUnwrap(formatter.date(from: "2027-03-14T16:19:24Z"))

        XCTAssertEqual(
            AppExpirationAlerter.calculateExpirationDate(
                isTestFlight: true,
                buildDate: buildDate,
                profileExpiration: nil
            ),
            expectedExpiration
        )
    }

    func testTestFlightExpirationIsUnknownWithoutBuildDate() {
        let profileExpiration = Date(timeIntervalSince1970: 0)

        XCTAssertNil(AppExpirationAlerter.calculateExpirationDate(
            isTestFlight: true,
            buildDate: nil,
            profileExpiration: profileExpiration
        ))
    }

    func testNonTestFlightExpirationUsesProvisioningProfile() {
        let profileExpiration = Date(timeIntervalSince1970: 0)

        XCTAssertEqual(
            AppExpirationAlerter.calculateExpirationDate(
                isTestFlight: false,
                buildDate: Date(timeIntervalSince1970: 1),
                profileExpiration: profileExpiration
            ),
            profileExpiration
        )
    }
}

extension XCTestCase {
    
    func waitOnMain(timeout: TimeInterval = 1.0, file: StaticString = #file, function: String = #function, line: UInt = #line) {
        let exp = expectation(description: function)
        var fulfilled = false
        DispatchQueue.main.async {
            fulfilled = true
            exp.fulfill()
        }
        wait(for: [exp], timeout: timeout)
        XCTAssertTrue(fulfilled, "Failed to wait on main in \(function)", file: file, line: line)
    }

}
