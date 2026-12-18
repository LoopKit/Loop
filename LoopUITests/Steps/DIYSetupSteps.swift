import CucumberSwift
import LoopUITestingKit
import XCTest

/// Steps for DIY alert presentation: several in-app alerts at once, retraction while shown,
/// and the app taking taps once alerts are gone.
func diyAlertSteps() {
    When("I issue CGM Simulator alerts") { _, step in
        let cgm = CGMManagerScreen(app: app)
        cgm.tapIssueAlertsCell()
        for row in step.dataTable!.rows {
            cgm.issueAlert(alertName: row[0])
        }
    }

    When("I close the CGM Simulator") { _, _ in
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
        if back.waitForExistence(timeout: 3) { back.tap() }
        let done = app.navigationBars["CGM Simulator"].buttons["Done"]
        for _ in 0..<3 where !done.waitForExistence(timeout: 2) {
            let first = app.navigationBars.buttons.element(boundBy: 0)
            if first.exists { first.tap() }
        }
        if done.exists { done.tap() }
    }

    Then(/^alert "(.*)" displays within (\d+) seconds$/) { matches, _ in
        let alert = app.alerts[String(matches.1)]
        XCTAssert(alert.waitForExistence(timeout: Double(matches.2)!), "alert \(matches.1) didn't display")
    }

    When(/^I acknowledge alert "(.*)"$/) { matches, _ in
        let alert = app.alerts[String(matches.1)]
        XCTAssert(alert.waitForExistence(timeout: 10), "alert \(matches.1) isn't showing")
        alert.buttons.element(boundBy: 0).tap()
        XCTAssert(alert.waitForNonExistence(timeout: 10), "alert \(matches.1) stayed after acknowledging")
    }

    Then(/^alert "(.*)" dismisses on its own within (\d+) seconds$/) { matches, _ in
        let alert = app.alerts[String(matches.1)]
        XCTAssert(alert.waitForNonExistence(timeout: Double(matches.2)!), "alert \(matches.1) wasn't retracted")
    }

    When(/^I acknowledge these alerts within (\d+) seconds$/) { matches, step in
        // XCUITest can't reliably say which of two stacked alerts a tap lands on, so record every
        // title seen and keep tapping until none are left.
        let expected = Set(step.dataTable!.rows.map { $0[0] })
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(Double(matches.1)!)
        var taps = 0
        while Date() < deadline, taps < 2 * expected.count + 2 {
            guard app.alerts.firstMatch.waitForExistence(timeout: 5) else {
                if seen.isSuperset(of: expected) { break } else { continue }
            }
            // Alerts presented together reach the accessibility tree a moment apart.
            sleep(1)
            let alerts = app.alerts.allElementsBoundByIndex
            let titles = alerts.map { $0.staticTexts.element(boundBy: 0).label }
            seen.formUnion(titles)
            let target = alerts.first { $0.buttons.element(boundBy: 0).isHittable }
            let tapped = target?.staticTexts.element(boundBy: 0).label
            if let tapped { seen.insert(tapped) }
            Swift.print("ALERT-ACK \(Date().formatted(date: .omitted, time: .standard)) showing \(titles), tapping \(tapped ?? "none")")
            target?.buttons.element(boundBy: 0).tap()
            taps += 1
            sleep(1)
        }
        XCTAssert(seen.isSuperset(of: expected), "alerts never shown: \(expected.subtracting(seen).sorted())")
        XCTAssertTrue(seen.isSubset(of: expected), "unexpected alerts: \(seen.subtracting(expected).sorted())")
        XCTAssertFalse(app.alerts.firstMatch.exists, "an alert is still showing")
    }

    Then("no alert displays") { _, _ in
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 3), "unexpected alert: \(app.alerts.firstMatch.label)")
    }

    Then("the app takes taps") { _, _ in
        app.buttons["statusTableViewControllerSettingsButton"].tap()
        let settings = app.navigationBars["Settings"]
        XCTAssert(settings.waitForExistence(timeout: 5), "Settings didn't open; something is covering the app")
        settings.buttons["Done"].tap()
        XCTAssert(settings.waitForNonExistence(timeout: 5), "Settings didn't close")
    }
}

