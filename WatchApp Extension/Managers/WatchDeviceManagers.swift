//
//  WatchDeviceManagers.swift
//  WatchApp Extension
//
//  The device managers the watch can be passed, by identifier, for managers built from another
//  controller's exported configuration: the device kits `WatchPluginManager` loads.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import LoopKit
import LoopCore

/// By the manager's `pluginIdentifier`, which is what its export carries.
private func watchCGMManagerType(_ identifier: String) -> (CGMManager & DeviceConfigurationSharing).Type? {
    WatchPluginManager.shared.cgmManagerType(withIdentifier: identifier) as? (CGMManager & DeviceConfigurationSharing).Type
}

/// A CGM manager built from another controller's export and this watch's saved `localState`.
func watchCGMManager(adopting configuration: SharedDeviceConfiguration, localState: [String: Any]?) -> CGMManager? {
    watchCGMManagerType(configuration.managerIdentifier)?.init(adopting: configuration, localState: localState)
}

/// A CGM manager restored from its saved `managerIdentifier` and `state`.
func watchCGMManager(rawValue: [String: Any]) -> CGMManager? {
    guard let identifier = rawValue["managerIdentifier"] as? String,
          let rawState = rawValue["state"] as? CGMManager.RawStateValue else { return nil }
    return watchCGMManagerType(identifier)?.init(rawState: rawState)
}

/// What the watch's CGM needs from the user (a code, or the app kept open while it searches); changes
/// reach the manager's status observers.
func watchCGMStatusNote(_ manager: CGMManager?) -> String? {
    manager?.shortStatusNote
}

/// Whether the watch's CGM is searching for its sensor, which on the watch needs the app kept open.
func watchCGMIsSearching(_ manager: CGMManager?) -> Bool {
    manager?.isSearchingForSensor == true
}

/// Whether the watch's CGM reports a valid sensor session, as every CGM manager does in its status; true when
/// the watch has no CGM. The kit says what is missing in its status note; `LoanControl` decides what it stops.
func watchCGMHasSensorSession(_ manager: CGMManager?) -> Bool {
    manager?.cgmManagerStatus.hasValidSensorSession ?? true
}

/// Whether the phone's reading is known to come from a sensor other than the one the watch's CGM reads: after
/// the phone moves to a new sensor, its latest reading is still the old sensor's.
func watchCGMReadingIsFromAnotherSensor(_ manager: CGMManager?, readingDeviceName: String?) -> Bool {
    guard let name = watchCGMSensorName(manager), let readingDeviceName else { return false }
    return name != readingDeviceName
}

func watchCGMSensorName(_ manager: CGMManager?) -> String? {
    manager?.cgmManagerStatus.device?.name
}

/// When the watch last had a link to the sensor, readings or not.
func watchCGMLastConnection(_ manager: CGMManager?) -> Date? {
    manager?.cgmManagerStatus.lastCommunicationDate
}

extension DeviceManager {
    /// What the watch saves, as stock saves a manager: `managerIdentifier` and `state`.
    var watchRawValue: [String: Any] {
        ["managerIdentifier": pluginIdentifier, "state": rawState]
    }
}
