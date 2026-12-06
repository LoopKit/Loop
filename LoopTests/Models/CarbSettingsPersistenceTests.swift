import XCTest
import Combine
import LoopCore
@testable import Loop

final class CarbSettingsPersistenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "CarbSettingsTests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testExistingInstallWithoutOverridesKeepsDefaultLimits() {
        XCTAssertEqual(defaults.carbEntryLimits.warningGrams, 99)
        XCTAssertEqual(defaults.carbEntryLimits.maximumGrams, 250)
    }

    func testExistingCustomLimitsAreReadFromOriginalKey() throws {
        defaults.set(["warningGrams": 30.5, "maximumGrams": 60.9], forKey: "com.loopkit.Loop.carbEntryLimits")
        XCTAssertEqual(defaults.carbEntryLimits, try XCTUnwrap(CarbEntryLimits(warningGrams: 30.5, maximumGrams: 60.9)))
    }

    func testSavingLimitsPersistsBothFieldsTogether() throws {
        let limits = try XCTUnwrap(CarbEntryLimits(warningGrams: 30.5, maximumGrams: 60.9))
        defaults.carbEntryLimits = limits
        let reloadedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        XCTAssertEqual(reloadedDefaults.carbEntryLimits, limits)
        XCTAssertEqual(reloadedDefaults.dictionary(forKey: "com.loopkit.Loop.carbEntryLimits") as? [String: Double],
                       ["warningGrams": 30.5, "maximumGrams": 60.9])
    }

    func testInvalidPersistedPairFallsBackTogetherRatherThanMixingThresholds() {
        defaults.set(["warningGrams": 70.0, "maximumGrams": 60.0], forKey: "com.loopkit.Loop.carbEntryLimits")
        XCTAssertEqual(defaults.carbEntryLimits, .defaults)
    }

    func testMissingPersistedMaximumFallsBackToDefaults() {
        defaults.set(["warningGrams": 30.0], forKey: "com.loopkit.Loop.carbEntryLimits")
        XCTAssertEqual(defaults.carbEntryLimits, .defaults)
    }

    func testMissedMealPreferencePreservesExistingKeyAndDefault() throws {
        XCTAssertFalse(defaults.missedMealNotificationsEnabled)
        defaults.set(true, forKey: "com.loopkit.Loop.MissedMealNotificationsEnabled")
        XCTAssertTrue(defaults.missedMealNotificationsEnabled)
        defaults.missedMealNotificationsEnabled = false
        XCTAssertFalse(try XCTUnwrap(UserDefaults(suiteName: suiteName)).missedMealNotificationsEnabled)
    }

    func testLimitChangeNotifiesOnlyAfterCompletePairIsAvailable() throws {
        let limits = try XCTUnwrap(CarbEntryLimits(warningGrams: 30, maximumGrams: 60))
        var receivedLimits: [CarbEntryLimits] = []
        let observer = NotificationCenter.default.publisher(for: .carbSettingsDidChange, object: defaults).sink { [defaults] _ in
            receivedLimits.append(defaults!.carbEntryLimits)
        }
        defer { observer.cancel() }
        defaults.carbEntryLimits = limits
        defaults.carbEntryLimits = limits
        XCTAssertEqual(receivedLimits, [limits])
    }
}