/// DIY Loop's onboarding skip sets therapy settings only; Tidepool's also adds the simulators.
/// Adds the CGM and pump simulators from the status HUD so scenarios start from the same place.
func addSimulatorDevices() {
    dismissAlarmsAlerts()
    addDevice(hud: "glucoseHUDView", plugin: "MockCGMManager", title: "CGM Simulator")
    addDevice(hud: "pumpHUDView", plugin: "MockPumpManager", title: "Pump Simulator")
    useSineCurveGlucose()
    turnOnClosedLoop()
}

/// A new CGM Simulator has no glucose model and reads every 5 minutes. Use a sine curve of 100 ± 10 mg/dL,
/// at or below the correction range DIY's skip sets (105-110), as Tidepool's scenarios expect,
/// with an hour of backfill so Loop has recent glucose straight away.
private func useSineCurveGlucose() {
    let cgm = CGMManagerScreen(app: app)
    let navigationBar = NavigationBar(app: app)
    app.descendants(matching: .any).matching(identifier: "glucoseHUDView").firstMatch.tap()
    app.buttons["Simulator Settings"].tap()

    cgm.tapSineCurveCell()
    cgm.tapBaseGlucoseCell()
    cgm.setSingleTextField(glucose: "100")
    navigationBar.tapBackButton()
    cgm.tapAmplitudeCell()
    cgm.setSingleTextField(glucose: "10")
    navigationBar.tapBackButton()
    navigationBar.tapBackButton()

    // A tap while the list is still scrolling can land on a neighbouring row.
    let backfill = app.cells["cell_BackfillGlucose"].firstMatch
    var opened = false
    for _ in 0..<3 where !opened {
        for _ in 0..<4 where !(backfill.exists && backfill.isHittable) {
            app.swipeUp()
        }
        sleep(1)
        backfill.tap()
        opened = app.pickerWheels.firstMatch.waitForExistence(timeout: 5)
        if !opened { navigationBar.tapBackButton() }
    }
    XCTAssert(opened, "Backfill Glucose picker didn't open")
    cgm.setTimeValue(hours: "1", minutes: "0")
    navigationBar.tapSaveButton()
    let done = app.navigationBars["CGM Simulator"].buttons["Done"]
    for _ in 0..<3 where !done.waitForExistence(timeout: 2) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists { back.tap() }
    }
    if done.exists { done.tap() }
}

/// DIY's skip leaves closed loop off; Tidepool's turns it on.
private func turnOnClosedLoop() {
    app.buttons["Settings"].tap()
    let toggle = app.descendants(matching: .any).matching(identifier: "settingsViewClosedLoopToggle").switches.firstMatch
    XCTAssert(toggle.waitForExistence(timeout: 10), "closed loop toggle missing")
    if toggle.value as? String == "0" {
        toggle.tap()
    }
    app.navigationBars["Settings"].buttons["Done"].tap()
}

/// The Turn On Alarms alert can be presented more than once at launch.
func dismissAlarmsAlerts() {
    let alarmsAlert = app.alerts["Turn On Alarms"]
    var attempts = 0
    while alarmsAlert.waitForExistence(timeout: attempts == 0 ? 10 : 2), attempts < 4 {
        alarmsAlert.buttons["Close"].tap()
        attempts += 1
    }
}

private func addDevice(hud: String, plugin: String, title: String) {
    let hudView = app.descendants(matching: .any).matching(identifier: hud).firstMatch
    XCTAssert(hudView.waitForExistence(timeout: 30), "\(hud) missing")
    hudView.tap()

    let item = app.descendants(matching: .any).matching(identifier: "pluginPickerItem-\(plugin)").firstMatch
    // The simulators are listed last, below the fold.
    for _ in 0..<5 where !(item.exists && item.isHittable) {
        app.swipeUp()
    }
    XCTAssert(item.waitForExistence(timeout: 10), "\(plugin) not offered in the plugin picker")
    item.tap()

    let done = app.navigationBars[title].buttons["Done"]
    if done.waitForExistence(timeout: 10) {
        done.tap()
    }
}

