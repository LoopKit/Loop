//
//  UserDefaults+Loop.swift
//  Loop
//
//  Copyright © 2018 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit


extension UserDefaults {
    private enum Key: String {
        case legacyPumpManagerState = "com.loopkit.Loop.PumpManagerState"
        case legacyCGMManagerState = "com.loopkit.Loop.CGMManagerState"
        case legacyServicesState = "com.loopkit.Loop.ServicesState"
        case loopNotRunningNotifications = "com.loopkit.Loop.loopNotRunningNotifications"
        case inFlightAutomaticDose = "com.loopkit.Loop.inFlightAutomaticDose"
        case favoriteFoods = "com.loopkit.Loop.favoriteFoods"
        case automationHistory = "com.loopkit.Loop.automationHistory"
        case showsActivityPresets = "com.loopkit.Loop.showsActivityPresets"
        case sharesExerciseData = "com.loopkit.Loop.sharesExerciseData"
        case versionHistory = "com.loopkit.Loop.versionHistory"
        case pumpGap = "com.loopkit.Loop.pumpGap"
    }

    var pumpGap: PumpGap {
        get {
            return data(forKey: Key.pumpGap.rawValue).flatMap { try? JSONDecoder().decode(PumpGap.self, from: $0) } ?? PumpGap()
        }
        set {
            set(try? JSONEncoder().encode(newValue), forKey: Key.pumpGap.rawValue)
        }
    }

    /// Newest first: "<first launch, ISO 8601> <build description>".
    var versionHistory: [String] {
        return stringArray(forKey: Key.versionHistory.rawValue) ?? []
    }

    func recordLaunchedVersion(_ build: String, at date: Date = Date(), limit: Int = 10) {
        var history = versionHistory
        if let newest = history.first, newest.split(separator: " ", maxSplits: 1).last.map(String.init) == build {
            return
        }
        history.insert("\(ISO8601DateFormatter().string(from: date)) \(build)", at: 0)
        set(Array(history.prefix(limit)), forKey: Key.versionHistory.rawValue)
    }

    var legacyPumpManagerRawValue: PumpManager.RawValue? {
        get {
            return dictionary(forKey: Key.legacyPumpManagerState.rawValue)
        }
    }
    func clearLegacyPumpManagerRawValue() {
        set(nil, forKey: Key.legacyPumpManagerState.rawValue)
    }


    var legacyCGMManagerRawValue: CGMManager.RawValue? {
        get {
            return dictionary(forKey: Key.legacyCGMManagerState.rawValue)
        }
    }

    func clearLegacyCGMManagerRawValue() {
        set(nil, forKey: Key.legacyCGMManagerState.rawValue)
    }

    var legacyServicesState: [Service.RawStateValue] {
        get {
            return array(forKey: Key.legacyServicesState.rawValue) as? [[String: Any]] ?? []
        }
    }

    func clearLegacyServicesState() {
        set(nil, forKey: Key.legacyServicesState.rawValue)
    }

    var inFlightAutomaticDose: AutomaticDoseRecommendation? {
        get {
            let decoder = JSONDecoder()
            guard let data = object(forKey: Key.inFlightAutomaticDose.rawValue) as? Data else {
                return nil
            }
            return try? decoder.decode(AutomaticDoseRecommendation.self, from: data)
        }
        set {
            do {
                if let newValue = newValue {
                    let encoder = JSONEncoder()
                    let data = try encoder.encode(newValue)
                    set(data, forKey: Key.inFlightAutomaticDose.rawValue)
                } else {
                    set(nil, forKey: Key.inFlightAutomaticDose.rawValue)
                }
            } catch {
                assertionFailure("Unable to encode AutomaticDoseRecommendation")
            }
        }
    }

    var loopNotRunningNotifications: [StoredLoopNotRunningNotification] {
        get {
            let decoder = JSONDecoder()
            guard let data = object(forKey: Key.loopNotRunningNotifications.rawValue) as? Data else {
                return []
            }
            return (try? decoder.decode([StoredLoopNotRunningNotification].self, from: data)) ?? []
        }
        set {
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(newValue)
                set(data, forKey: Key.loopNotRunningNotifications.rawValue)
            } catch {
                assertionFailure("Unable to encode Loop not running notification")
            }
        }
    }
    
    var favoriteFoods: [StoredFavoriteFood] {
        get {
            let decoder = JSONDecoder()
            guard let data = object(forKey: Key.favoriteFoods.rawValue) as? Data else {
                return []
            }
            return (try? decoder.decode([StoredFavoriteFood].self, from: data)) ?? []
        }
        set {
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(newValue)
                set(data, forKey: Key.favoriteFoods.rawValue)
            } catch {
                assertionFailure("Unable to encode stored favorite foods")
            }
        }
    }

    var automationHistory: [AutomationHistoryEntry] {
        get {
            let decoder = JSONDecoder()
            guard let data = object(forKey: Key.automationHistory.rawValue) as? Data else {
                return []
            }
            return (try? decoder.decode([AutomationHistoryEntry].self, from: data)) ?? []
        }
        set {
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(newValue)
                set(data, forKey: Key.automationHistory.rawValue)
            } catch {
                assertionFailure("Unable to encode automation history")
            }
        }
    }

    var showsActivityPresets: Bool {
        get {
            object(forKey: Key.showsActivityPresets.rawValue) as? Bool ?? true
        }
        set {
            set(newValue, forKey: Key.showsActivityPresets.rawValue)
        }
    }

    var sharesExerciseData: Bool {
        get {
            bool(forKey: Key.sharesExerciseData.rawValue)
        }
        set {
            set(newValue, forKey: Key.sharesExerciseData.rawValue)
        }
    }
}
