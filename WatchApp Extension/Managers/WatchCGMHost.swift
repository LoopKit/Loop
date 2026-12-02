//
//  WatchCGMHost.swift
//  WatchApp Extension
//
//  Reads the phone's CGM directly, when the phone's CGM manager shares its configuration: the
//  watch builds its own manager from that export, keeps it across launches and stores its
//  readings beside the phone's.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopCore
import os.log
import WatchKit

@MainActor
@Observable
final class WatchCGMHost {
    static let shared = WatchCGMHost()

    @ObservationIgnored
    private let log = OSLog(category: "WatchCGMHost")

    /// The manager's `managerIdentifier`, `state`, and the export it was built from.
    @ObservationIgnored
    @PersistedProperty(key: "WatchCGMManager")
    private var rawManager: [String: Any]?

    @ObservationIgnored
    private(set) var cgmManager: CGMManager?
    @ObservationIgnored
    private var builtFrom: [String: Any]?

    /// For the sensor page.
    private(set) var isReadingDirectly = false
    private(set) var sensorName: String?
    private(set) var statusNote: String?
    private(set) var lastConnection: Date?
    private(set) var isSearchingForSensor = false

    /// Told when the CGM starts or stops searching for its sensor.
    @ObservationIgnored
    var searchDidChange: ((Bool) -> Void)?
    /// The CGM's alerts now showing on the watch.
    @ObservationIgnored
    private var standingAlerts: Set<Alert.Identifier> = []

    private init() {
        if let raw = rawManager, let manager = watchCGMManager(rawValue: raw) {
            builtFrom = raw["builtFrom"] as? [String: Any]
            install(manager)
        }
    }

    private func updateStatusNote() {
        isReadingDirectly = cgmManager != nil
        sensorName = watchCGMSensorName(cgmManager)
        statusNote = watchCGMStatusNote(cgmManager)
        lastConnection = watchCGMLastConnection(cgmManager)
        let searching = watchCGMIsSearching(cgmManager)
        if searching != isSearchingForSensor {
            isSearchingForSensor = searching
            searchDidChange?(searching)
        }
    }

    /// The phone's context arrived. Builds a manager when its export names a different sensor or code,
    /// and lets go of the sensor when the phone stopped sharing.
    func update(from context: WatchContext) {
        guard let raw = context.cgmConfiguration, let configuration = SharedDeviceConfiguration(rawValue: raw) else {
            if cgmManager != nil {
                log.default("The phone stopped sharing its CGM; letting go of the sensor")
                remove()
            }
            return
        }
        if cgmManager != nil, let builtFrom, (builtFrom as NSDictionary).isEqual(to: configuration.state) {
            return
        }
        guard let manager = watchCGMManager(adopting: configuration, localState: nil) else {
            log.default("The phone's CGM (%{public}@) can't be read from the watch", configuration.managerIdentifier)
            return
        }
        log.default("CGM manager built from the phone's configuration (%{public}@)", configuration.managerIdentifier)
        remove()
        builtFrom = configuration.state
        install(manager)
        save(manager)
    }

    /// Takes the person's acknowledgement of an alert the watch's CGM raised.
    func alertResponder(for managerIdentifier: String) -> AlertResponder? {
        cgmManager?.pluginIdentifier == managerIdentifier ? cgmManager : nil
    }

    private func install(_ manager: CGMManager) {
        manager.cgmManagerDelegate = self
        manager.addStatusObserver(self, queue: .main)
        cgmManager = manager
        updateStatusNote()
    }

    private func remove() {
        guard let previous = cgmManager else { return }
        // It has no delegate to withdraw them through once it is let go.
        standingAlerts.forEach(WatchAlertPresenter.retract)
        standingAlerts = []
        previous.cgmManagerDelegate = nil
        previous.removeStatusObserver(self)
        Task { await previous.delete() }
        cgmManager = nil
        builtFrom = nil
        rawManager = nil
        updateStatusNote()
        LoopDataManager.shared.directGlucoseDidEnd()
    }

    private func save(_ manager: CGMManager) {
        var raw = manager.watchRawValue
        raw["builtFrom"] = builtFrom
        rawManager = raw
    }
}

/// Its `cgmManager(_:didUpdate:)`, below, serves as delegate and as status observer: the search and the note
/// change without the manager's state changing, and reach only status observers.
extension WatchCGMHost: CGMManagerStatusObserver {}

extension WatchCGMHost: CGMManagerDelegate {
    func startDateToFilterNewData(for manager: CGMManager) async -> Date? {
        LoopDataManager.shared.glucoseStore?.latestGlucose?.startDate
    }

    func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) async {
        switch readingResult {
        case .newData(let samples):
            log.default("Direct reading: %d sample(s)", samples.count)
            LoopDataManager.shared.addDirectGlucose(samples)
        case .error(let error):
            log.error("CGM reading error: %{public}@", String(describing: error))
        case .unreliableData:
            LoopDataManager.shared.directGlucoseUnreliable()
        case .noData:
            break
        }
    }

    nonisolated func cgmManager(_ manager: CGMManager, hasNew events: [PersistedCgmEvent]) async {}

    /// The phone owns the sensor; a manager passed its configuration lets go when the phone stops sharing.
    nonisolated func cgmManagerWantsDeletion(_ manager: CGMManager) async {}

    func cgmManagerDidUpdateState(_ manager: CGMManager) async {
        guard manager === cgmManager else { return }
        save(manager)
        updateStatusNote()
    }

    nonisolated func credentialStoragePrefix(for manager: CGMManager) -> String {
        "com.loopkit.Loop.WatchCGMHost"
    }

    nonisolated func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        Task { @MainActor in
            guard manager === cgmManager else { return }
            updateStatusNote()
        }
    }

    nonisolated func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {
        os_log("%{public}@ %{public}@", log: OSLog(category: "WatchCGMDevice"), type: .default, String(describing: type), message)
        completion?(nil)
    }

    nonisolated func deviceManager(_ manager: DeviceManager, recordAnalyticsEvent name: String, properties: [AnyHashable: Any]?) {}

    // The kit decides what it raises on a watch: what the person has to do here, such as accept a pairing
    // request. The sensor's own alerts are the phone's. With Loop on screen the status note says it.
    func issueAlert(_ alert: Alert) async {
        guard WKApplication.shared().applicationState != .active else {
            log.default("Alert from the watch's CGM with Loop on screen, not shown: %{public}@", alert.identifier.value)
            return
        }
        log.default("Alert from the watch's CGM: %{public}@", alert.identifier.value)
        standingAlerts.insert(alert.identifier)
        WatchAlertPresenter.present(alert)
    }

    func retractAlert(identifier: Alert.Identifier) async {
        standingAlerts.remove(identifier)
        WatchAlertPresenter.retract(identifier)
    }

    nonisolated func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }

    nonisolated func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {}
}