/// DIY's glucose alarms are on by default and can show over the alert a scenario waits for.
/// Acknowledges them, printing each one so the report still shows it.
let diyGlucoseAlarmTitles: Set = ["Low Glucose", "Urgent Low Glucose", "High Glucose", "Predicted Low Glucose"]

func waitForAlert(titled expected: String?, timeout: TimeInterval) {
    let deadline = Date().addingTimeInterval(timeout)
    let recommended = app.staticTexts["staticText_RecommendedBolus"].firstMatch
    let glucose = app.descendants(matching: .any).matching(identifier: "glucoseHUDView").firstMatch
    while Date() < deadline {
        guard app.alerts.firstMatch.waitForExistence(timeout: min(10, max(1, deadline.timeIntervalSinceNow))) else {
            // Shows whether the recommendation changed while the alert was awaited.
            Swift.print("ALERT-WAIT \(Date().formatted(date: .omitted, time: .standard)) \(Int(deadline.timeIntervalSinceNow))s left: recommended=\(recommended.exists ? recommended.label : "-") cgm=\(glucose.exists ? (glucose.value as? String ?? "") : "-")")
            continue
        }
        // Alarms can stack over the awaited alert, which can appear in the tree at any moment. An alert
        // bound by index can then resolve to the awaited one, whose "OK" the interruption handler's tap
        // on the alarm uncovers and the original tap dismisses. Query the alarm by its title instead.
        let shown = app.alerts.allElementsBoundByIndex.map { ($0, $0.staticTexts.element(boundBy: 0).label) }
        if let (_, title) = shown.first(where: { diyGlucoseAlarmTitles.contains($0.1) && $0.1 != expected }) {
            let ok = app.alerts.matching(NSPredicate(format: "label == %@", title)).firstMatch.buttons["OK"]
            if ok.isHittable {
                Swift.print("DIY-ALARM acknowledged \"\(title)\" while waiting for \"\(expected ?? "")\"; showing \(shown.map(\.1))")
                ok.tap()
                sleep(1)
                continue
            }
        }
        if let (match, title) = shown.first(where: { $0.1 == expected }), ProcessInfo.processInfo.environment["probeBolusAlert"] == "1" {
            Swift.print("PROBE expected alert \"\(title)\" shown; acknowledging it to probe")
            match.buttons.element(boundBy: 0).tap()
            probeBolusScreenAlert()
        }
        if shown.contains(where: { !diyGlucoseAlarmTitles.contains($0.1) || $0.1 == expected }) { return }
        sleep(1)
    }
    if ProcessInfo.processInfo.environment["probeBolusAlert"] == "1" { probeBolusScreenAlert() }
}

/// Diagnostic for DIYLOOP-224: does the bolus screen still present its own alerts?
/// A bolus over the maximum goes through BolusEntryViewModel.presentAlert.
private func probeBolusScreenAlert() {
    let field = app.textFields["textField_Bolus"]
    guard field.exists else { Swift.print("PROBE no bolus field"); return }
    field.tap()
    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "9")
    dismissKeyboard()
    app.buttons["button_bolusAction"].tap()
    let shown = app.alerts.firstMatch.waitForExistence(timeout: 10)
    let title = shown ? app.alerts.firstMatch.staticTexts.element(boundBy: 0).label : "none"
    Swift.print("PROBE \(Date().formatted(date: .omitted, time: .standard)) over-maximum bolus alert: \(title)")
}

/// The Siri sheet shows on every fresh install of DIY Loop.
func dismissSiriPrompt() {
    let springBoard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let dontAllow = springBoard.buttons["Don’t Allow"]
    if springBoard.staticTexts.matching(NSPredicate(format: "label CONTAINS 'with Siri'")).firstMatch.waitForExistence(timeout: 5) {
        dontAllow.tap()
    }
}

/// Builds without the Critical Alerts entitlement ask for AlarmKit access after notifications.
func allowAlarms() {
    let springBoard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let prompt = springBoard.alerts.containing(NSPredicate(format: "label CONTAINS[c] 'alarm'")).firstMatch
    if prompt.waitForExistence(timeout: 10) {
        prompt.buttons["Allow"].tap()
    }
}
