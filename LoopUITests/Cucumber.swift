//
//  Cucumber.swift
//  TidepoolSupport
//
//  Created by Petr Žywczok on 28.11.2024.
//

import Foundation
import LoopUITestingKit
import XCTest
import CucumberSwift


let app = XCUIApplication(bundleIdentifier: ProcessInfo.processInfo.environment["bundleIdentifier"]!)
let systemSettings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
let springBoard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

var appName: String = ""

/// Tidepool scenarios that don't apply to a default DIY build. Naming a tag in the `tags` env runs it anyway.
let diySkippedTags = [
    "Onboarding": "Tidepool's prescription onboarding; DIY onboarding has no prescription",
    "SimpleBolus": "needs SIMPLE_BOLUS_CALCULATOR_ENABLED, off in DIY builds",
    "SimpleMeal": "needs SIMPLE_BOLUS_CALCULATOR_ENABLED, off in DIY builds",
    "LOOP-1713": "chart navigation is gated by SIMPLE_BOLUS_CALCULATOR_ENABLED, off in DIY builds",
    "LOOP-1605": "toggles the iOS Critical Alerts switch; DIY builds without that entitlement use AlarmKit",
    "LOOP-1765": "DIY has no fixed Workout preset; it has activity presets instead",
    "LOOP-1766": "TODO: DIY's onboarding skip sets no pre-meal range, so there is no Pre-Meal card; needs a setup step",
    "LOOP-2115": "TODO: sets the Pre-Meal range from its preset card, which DIY shows only once a pre-meal range exists",
    "LOOP-5272": "TODO: the setup's glucose history near 100 makes retrospective correction dip a constant 75 just under the 75 limit, so Loop rightly recommends nothing; needs a setup without that history",
    "LOOP-1768": "expects Temp Basal rows; DIY's default dosing strategy is automatic bolus",
    "LOOP-1601": "HUD shows HIGH/LOW only with CGM_MANAGER_CATEGORIZE_GLUCOSE_RANGE_ENABLED, off in DIY builds",
]

extension Cucumber: @retroactive StepImplementation {
    
    public var bundle: Bundle {
        class ThisBundle {}
        return Bundle(for: ThisBundle.self)
    }
    
    public func shouldRunWith(scenario: Scenario?, tags: [String]) -> Bool {
        if let only = ProcessInfo.processInfo.environment["tags"], !only.isEmpty {
            let wanted = Set(only.split(separator: ",").map(String.init))
            return !wanted.isDisjoint(with: tags)
        }
        if let skipped = tags.first(where: { diySkippedTags[$0] != nil }) {
            Swift.print("DIY-SKIP \(scenario?.title ?? "") @\(skipped): \(diySkippedTags[skipped]!)")
            return false
        }
        return true
    }

    public func setupSteps() {
        BeforeScenario { scenario in
            if !scenario.tags.isEmpty {
                Swift.print(scenario.tags.map { "@\($0)" }.joined(separator: " "))
            }
            Swift.print("Scenario: \(scenario.title)")
            appName = ProcessInfo.processInfo.environment["appName"] ?? "Loop"
            resetApp()
        }
        
        alertSteps()
        diyAlertSteps()
        basalRatesSteps()
        bolusSteps()
        carbsEntrySteps()
        carbRatiosSteps()
        cGMManagerSteps()
        commonSteps()
        correctionRangeCarbRatiosSteps()
        glucoseSafetyLimitSteps()
        homeSteps()
        insulinDeliverySteps()
        insulinModelSensitivitySteps()
        notificationSteps()
        onboardingSteps()
        presetsSteps()
        pumpManagerSteps()
        settingsSteps()
        systemSettingsSteps()
        therapySettingsSteps()
    }
}

/// Reinstalls Loop through Scripts/regression/uitest-host.py, which runs simctl on the host.
func resetApp() {
    app.terminate()
    let port = ProcessInfo.processInfo.environment["uitestHostPort"] ?? "8765"
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/reset")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    var status = 0
    // The runner's first connections to the host time out for several seconds after launch, so retry.
    for attempt in 1...8 where status == 0 {
        if attempt > 1 { sleep(5) }
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        done.wait()
    }
    if status != 200 { XCTFail("uitest-host reset failed with status \(status)") }
}
