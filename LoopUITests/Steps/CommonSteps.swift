//
//  CommonSteps.swift
//  TidepoolSupport
//
//  Created by Petr Žywczok on 18.11.2024.
//

import CucumberSwift
import LoopUITestingKit
import XCTest

func commonSteps() {
    let systemSettingsScreen = SystemSettingsScreen(app: app)
    let onboardingScreen = OnboardingScreen(app: app)
    
    // MARK: Preconditions
    
    Given("app is launched") { _, _ in
        app.launch()
    }
    
    Given("app is launched and intialy setup") { _, _ in
        app.launch()
        dismissSiriPrompt()
        for _ in 1...3 {
            onboardingScreen.tapForDurationWelcomTitle()
            if onboardingScreen.skipOnboardingAlertExists {
                onboardingScreen.tapConfirmSkipOnboarding()
                break
            }
        }
        onboardingScreen.allowNotifications()
        allowAlarms()
        onboardingScreen.allowCriticalAlerts()
        onboardingScreen.dontAllowHelthKitAuthorization()
        addSimulatorDevices()
    }
    
    // MARK: Actions
    
    When("I switch to tidepool loop app") { _, _ in
        app.activate()
    }
    
    When("I return to tidepool loop app") { _, _ in
        systemSettingsScreen.tapReturnToTidepoolButton(appName: appName)
    }
    
    When(/^I change orientation to (Landscape|Portrait)$/) { matches, _ in
        XCUIDevice.shared.orientation =
            matches.1 == "Landscape" ? UIDeviceOrientation.landscapeRight : UIDeviceOrientation.portrait
    }
    
    When("I restart the app") { _, _ in
        app.terminate()
        app.launch()
	}

    When(/^I wait for (.*) (second[s]?|minute[s]?)$/) { matches, userInfo in
        let waitSeconds = matches.2.contains("second") ? Int(matches.1)! : Int(matches.1)! * 60
        let expectation = XCTestExpectation(description: "Wait for \(waitSeconds) seconds")
        print("Starting wait for: \(waitSeconds) seconds")
        
        var counter = 0
        var timer: Timer?
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            counter += 1
            print("Waited for: \(counter)/\(waitSeconds) seconds")
            if counter >= waitSeconds {
                timer?.invalidate()
                expectation.fulfill()
            }
        }
        userInfo.testCase!.executionTimeAllowance = TimeInterval(waitSeconds + 2)
        let result = XCTWaiter.wait(for: [expectation], timeout: TimeInterval(waitSeconds + 2))
        timer?.invalidate()
        print("Wait complete")
        XCTAssertEqual(result, .completed, "Wait did not complete successfully")
    }
}

/// Taps the button above the keyboard, stepping through any Next fields until Done dismisses it.
/// The page's footer is hidden while the keyboard covers it.
/// DIY Loop's keyboard Done buttons have no identifier, and the carb amount field has none at all:
/// there the keyboard stays up and the next step works around it.
func dismissKeyboard() {
    let doneButton = app.buttons["button_KeyboardDone"]
    let nextButton = app.buttons["button_KeyboardNext"]
    for _ in 1...3 {
        if doneButton.waitForExistence(timeout: 2) {
            doneButton.tap()
            return
        }
        if let diyDone = keyboardAccessoryDoneButton() {
            diyDone.tap()
            return
        }
        guard nextButton.exists else { break }
        nextButton.tap()
    }
}

/// Taps a button in the carb and bolus screens' glass action area by coordinate, near its bottom edge.
/// With a notice showing, an element tap can land on the notice instead of the button.
func tapActionAreaButton(_ identifier: String) {
    let button = app.buttons[identifier]
    XCTAssert(button.waitForExistence(timeout: 5), "\(identifier) does not exist")
    // The food type field's emoji input isn't a keyboard to XCUITest, but it covers the footer.
    let keyboardDone = app.buttons["button_KeyboardDone"]
    if !button.isHittable && keyboardDone.exists { keyboardDone.tap() }
    let frame = button.frame
    button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.0))
        .withOffset(CGVector(dx: 0, dy: -min(34, frame.height / 2)))
        .tap()
}

private func keyboardAccessoryDoneButton() -> XCUIElement? {
    let keyboard = app.keyboards.firstMatch
    guard keyboard.exists else { return nil }
    let top = keyboard.frame.minY
    return app.buttons.matching(identifier: "Done").allElementsBoundByIndex.first {
        $0.isHittable && $0.frame.maxY <= top && $0.frame.maxY > top - 80
    }
}
