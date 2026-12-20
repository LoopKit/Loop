//
//  DeviceDataManager.swift
//  Naterade
//
//  Created by Nathan Racklyeft on 8/30/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved.
//

import HealthKit
@preconcurrency import LoopKit
import LoopKitUI
import struct SwiftUI.AnyView
import LoopCore
import LoopTestingKit
import UserNotifications
import Combine
import LoopKit

public enum DemoError: LocalizedError {
    case CommsError
}

@MainActor
protocol LoopControl {
    var lastLoopCompleted: Date? { get }
    var automatedTreatmentState: AutomatedTreatmentState? { get }
    func cancelActiveTempBasal(for reason: CancelActiveTempBasalReason) async throws
    func loop() async
}

protocol ActiveServicesProvider {
    var activeServices: [Service] { get }
}

protocol ActiveStatefulPluginsProvider {
    var activeStatefulPlugins: [StatefulPluggable] { get }
}


protocol UploadEventListener {
    func triggerUpload(for triggeringType: RemoteDataType)
}

@MainActor
final class DeviceDataManager {

    private let log = DiagnosticLog(category: "DeviceDataManager")

    let pluginManager: PluginManager
    weak var alertManager: AlertManager!
    let bluetoothProvider: BluetoothProvider
    weak var onboardingManager: OnboardingManager?

    /// Remember the launch date of the app for diagnostic reporting
    private let launchDate = Date()

    /// The last error recorded by a device manager
    private(set) var lastError: (date: Date, error: Error)?

    var deviceLog: PersistentDeviceLog

    // MARK: - App-level responsibilities

    private var alertPresenter: AlertPresenter
    
    private var deliveryUncertaintyAlertManager: DeliveryUncertaintyAlertManager?

    let glucoseAlertManager: GlucoseAlertManager
    
    @Published var cgmHasValidSensorSession: Bool

    private var cgmDeviceModel: String?

    @Published var pumpIsAllowingAutomation: Bool

    private var lastCGMLoopTrigger: Date = .distantPast

    var closedLoopDisallowedLocalizedDescription: String? {
        if !cgmHasValidSensorSession {
            return NSLocalizedString("Closed Loop requires an active CGM Sensor Session", comment: "The description text for the looping enabled switch cell when closed loop is not allowed because the sensor is inactive")
        } else if !pumpIsAllowingAutomation {
            return NSLocalizedString("Your pump is delivering a manual temporary basal rate.", comment: "The description text for the looping enabled switch cell when closed loop is not allowed because the pump is delivering a manual temp basal.")
        } else {
            return nil
        }
    }

    lazy private var cancellables = Set<AnyCancellable>()
    
    lazy var allowedInsulinTypes: [InsulinType] = {
        var allowed = InsulinType.allCases
        if !FeatureFlags.fiaspInsulinModelEnabled {
            allowed.remove(.fiasp)
        }
        if !FeatureFlags.lyumjevInsulinModelEnabled {
            allowed.remove(.lyumjev)
        }
        if !FeatureFlags.afrezzaInsulinModelEnabled {
            allowed.remove(.afrezza)
        }
        if !FeatureFlags.apidraInsulinModelEnabled {
            allowed.remove(.apidra)
        }

        for insulinType in InsulinType.allCases {
            if !insulinType.pumpAdministerable {
                allowed.remove(insulinType)
            }
        }

        return allowed
    }()

    private var cgmStalenessMonitor: CGMStalenessMonitor

    var deviceWhitelist = DeviceWhitelist()

    // MARK: - CGM

    var cgmManager: CGMManager? {
        didSet {
            setupCGM()

            if cgmManager?.pluginIdentifier != oldValue?.pluginIdentifier {
                if let cgmManager = cgmManager {
                    analyticsServicesManager.cgmWasAdded(identifier: cgmManager.pluginIdentifier)
                } else {
                    analyticsServicesManager.cgmWasRemoved()
                }
            }

            NotificationCenter.default.post(name: .CGMManagerChanged, object: self, userInfo: nil)
            rawCGMManager = cgmManager?.rawValue
            UserDefaults.appGroup?.clearLegacyCGMManagerRawValue()
        }
    }

    @PersistedProperty(key: "CGMManagerState")
    var rawCGMManager: CGMManager.RawValue?

    // MARK: - Pump

    var pumpManager: PumpManager? {
        didSet {
            // If the current CGMManager is a PumpManager, we clear it out.
            if cgmManager is PumpManagerUI {
                cgmManager = nil
            }

            if pumpManager?.pluginIdentifier != oldValue?.pluginIdentifier {
                if let pumpManager = pumpManager {
                    analyticsServicesManager.pumpWasAdded(identifier: pumpManager.pluginIdentifier)
                } else {
                    analyticsServicesManager.pumpWasRemoved()
                }
            }

            setupPump()

            NotificationCenter.default.post(name: .PumpManagerChanged, object: self, userInfo: nil)

            rawPumpManager = pumpManager?.rawValue
            UserDefaults.appGroup?.clearLegacyPumpManagerRawValue()
        }
    }

    @PersistedProperty(key: "PumpManagerState")
    var rawPumpManager: PumpManager.RawValue?

    // MARK: - Watch

    var smartwatchManager: SmartwatchManagerUI? {
        didSet {
            // Restoring at launch starts from nil, so this only fires on removal or replacement.
            if let oldValue, smartwatchManager.map({ ($0 as AnyObject) !== (oldValue as AnyObject) }) ?? true {
                tearDownWatch(oldValue)
            }
            setupWatch()
            NotificationCenter.default.post(name: .SmartwatchManagerChanged, object: self, userInfo: nil)
            rawSmartwatchManager = smartwatchManager?.rawValue
        }
    }

    @PersistedProperty(key: "SmartwatchManagerState")
    var rawSmartwatchManager: SmartwatchManager.RawValue?

    
    var doseEnactor = DoseEnactor()
    
    // MARK: Stores
    let carbStore: CarbStore
    let doseStore: DoseStore
    let glucoseStore: GlucoseStore
    let doseMetadataStore: DoseMetadataStore

    private let healthStore: HKHealthStore
    private let cacheStore: PersistenceController
    private let cgmEventStore: CgmEventStore

    /// All the HealthKit types to be read by stores
    private var readTypes: Set<HKSampleType> {
        var readTypes: Set<HKSampleType> = []

        if FeatureFlags.observeHealthKitCarbSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.carbType)
        }
        if FeatureFlags.observeHealthKitDoseSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.insulinQuantityType)
        }
        if FeatureFlags.observeHealthKitGlucoseSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.glucoseType)
        }

        readTypes.insert(HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier.sleepAnalysis)!)

        return readTypes
    }
    
    /// All the HealthKit types to be shared by stores
    private var shareTypes: Set<HKSampleType> {
        return Set([
            HealthKitSampleStore.glucoseType,
            HealthKitSampleStore.carbType,
            HealthKitSampleStore.insulinQuantityType,
        ])
    }

    var sleepDataSharingDenied: Bool {
        return healthStore.authorizationStatus(for: HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier.sleepAnalysis)!) == .sharingDenied
    }

    // MARK: Services

    private var analyticsServicesManager: AnalyticsServicesManager
    private var uploadEventListener: UploadEventListener
    private var activeServicesProvider: ActiveServicesProvider

    // MARK: Misc Managers

    private let settingsManager: SettingsManager
    private let crashRecoveryManager: CrashRecoveryManager
    private let activeStatefulPluginsProvider: ActiveStatefulPluginsProvider

    private(set) var pumpManagerHUDProvider: HUDProvider?

    public private(set) var displayGlucosePreference: DisplayGlucosePreference

    private(set) var loopControl: LoopControl

    private weak var displayGlucoseUnitBroadcaster: DisplayGlucoseUnitBroadcaster?

    /// `smartwatchManager`'s delegate. Created after a watch manager may have been
    /// restored at launch, so the manager is handed to it once it's set.
    weak var smartwatchManagerHost: SmartwatchManagerHost? {
        didSet {
            smartwatchManager?.smartwatchManagerDelegate = smartwatchManagerHost
            smartwatchManagerHost?.refresh()
        }
    }

    init(pluginManager: PluginManager,
         deviceLog: PersistentDeviceLog,
         alertManager: AlertManager,
         settingsManager: SettingsManager,
         healthStore: HKHealthStore,
         carbStore: CarbStore,
         doseStore: DoseStore,
         glucoseStore: GlucoseStore,
         cgmEventStore: CgmEventStore,
         uploadEventListener: UploadEventListener,
         crashRecoveryManager: CrashRecoveryManager,
         loopControl: LoopControl,
         analyticsServicesManager: AnalyticsServicesManager,
         activeServicesProvider: ActiveServicesProvider,
         activeStatefulPluginsProvider: ActiveStatefulPluginsProvider,
         bluetoothProvider: BluetoothProvider,
         alertPresenter: AlertPresenter,
         cacheStore: PersistenceController,
         localCacheDuration: TimeInterval,
         displayGlucosePreference: DisplayGlucosePreference,
         displayGlucoseUnitBroadcaster: DisplayGlucoseUnitBroadcaster
    ) {

        self.pluginManager = pluginManager
        self.deviceLog = deviceLog
        self.alertManager = alertManager
        self.glucoseAlertManager = GlucoseAlertManager(alertIssuer: alertManager,
                                                       displayGlucosePreference: displayGlucosePreference)
        alertManager.addAlertSoundVendor(managerIdentifier: GlucoseAlertManager.managerIdentifier,
                                         soundVendor: self.glucoseAlertManager)
        alertManager.playsThroughSilent = { [weak glucoseAlertManager = self.glucoseAlertManager] alert in
            alert.identifier.managerIdentifier == GlucoseAlertManager.managerIdentifier &&
                glucoseAlertManager?.playsThroughSilent(for: alert.identifier.alertIdentifier) == true
        }
        alertManager.soundsUntilAcknowledged = { [weak glucoseAlertManager = self.glucoseAlertManager] alert in
            alert.identifier.managerIdentifier == GlucoseAlertManager.managerIdentifier &&
                glucoseAlertManager?.soundsUntilAcknowledged(for: alert.identifier.alertIdentifier) == true
        }
        self.settingsManager = settingsManager
        self.healthStore = healthStore
        self.carbStore = carbStore
        self.doseStore = doseStore
        self.glucoseStore = glucoseStore
        self.doseMetadataStore = DoseMetadataStore(store: cacheStore, expireAfter: localCacheDuration)
        self.cgmEventStore = cgmEventStore
        self.loopControl = loopControl
        self.analyticsServicesManager = analyticsServicesManager
        self.bluetoothProvider = bluetoothProvider
        self.alertPresenter = alertPresenter
        self.cacheStore = cacheStore
        self.crashRecoveryManager = crashRecoveryManager
        self.activeStatefulPluginsProvider = activeStatefulPluginsProvider
        self.uploadEventListener = uploadEventListener
        self.activeServicesProvider = activeServicesProvider
        self.displayGlucosePreference = displayGlucosePreference
        self.displayGlucoseUnitBroadcaster = displayGlucoseUnitBroadcaster

        cgmStalenessMonitor = CGMStalenessMonitor()
        cgmStalenessMonitor.delegate = glucoseStore

        cgmHasValidSensorSession = false
        pumpIsAllowingAutomation = true

        alertManager.alertStore.delegate = self
        carbStore.delegate = self
        doseStore.delegate = self
        glucoseStore.delegate = self
        cgmEventStore.delegate = self
        doseStore.insulinDeliveryStore.delegate = self

        Task {
            await cgmStalenessMonitor.checkCGMStaleness()
        }

        setupPump()
        setupCGM()
    }

    func instantiateDeviceManagers() {
        if let pumpManagerRawValue = rawPumpManager ?? UserDefaults.appGroup?.legacyPumpManagerRawValue {
            if let restoredPumpManager = pumpManagerFromRawValue(pumpManagerRawValue) {
                pumpManager = restoredPumpManager
                // Update lastPumpEventsReconciliation on DoseStore
                if let lastSync = pumpManager?.lastSync {
                    Task {
                        try? await doseStore.addPumpEvents([], lastReconciliation: lastSync)
                    }
                }
                if let status = pumpManager?.status {
                    updatePumpIsAllowingAutomation(status: status)
                }
            } else {
                // We have saved pump state, but its plugin couldn't be instantiated in this build (e.g.
                // the app was built without that pump manager plugin). Do NOT assign pumpManager = nil —
                // that fires the didSet, which writes rawPumpManager = nil and DELETES the persisted
                // PumpManagerState, permanently losing the pod pairing/session keys. Leave the saved
                // state on disk so a build that includes the plugin can restore it on a later launch.
                log.error("Saved pump manager plugin unavailable; preserving persisted PumpManagerState for a future launch")
            }
        } else {
            pumpManager = nil
        }

        if let cgmManagerRawValue = rawCGMManager ?? UserDefaults.appGroup?.legacyCGMManagerRawValue {
            if let restoredCGMManager = cgmManagerFromRawValue(cgmManagerRawValue) {
                cgmManager = restoredCGMManager
            } else if pumpManagerTypeFromRawValue(cgmManagerRawValue) != nil {
                // Handle case of PumpManager providing CGM
                cgmManager = pumpManager as? CGMManager
            } else {
                // Saved CGM state exists but its plugin couldn't be instantiated in this build. Don't
                // assign cgmManager = nil — that would delete the persisted CGMManagerState (same
                // footgun as the pump path above). Preserve it for a future launch with the plugin.
                log.error("Saved CGM manager plugin unavailable; preserving persisted CGMManagerState for a future launch")
            }
        }

        if let smartwatchManagerRawValue = rawSmartwatchManager {
            if let restoredSmartwatchManager = smartwatchManagerFromRawValue(smartwatchManagerRawValue) {
                smartwatchManager = restoredSmartwatchManager
            } else {
                // As for the pump and CGM: keep the saved state for a build that includes the plugin.
                log.error("Saved watch manager plugin unavailable; preserving persisted SmartwatchManagerState for a future launch")
            }
        }
    }

    var availablePumpManagers: [PumpManagerDescriptor] {
        var pumpManagers = pluginManager.availablePumpManagers + availableStaticPumpManagers
        
        pumpManagers = pumpManagers.filter({ pumpManager in
            guard !deviceWhitelist.pumpDevices.isEmpty else {
                return true
            }
            
            return deviceWhitelist.pumpDevices.contains(pumpManager.identifier)
        })
        
        return pumpManagers
    }

    func setupPumpManager(withIdentifier identifier: String, initialSettings settings: PumpManagerSetupSettings, prefersToSkipUserInteraction: Bool) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManager>, Error> {
        switch setupPumpManagerUI(withIdentifier: identifier, initialSettings: settings, prefersToSkipUserInteraction: prefersToSkipUserInteraction) {
        case .failure(let error):
            return .failure(error)
        case .success(let success):
            switch success {
            case .userInteractionRequired(let viewController):
                return .success(.userInteractionRequired(viewController))
            case .createdAndOnboarded(let pumpManagerUI):
                return .success(.createdAndOnboarded(pumpManagerUI))
            }
        }
    }

    struct UnknownPumpManagerIdentifierError: Error {}

    func setupPumpManagerUI(withIdentifier identifier: String, initialSettings settings: PumpManagerSetupSettings, prefersToSkipUserInteraction: Bool = false) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManagerUI>, Error> {
        guard let pumpManagerUIType = pumpManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownPumpManagerIdentifierError())
        }

        let result = pumpManagerUIType.setupViewController(initialSettings: settings, bluetoothProvider: bluetoothProvider, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures, prefersToSkipUserInteraction: prefersToSkipUserInteraction, allowedInsulinTypes: allowedInsulinTypes)
        
        if case .createdAndOnboarded(let pumpManagerUI) = result {
            pumpManagerOnboarding(didCreatePumpManager: pumpManagerUI)
            pumpManagerOnboarding(didOnboardPumpManager: pumpManagerUI)
        }

        return .success(result)
    }
    
    public func saveUpdatedBasalRateSchedule(_ basalRateSchedule: BasalRateSchedule) {
        var therapySettings = self.settingsManager.therapySettings
        therapySettings.basalRateSchedule = basalRateSchedule
        self.saveCompletion(therapySettings: therapySettings)
    }

    public func pumpManagerTypeByIdentifier(_ identifier: String) -> PumpManagerUI.Type? {
        return pluginManager.getPumpManagerTypeByIdentifier(identifier) ?? staticPumpManagersByIdentifier[identifier]
    }

    private func pumpManagerTypeFromRawValue(_ rawValue: [String: Any]) -> PumpManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        if let pumpManager = pumpManagerTypeByIdentifier(managerIdentifier) {
            return pumpManager
        }

        /// The pumpManager was not found for managerIdentifier. If this was for an "Omnipod" (OmniKit) or
        /// "Omnipod-DASH" (OmniBLE), have the universal "Omni" pumpManager (OmnipodKit) handle instead.
        let OmniStr = "Omni"
        if managerIdentifier.hasPrefix(OmniStr) {
            return pumpManagerTypeByIdentifier(OmniStr)
        }

        return nil
    }

    func pumpManagerFromRawValue(_ rawValue: [String: Any]) -> PumpManagerUI? {
        guard let rawState = rawValue["state"] as? PumpManager.RawStateValue,
            let Manager = pumpManagerTypeFromRawValue(rawValue)
            else {
                return nil
        }

        return Manager.init(rawState: rawState) as? PumpManagerUI
    }
    
    func checkPumpDataAndLoop() async {
        guard !crashRecoveryManager.pendingCrashRecovery else {
            self.log.default("Loop paused pending crash recovery acknowledgement.")
            return
        }

        self.log.default("Asserting current pump data")
        guard let pumpManager = pumpManager else {
            // Run loop, even if pump is missing, to ensure stored dosing decision
            await self.loopControl.loop()
            return
        }

        let _ = await pumpManager.ensureCurrentPumpData()
        await self.loopControl.loop()
    }


    /// An active high temp basal (greater than the basal schedule) is cancelled when the CGM data is unreliable.
    private func receivedUnreliableCGMReading() async {
        guard case .tempBasal(let tempBasal) = pumpManager?.status.basalDeliveryState else {
            return
        }

        guard let scheduledBasalRate = settingsManager.settings.basalRateSchedule?.value(at: tempBasal.startDate),
              tempBasal.unitsPerHour > scheduledBasalRate else
        {
            return
        }

        // Cancel active high temp basal
        try? await loopControl.cancelActiveTempBasal(for: .unreliableCGMData)
    }

    private func processCGMReadingResult(_ manager: CGMManager, readingResult: CGMReadingResult) async -> Bool {
        var storedNewGlucose = false
        switch readingResult {
        case .newData(let values):
            do {
                let storedSamples = try await glucoseStore.addGlucoseSamples(values)
                storedNewGlucose = !storedSamples.isEmpty
                analyticsServicesManager.didStoreGlucose(storedSamples)
            } catch {
                log.error("Unable to store glucose: %{public}@", String(describing: error))
            }
            if !values.isEmpty {
                self.cgmStalenessMonitor.cgmGlucoseSamplesAvailable(values)
                // GlucoseAlertManager owns the decision based on the
                // active CGM's providesOwnGlucoseAlerts flag and the
                // user's override; we just hand it the samples.
                await self.glucoseAlertManager.evaluate(samples: values)
            }
        case .unreliableData:
            await self.receivedUnreliableCGMReading()
        case .noData:
            break
        case .error(let error):
            self.setLastError(error: error)
        }
        updatePumpManagerBLEHeartbeatPreference()
        return storedNewGlucose
    }

    var availableCGMManagers: [CGMManagerDescriptor] {
        var availableCGMManagers = pluginManager.availableCGMManagers + availableStaticCGMManagers
        if let pumpManagerAsCGMManager = pumpManager as? CGMManager {
            let identifier = pumpManagerAsCGMManager.pluginIdentifier
            let manufacturer = pluginManager.pluginBundle(forIdentifier: identifier)?.object(forInfoDictionaryKey: LoopPluginBundleKey.deviceManufacturer.rawValue) as? String
            availableCGMManagers.append(
                CGMManagerDescriptor(
                    identifier: identifier,
                    localizedTitle: pumpManagerAsCGMManager.localizedTitle,
                    manufacturer: manufacturer,
                    image: (type(of: pumpManagerAsCGMManager) as? CGMManagerUI.Type)?.pickerImage
                )
            )
        }
        
        availableCGMManagers = availableCGMManagers.filter({ cgmManager in
            guard !deviceWhitelist.cgmDevices.isEmpty else {
                return true
            }
            
            return deviceWhitelist.cgmDevices.contains(cgmManager.identifier)
        })

        return availableCGMManagers
    }

    func setupCGMManager(withIdentifier identifier: String, prefersToSkipUserInteraction: Bool = false) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManager>, Error> {
        if let cgmManager = setupCGMManagerFromPumpManager(withIdentifier: identifier) {
            return .success(.createdAndOnboarded(cgmManager))
        }

        switch setupCGMManagerUI(withIdentifier: identifier, prefersToSkipUserInteraction: prefersToSkipUserInteraction) {
        case .failure(let error):
            return .failure(error)
        case .success(let success):
            switch success {
            case .userInteractionRequired(let viewController):
                return .success(.userInteractionRequired(viewController))
            case .createdAndOnboarded(let cgmManagerUI):
                return .success(.createdAndOnboarded(cgmManagerUI))
            }
        }
    }

    struct UnknownCGMManagerIdentifierError: Error {}

    fileprivate func setupCGMManagerUI(withIdentifier identifier: String, prefersToSkipUserInteraction: Bool) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManagerUI>, Error> {
        guard let cgmManagerUIType = cgmManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownCGMManagerIdentifierError())
        }

        let result = cgmManagerUIType.setupViewController(bluetoothProvider: bluetoothProvider, displayGlucosePreference: displayGlucosePreference, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures, prefersToSkipUserInteraction: prefersToSkipUserInteraction)
        if case .createdAndOnboarded(let cgmManagerUI) = result {
            cgmManagerOnboarding(didCreateCGMManager: cgmManagerUI)
            cgmManagerOnboarding(didOnboardCGMManager: cgmManagerUI)
        }

        return .success(result)
    }

    var availableSmartwatchManagers: [SmartwatchManagerDescriptor] {
        pluginManager.availableSmartwatchManagers
    }

    struct UnknownSmartwatchManagerIdentifierError: Error {}

    /// The plugin's setup view for a new watch manager. The manager is kept and
    /// connected to the host once the plugin creates it.
    func smartwatchSetupView(withIdentifier identifier: String) -> Swift.Result<AnyView, Error> {
        guard let smartwatchManagerUIType = pluginManager.getSmartwatchManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownSmartwatchManagerIdentifierError())
        }
        let view = smartwatchManagerUIType.setupView(didCreate: { [weak self] smartwatchManager in
            self?.smartwatchManagerCreated(smartwatchManager)
        })
        return .success(view)
    }

    func smartwatchManagerFromRawValue(_ rawValue: [String: Any]) -> SmartwatchManagerUI? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String,
              let rawState = rawValue["state"] as? SmartwatchManager.RawStateValue,
              let Manager = pluginManager.getSmartwatchManagerTypeByIdentifier(managerIdentifier)
        else {
            return nil
        }

        return Manager.init(rawState: rawState)
    }

    public func cgmManagerTypeByIdentifier(_ identifier: String) -> CGMManagerUI.Type? {
        return pluginManager.getCGMManagerTypeByIdentifier(identifier) ?? staticCGMManagersByIdentifier[identifier] as? CGMManagerUI.Type
    }

    public func setupCGMManagerFromPumpManager(withIdentifier identifier: String) -> CGMManager? {
        guard identifier == pumpManager?.pluginIdentifier, let cgmManager = pumpManager as? CGMManager else {
            return nil
        }

        // We have a pump that is a CGM!
        self.cgmManager = cgmManager
        return cgmManager
    }
    
    private func cgmManagerTypeFromRawValue(_ rawValue: [String: Any]) -> CGMManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        return cgmManagerTypeByIdentifier(managerIdentifier)
    }

    func cgmManagerFromRawValue(_ rawValue: [String: Any]) -> CGMManagerUI? {
        guard let rawState = rawValue["state"] as? CGMManager.RawStateValue,
            let Manager = cgmManagerTypeFromRawValue(rawValue)
            else {
                return nil
        }

        return Manager.init(rawState: rawState) as? CGMManagerUI
    }
    
    func checkDeliveryUncertaintyState() {
        if let pumpManager = pumpManager, pumpManager.status.deliveryIsUncertain {
            Task {
                await self.deliveryUncertaintyAlertManager?.showAlert()
            }
        }
    }

    func getHealthStoreAuthorization(_ completion: @escaping (HKAuthorizationRequestStatus) -> Void) {
        healthStore.getRequestStatusForAuthorization(toShare: shareTypes, read: readTypes) { (authorizationRequestStatus, _) in
            completion(authorizationRequestStatus)
        }
    }

    /// The sharing (write) authorization status for a HealthKit type.
    ///
    /// HealthKit only exposes share/write authorization. Read authorization is
    /// intentionally hidden by the system for privacy, so there is no equivalent
    /// accessor for read access.
    func healthKitSharingStatus(for type: HKObjectType) -> HKAuthorizationStatus {
        healthStore.authorizationStatus(for: type)
    }
    
    // Get HealthKit authorization for all of the stores
    func authorizeHealthStore(_ completion: @escaping (HKAuthorizationRequestStatus) -> Void) {
        // Authorize all types at once for simplicity
        healthStore.requestAuthorization(toShare: shareTypes, read: readTypes) { (success, error) in
            Task { @MainActor in
                if success {
                    self.healthStoreAuthorizationIsDetermined()
                }
                self.getHealthStoreAuthorization(completion)
            }
        }
    }

    /// Tells the HealthKit-backed stores that authorization has been requested, so they start
    /// their HealthKit queries and refresh the preferred glucose unit.
    func healthStoreAuthorizationIsDetermined() {
        carbStore.hkSampleStore?.authorizationIsDetermined()
        doseStore.hkSampleStore?.authorizationIsDetermined()
        glucoseStore.hkSampleStore?.authorizationIsDetermined()
    }

    private func refreshCGM() async {
        guard let cgmManager = cgmManager else {
            return
        }

        let result = await cgmManager.fetchNewDataIfNeeded()

        let storedNewGlucose = await self.processCGMReadingResult(cgmManager, readingResult: result)

        // A heartbeat/refresh triggers a CGM check; only loop if that check produced a new value
        // AND we haven't looped in the last 4.2 min. Both conditions matter:
        //  - Requiring a new value stops the heartbeat dosing on a stale reading when it fires
        //    between CGM readings (and, via the store's syncID dedup, stops the push path and this
        //    path both firing on the same reading — whichever stores it first loops).
        //  - Keeping the interval floor stops a fast CGM (or the irregular ~2 min heartbeat) from
        //    looping more often than once per ~5 min, matching the push path's rate limit.
        let lastLoopCompleted = self.loopControl.lastLoopCompleted
        if storedNewGlucose, lastLoopCompleted == nil || lastLoopCompleted!.timeIntervalSinceNow < -.minutes(4.2) {
            self.log.default("Triggering Loop from refreshCGM() — new glucose stored")
            await self.checkPumpDataAndLoop()
        }
    }

    func refreshDeviceData() async {
        await refreshCGM()

        guard let pumpManager = self.pumpManager, pumpManager.isOnboarded else {
            return
        }

        await pumpManager.ensureCurrentPumpData()
    }

    var isGlucoseValueStale: Bool {
        guard let latestGlucoseDataDate = glucoseStore.latestGlucose?.startDate else { return true }

        return Date().timeIntervalSince(latestGlucoseDataDate) > LoopCoreConstants.inputDataRecencyInterval
    }
}

private extension DeviceDataManager {
    func setupCGM() {
        cgmManager?.cgmManagerDelegate = self
        reportPluginInitializationComplete()

        glucoseStore.managedDataInterval = cgmManager?.managedDataInterval
        glucoseStore.healthKitStorageDelay = cgmManager.map{ type(of: $0).healthKitStorageDelay } ?? 0

        updatePumpManagerBLEHeartbeatPreference()
        if let cgmManager = cgmManager {
            alertManager?.addAlertResponder(managerIdentifier: cgmManager.pluginIdentifier,
                                            alertResponder: cgmManager)
            alertManager?.addAlertSoundVendor(managerIdentifier: cgmManager.pluginIdentifier,
                                              soundVendor: cgmManager)
            cgmHasValidSensorSession = cgmManager.cgmManagerStatus.hasValidSensorSession

            analyticsServicesManager.identifyCGMType(cgmManager.pluginIdentifier)
            cgmDeviceModel = cgmManager.cgmManagerStatus.device?.model
            analyticsServicesManager.identifyCGMModel(cgmDeviceModel)
        }
        // Refresh the GlucoseAlertManager's view of whether the active
        // CGM does its own alerting. No active CGM ⇒ treat as "no
        // native alerts" so Loop alerts stay on.
        glucoseAlertManager.cgmProvidesOwnAlerts = cgmManager?.providesOwnGlucoseAlerts ?? false

        if let cgmManagerUI = cgmManager as? CGMManagerUI {
            displayGlucoseUnitBroadcaster?.addDisplayGlucoseUnitObserver(cgmManagerUI)
        }
    }

    func setupWatch() {
        smartwatchManager?.smartwatchManagerDelegate = smartwatchManagerHost
        if let smartwatchManager {
            alertManager?.addAlertResponder(managerIdentifier: smartwatchManager.pluginIdentifier,
                                            alertResponder: smartwatchManager)
            alertManager?.addAlertSoundVendor(managerIdentifier: smartwatchManager.pluginIdentifier,
                                              soundVendor: smartwatchManager)
        }
        reportPluginInitializationComplete()
        smartwatchManagerHost?.refresh()
    }

    /// A removed or replaced watch manager hears nothing more from Loop.
    func tearDownWatch(_ smartwatchManager: SmartwatchManagerUI) {
        smartwatchManager.smartwatchManagerDelegate = nil
        alertManager?.removeAlertResponder(managerIdentifier: smartwatchManager.pluginIdentifier)
        alertManager?.removeAlertSoundVendor(managerIdentifier: smartwatchManager.pluginIdentifier)
    }

    func setupPump() {
        dispatchPrecondition(condition: .onQueue(.main))

        pumpManager?.pumpManagerDelegate = self
        reportPluginInitializationComplete()

        doseStore.device = pumpManager?.status.device
        pumpManagerHUDProvider = (pumpManager as? PumpManagerUI)?.hudProvider(bluetoothProvider: bluetoothProvider, colorPalette: .default, allowedInsulinTypes: allowedInsulinTypes)

        // Proliferate PumpModel preferences to DoseStore
        if let pumpRecordsBasalProfileStartEvents = pumpManager?.pumpRecordsBasalProfileStartEvents {
            doseStore.pumpRecordsBasalProfileStartEvents = pumpRecordsBasalProfileStartEvents
        }
        if let pumpManager = pumpManager as? PumpManagerUI {
            alertManager?.addAlertResponder(managerIdentifier: pumpManager.pluginIdentifier,
                                                  alertResponder: pumpManager)
            alertManager?.addAlertSoundVendor(managerIdentifier: pumpManager.pluginIdentifier,
                                                    soundVendor: pumpManager)
            
            deliveryUncertaintyAlertManager = DeliveryUncertaintyAlertManager(pumpManager: pumpManager, alertPresenter: alertPresenter)

            analyticsServicesManager.identifyPumpType(pumpManager.pluginIdentifier)
            analyticsServicesManager.identifyPumpModel(pumpManager.status.device.model)

            updatePumpManagerBLEHeartbeatPreference()
        }
    }

    func setLastError(error: Error) {
        DispatchQueue.main.async {
            self.lastError = (date: Date(), error: error)
        }
    }
}

// MARK: - Plugins
extension DeviceDataManager {
    func reportPluginInitializationComplete() {
        let allActivePlugins = self.allActivePlugins
        
        for plugin in activeServicesProvider.activeServices {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        for plugin in activeStatefulPluginsProvider.activeStatefulPlugins {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        for plugin in availableSupports {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        cgmManager?.initializationComplete(for: allActivePlugins)
        pumpManager?.initializationComplete(for: allActivePlugins)
    }
    
    var allActivePlugins: [Pluggable] {
        var allActivePlugins: [Pluggable] = activeServicesProvider.activeServices
        
        for plugin in activeStatefulPluginsProvider.activeStatefulPlugins {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == plugin.pluginIdentifier }) {
                allActivePlugins.append(plugin)
            }
        }
        
        for plugin in availableSupports {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == plugin.pluginIdentifier }) {
                allActivePlugins.append(plugin)
            }
        }
        
        if let cgmManager = cgmManager {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == cgmManager.pluginIdentifier }) {
                allActivePlugins.append(cgmManager)
            }
        }
        
        if let pumpManager = pumpManager {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == pumpManager.pluginIdentifier }) {
                allActivePlugins.append(pumpManager)
            }
        }

        if let smartwatchManager = smartwatchManager {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == smartwatchManager.pluginIdentifier }) {
                allActivePlugins.append(smartwatchManager)
            }
        }
        
        return allActivePlugins
    }
}

// MARK: - Client API
extension DeviceDataManager {
    /// Stores the metadata under a new dose id, for the pump manager to return on the dose it reports.
    /// A failure to store is logged, not thrown: it must not keep insulin from being delivered.
    func newDoseId(for metadata: DoseMetadata) async -> UUID {
        let doseId = UUID()
        do {
            try await doseMetadataStore.storeMetadata(metadata, for: doseId)
        } catch {
            log.error("Unable to store metadata for dose %{public}@: %{public}@", doseId.uuidString, String(describing: error))
        }
        return doseId
    }

    func enactBolus(units: Double, metadata: DoseMetadata, activationType: BolusActivationType) async throws {
        try await enactBolus(units: units, metadata: metadata, activationType: activationType, throwingPumpErrors: false)
    }

    /// With `throwingPumpErrors`, the pump's error (uncertain delivery included) is
    /// thrown after its notification, for callers that report the outcome elsewhere,
    /// such as a smartwatch, and must not report a failed bolus as delivered.
    func enactBolus(units: Double, metadata: DoseMetadata, activationType: BolusActivationType, throwingPumpErrors: Bool) async throws {
        guard let pumpManager = pumpManager else {
            throw LoopError.configurationError(.pumpManager)
        }

        var automaticBolusOngoing = false
        if case .inProgress(let dose) = pumpManager.status.bolusState, dose.automatic == true {
            automaticBolusOngoing = true
        }

        if automaticBolusOngoing && activationType != .automatic {
            let _ = try? await pumpManager.cancelBolus()
        }

        var metadata = metadata
        metadata.activationType = activationType
        let doseId = await newDoseId(for: metadata)

        do {
            try await pumpManager.enactBolus(doseId: doseId, units: units, activationType: activationType)
        } catch PumpManagerError.uncertainDelivery {
            // Do not generate notification on uncertain delivery error
            if throwingPumpErrors {
                throw PumpManagerError.uncertainDelivery
            }
        } catch {
            if !activationType.isAutomatic, let error = error as? PumpManagerError {
                do {
                    try await NotificationManager.sendBolusFailureNotification(for: error, units: units, at: Date(), decisionId: metadata.decisionId, activationType: activationType)
                } catch {
                    log.error("Error sending bolus failure notification %{public}@", String(describing: error))
                }
            }
            if throwingPumpErrors {
                throw error
            }
        }
    }

    func glucoseDisplay(for glucose: GlucoseSampleValue?) -> GlucoseDisplayable? {
        guard let glucose = glucose else {
            return cgmManager?.glucoseDisplay
        }
        
        guard FeatureFlags.cgmManagerCategorizeManualGlucoseRangeEnabled else {
            // Using Dexcom default glucose thresholds to categorize a glucose range
            let urgentLowGlucoseThreshold = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 55)
            let lowGlucoseThreshold = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 80)
            let highGlucoseThreshold = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 200)
            
            let glucoseRangeCategory: GlucoseRangeCategory
            switch glucose.quantity {
            case ...urgentLowGlucoseThreshold:
                glucoseRangeCategory = .urgentLow
            case urgentLowGlucoseThreshold..<lowGlucoseThreshold:
                glucoseRangeCategory = .low
            case lowGlucoseThreshold..<highGlucoseThreshold:
                glucoseRangeCategory = .normal
            default:
                glucoseRangeCategory = .high
            }
            
            if glucose.wasUserEntered {
                return ManualGlucoseDisplay(glucoseRangeCategory: glucoseRangeCategory)
            } else {
                var glucoseDisplay = GlucoseDisplay(cgmManager?.glucoseDisplay)
                glucoseDisplay?.glucoseRangeCategory = glucoseRangeCategory
                return glucoseDisplay
            }
        }
        
        if glucose.wasUserEntered {
            // the CGM manager needs to determine the glucose range category for a manual glucose based on its managed glucose thresholds
            let glucoseRangeCategory = (cgmManager as? CGMManagerUI)?.glucoseRangeCategory(for: glucose)
            return ManualGlucoseDisplay(glucoseRangeCategory: glucoseRangeCategory)
        } else {
            return cgmManager?.glucoseDisplay
        }
    }

    func didBecomeActive() {
        updatePumpManagerBLEHeartbeatPreference()
    }

    func updatePumpManagerBLEHeartbeatPreference() {
        guard pumpManagerMustProvideBLEHeartbeat else {
            pumpManager?.setBLEHeartbeatRequest(nil)
            return
        }
        // Tell the pump when the last CGM reading landed and how often readings are expected, so it can
        // schedule its next heartbeat to arrive just after the next reading is due (the pump adds its own
        // buffer for the remote CGM value to be fetched and stored).
        let request = PumpHeartbeatRequest(
            lastCGMReadingDate: glucoseStore.latestGlucose?.startDate,
            expectedCGMReadingInterval: cgmManager?.expectedGlucoseSampleInterval ?? .minutes(5))
        pumpManager?.setBLEHeartbeatRequest(request)
    }
}

// MARK: - DeviceManagerDelegate
extension DeviceDataManager: DeviceManagerDelegate {

    nonisolated func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {
        let loggedAt = Date()
        Task { @MainActor in
            let delay = Date().timeIntervalSince(loggedAt)
            let line = delay >= 2 ? message + String(format: " [written %.1f s later]", delay) : message
            deviceLog.log(managerIdentifier: manager.pluginIdentifier, deviceIdentifier: deviceIdentifier, type: type, message: line, at: loggedAt, completion: completion)
        }
    }

    nonisolated func deviceManager(_ manager: DeviceManager, recordAnalyticsEvent name: String, properties: [AnyHashable: Any]?) {
        Task { @MainActor in
            analyticsServicesManager.deviceManagerDidRecordEvent(name, properties: properties)
        }
    }

    var allowDebugFeatures: Bool {
        FeatureFlags.allowDebugFeatures // NOTE: DEBUG FEATURES - DEBUG AND TEST ONLY
    }
}

// MARK: - AlertIssuer
extension DeviceDataManager: AlertIssuer {
    static let managerIdentifier = "DeviceDataManager"

    func issueAlert(_ alert: Alert) async {
        await alertManager?.issueAlert(alert)
    }

    func retractAlert(identifier: Alert.Identifier) async {
        await alertManager?.retractAlert(identifier: identifier)
    }
}

// MARK: - PersistedAlertStore
extension DeviceDataManager: PersistedAlertStore {
    func doesIssuedAlertExist(identifier: LoopKit.Alert.Identifier) async throws -> Bool {
        precondition(alertManager != nil)
        return try await alertManager.doesIssuedAlertExist(identifier: identifier)
    }
    
    func lookupAllUnretracted(managerIdentifier: String) async throws -> [LoopKit.PersistedAlert] {
        precondition(alertManager != nil)
        return try await alertManager.lookupAllUnretracted(managerIdentifier: managerIdentifier)
    }
    
    func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [LoopKit.PersistedAlert] {
        precondition(alertManager != nil)
        return try await alertManager.lookupAllUnacknowledgedUnretracted(managerIdentifier: managerIdentifier)
    }

    func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {
        precondition(alertManager != nil)
        try await alertManager.recordRetractedAlert(alert, at: date)
    }
}

// MARK: - CGMManagerDelegate
extension DeviceDataManager: CGMManagerDelegate {
    func cgmManagerWantsDeletion(_ manager: CGMManager) async {
        log.default("CGM manager with identifier '%{public}@' wants deletion", manager.pluginIdentifier)
        if let cgmManagerUI = cgmManager as? CGMManagerUI {
            displayGlucoseUnitBroadcaster?.removeDisplayGlucoseUnitObserver(cgmManagerUI)
        }
        cgmManager = nil
        settingsManager.storeSettings()
    }

    func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) async {
        log.default("CGMManager:%{public}@ did update with %{public}@", String(describing: type(of: manager)), String(describing: readingResult))
        let storedNewGlucose = await processCGMReadingResult(manager, readingResult: readingResult)
        let now = Date()
        // A CGM can re-deliver readings the store already holds (Nightscout polls do, every
        // poll). Only a reading that was actually stored is a reason to run the loop.
        if storedNewGlucose, now.timeIntervalSince(self.lastCGMLoopTrigger) > .minutes(4.2) {
            self.log.default("Triggering loop from new CGM data at %{public}@", String(describing: now))
            self.lastCGMLoopTrigger = now
            // Not awaited: the manager's next call shouldn't wait for a loop cycle.
            Task {
                await self.checkPumpDataAndLoop()
            }
        }
    }

    func cgmManager(_ manager: LoopKit.CGMManager, hasNew events: [PersistedCgmEvent]) async {
        do {
            try await cgmEventStore.add(events: events)
        } catch {
            self.log.error("Error storing cgm events: %{public}@", error.localizedDescription)
        }
    }

    func startDateToFilterNewData(for manager: CGMManager) async -> Date? {
        return glucoseStore.latestGlucose?.startDate
    }

    func cgmManagerDidUpdateState(_ manager: CGMManager) async {
        rawCGMManager = manager.rawValue
    }

    nonisolated func credentialStoragePrefix(for manager: CGMManager) -> String {
        // return string unique to this instance of the CGMManager
        return UUID().uuidString
    }

    nonisolated func supportsWatchDirectRead(for manager: CGMManager) -> Bool {
        true
    }

    nonisolated
    func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        DispatchQueue.main.async {
            if self.cgmHasValidSensorSession != status.hasValidSensorSession {
                self.cgmHasValidSensorSession = status.hasValidSensorSession
            }
            if self.cgmDeviceModel != status.device?.model {
                self.cgmDeviceModel = status.device?.model
                self.analyticsServicesManager.identifyCGMModel(self.cgmDeviceModel)
            }
            self.glucoseStore.managedDataInterval = manager.managedDataInterval
        }
    }
}

// MARK: - Watch manager setup
extension DeviceDataManager {
    func smartwatchManagerCreated(_ smartwatchManager: SmartwatchManagerUI) {
        log.default("Watch manager with identifier '%{public}@' created", smartwatchManager.pluginIdentifier)
        self.smartwatchManager = smartwatchManager
        smartwatchManagerHost?.refresh()
    }
}

// MARK: - CGMManagerOnboardingDelegate

extension DeviceDataManager: CGMManagerOnboardingDelegate {
    func cgmManagerOnboarding(didCreateCGMManager cgmManager: CGMManagerUI) {
        log.default("CGM manager with identifier '%{public}@' created", cgmManager.pluginIdentifier)
        self.cgmManager = cgmManager
    }

    func cgmManagerOnboarding(didOnboardCGMManager cgmManager: CGMManagerUI) {
        precondition(cgmManager.isOnboarded)
        log.default("CGM manager with identifier '%{public}@' onboarded", cgmManager.pluginIdentifier)

        Task { @MainActor in
            await refreshDeviceData()
            settingsManager.storeSettings()
        }
    }
}

// MARK: - PumpManagerDelegate
extension DeviceDataManager: PumpManagerDelegate {
    var automatedTreatmentState: LoopKit.AutomatedTreatmentState? {
        return loopControl.automatedTreatmentState
    }
    
    nonisolated var detectedSystemTimeOffset: TimeInterval { UserDefaults.standard.detectedSystemTimeOffset ?? 0 }

    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) async {
        log.default("PumpManager:%{public}@ did adjust pump clock by %fs", String(describing: type(of: pumpManager)), adjustment)

        analyticsServicesManager.pumpTimeDidDrift(adjustment)
    }

    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) async {
        log.default("PumpManager:%{public}@ did update state", String(describing: type(of: pumpManager)))

        rawPumpManager = pumpManager.rawValue
    }

    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule) async throws {
        saveUpdatedBasalRateSchedule(basalRateSchedule)
    }

    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) async {
        log.default("PumpManager:%{public}@ did fire heartbeat", String(describing: type(of: pumpManager)))
        // Not awaited: refreshing the CGM can talk to the pump, whose next call would wait on this one.
        Task {
            await refreshCGM()
        }
    }

    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) async -> Bool {
        return pumpManagerMustProvideBLEHeartbeat
    }

    private var pumpManagerMustProvideBLEHeartbeat: Bool {
        /// Controls the management of the RileyLink timer tick, which is a reliably-changing BLE
        /// characteristic which can cause the app to wake. For most users, the G5 Transmitter and
        /// G4 Receiver are reliable as hearbeats, but users who find their resources extremely constrained
        /// due to greedy apps or older devices may choose to always enable the timer by always setting `true`
        return !(cgmManager?.providesBLEHeartbeat == true)
    }

    nonisolated func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        Task { @MainActor in
            log.default("PumpManager:%{public}@ did update status: %{public}@", String(describing: type(of: pumpManager)), String(describing: status))

            doseStore.device = status.device

            if status.device.model != oldStatus.device.model {
                analyticsServicesManager.identifyPumpModel(status.device.model)
            }

            if let newBatteryValue = status.pumpBatteryChargeRemaining,
               let oldBatteryValue = oldStatus.pumpBatteryChargeRemaining,
               newBatteryValue - oldBatteryValue >= LoopConstants.batteryReplacementDetectionThreshold {
                analyticsServicesManager.pumpBatteryWasReplaced()
            }

            updatePumpIsAllowingAutomation(status: status)

            switch status.basalDeliveryState {
            case .active?, .tempBasal?:
                await resumeOpenSuspend()
            default:
                break
            }

            // Update the pump-schedule based settings
            settingsManager.setScheduleTimeZone(status.timeZone)

            if status.deliveryIsUncertain != oldStatus.deliveryIsUncertain {
                if status.deliveryIsUncertain {
                    await self.deliveryUncertaintyAlertManager?.showAlert()
                } else {
                    self.deliveryUncertaintyAlertManager?.clearAlert()
                }
            }
        }
    }

    /// A pump that reports delivery while an earlier suspend is still open, like a new pump after a pod, never sends a resume for it.
    private func resumeOpenSuspend() async {
        do {
            if try await doseStore.resumeOpenSuspend(at: Date()) {
                log.default("Pump reports delivery; resumed open suspend")
                NotificationCenter.default.post(name: .PumpEventsAdded, object: self, userInfo: nil)
            }
        } catch {
            log.error("Failed to resume open suspend: %{public}@", String(describing: error))
        }
    }

    func updatePumpIsAllowingAutomation(status: PumpManagerStatus) {
        if case .tempBasal(let dose) = status.basalDeliveryState, !(dose.automatic ?? true), dose.endDate > Date() {
            pumpIsAllowingAutomation = false
        } else {
            pumpIsAllowingAutomation = true
        }
    }

    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) async {
    }
    
    func pumpManagerWantsDeletion(_ pumpManager: PumpManager) async {
        log.default("Pump manager with identifier '%{public}@' wants deletion", pumpManager.pluginIdentifier)

        let now = Date()
        let removal = NewPumpEvent(date: now, dose: nil, raw: Data("PumpRemoved \(pumpManager.pluginIdentifier) \(now.timeIntervalSince1970)".utf8), title: "Pump Removed", type: .pumpRemoved)
        do {
            try await doseStore.addPumpEvents([removal], lastReconciliation: doseStore.lastPumpEventsReconciliation, replacePendingEvents: false)
        } catch {
            log.error("Failed to record pump removal: %{public}@", String(describing: error))
        }

        self.pumpManager = nil
        deliveryUncertaintyAlertManager = nil
        settingsManager.storeSettings()
    }

    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents pumpRecordsBasalProfileStartEvents: Bool) async {
        log.default("PumpManager:%{public}@ did update pumpRecordsBasalProfileStartEvents to %{public}@", String(describing: type(of: pumpManager)), String(describing: pumpRecordsBasalProfileStartEvents))
        doseStore.pumpRecordsBasalProfileStartEvents = pumpRecordsBasalProfileStartEvents
    }

    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) async {
        log.error("PumpManager:%{public}@ did error: %{public}@", String(describing: type(of: pumpManager)), String(describing: error))

        setLastError(error: error)
    }

    func pumpManager(
        _ pumpManager: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation: Date?,
        replacePendingEvents: Bool
    ) async throws {
        log.default("PumpManager:%{public}@ hasNewPumpEvents (lastReconciliation = %{public}@)", String(describing: type(of: pumpManager)), String(describing: lastReconciliation))
        let events = await doseMetadataStore.addingMetadata(to: events)
        do {
            try await doseStore.addPumpEvents(events, lastReconciliation: lastReconciliation, replacePendingEvents: replacePendingEvents)
        } catch {
            self.log.error("Failed to addPumpEvents to DoseStore: %{public}@", String(describing: error))
            throw error
        }
        NotificationCenter.default.post(name: .PumpEventsAdded, object: self, userInfo: nil)
    }

    func pumpManager(
        _ pumpManager: PumpManager,
        didReadReservoirValue units: Double,
        at date: Date
    ) async throws -> (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool) {
        log.default("PumpManager:%{public}@ did read reservoir value", String(describing: type(of: pumpManager)))

        do {
            let (newValue, lastValue, areStoredValuesContinuous) = try await doseStore.addReservoirValue(units, at: date)
            return (newValue: newValue, lastValue: lastValue, areStoredValuesContinuous: areStoredValuesContinuous)
        } catch {
            self.log.error("Failed to addReservoirValue: %{public}@", String(describing: error))
            throw error
        }
    }

    func startDateToFilterNewPumpEvents(for manager: PumpManager) async -> Date {
        return doseStore.pumpEventQueryAfterDate
    }

    var automaticDosingEnabled: Bool {
        settingsManager.dosingEnabled
    }
}

// MARK: - PumpManagerOnboardingDelegate

extension DeviceDataManager: PumpManagerOnboardingDelegate {
    func pumpManagerOnboarding(didCreatePumpManager pumpManager: PumpManagerUI) {
        log.default("Pump manager with identifier '%{public}@' created", pumpManager.pluginIdentifier)
        self.pumpManager = pumpManager
    }

    func pumpManagerOnboarding(didOnboardPumpManager pumpManager: PumpManagerUI) {
        precondition(pumpManager.isOnboarded)
        log.default("Pump manager with identifier '%{public}@' onboarded", pumpManager.pluginIdentifier)

        Task {
            await refreshDeviceData()
            settingsManager.storeSettings()
        }
    }

    func pumpManagerOnboarding(didPauseOnboarding pumpManager: PumpManagerUI) {
        
    }
}

// MARK: - AlertStoreDelegate
extension DeviceDataManager: AlertStoreDelegate {
    func alertStoreHasUpdatedAlertData(_ alertStore: AlertStore) {
        uploadEventListener.triggerUpload(for: .alert)
    }
}

// MARK: - CarbStoreDelegate
extension DeviceDataManager: CarbStoreDelegate {
    func carbStoreHasUpdatedCarbData(_ carbStore: CarbStore) {
        uploadEventListener.triggerUpload(for: .carb)
    }

    func carbStore(_ carbStore: CarbStore, didError error: CarbStore.CarbStoreError) {}
}

// MARK: - DoseStoreDelegate
extension DeviceDataManager: DoseStoreDelegate {
    func scheduledBasalHistory(from start: Date, to end: Date) async throws -> [AbsoluteScheduleValue<Double>] {
        try await settingsManager.getBasalHistory(startDate: start, endDate: end)
    }
    
    func doseStoreHasUpdatedPumpEventData(_ doseStore: DoseStore) {
        uploadEventListener.triggerUpload(for: .pumpEvent)
    }
}

// MARK: - DosingDecisionStoreDelegate
extension DeviceDataManager: DosingDecisionStoreDelegate {
    func dosingDecisionStoreHasUpdatedDosingDecisionData(_ dosingDecisionStore: DosingDecisionStore) {
        uploadEventListener.triggerUpload(for: .dosingDecision)
    }
}

// MARK: - GlucoseStoreDelegate
extension DeviceDataManager: GlucoseStoreDelegate {
    func glucoseStoreHasUpdatedGlucoseData(_ glucoseStore: GlucoseStore) {
        uploadEventListener.triggerUpload(for: .glucose)
    }
}

// MARK: - InsulinDeliveryStoreDelegate
extension DeviceDataManager: InsulinDeliveryStoreDelegate {
    func insulinDeliveryStoreHasUpdatedDoseData(_ insulinDeliveryStore: InsulinDeliveryStore) {
        uploadEventListener.triggerUpload(for: .dose)
    }
}

// MARK: - CgmEventStoreDelegate
extension DeviceDataManager: CgmEventStoreDelegate {
    func cgmEventStoreHasUpdatedData(_ cgmEventStore: LoopKit.CgmEventStore) {
        uploadEventListener.triggerUpload(for: .cgmEvent)
    }
}


// MARK: - TestingPumpManager
extension DeviceDataManager {
    func deleteTestingPumpData() async throws {
        guard let testingPumpManager = pumpManager as? TestingPumpManager else {
            return
        }

        let insulinDeliveryStore = doseStore.insulinDeliveryStore

        try await doseStore.resetPumpData()

        let insulinSharingDenied = self.healthStore.authorizationStatus(for: HealthKitSampleStore.insulinQuantityType) == .sharingDenied
        guard !insulinSharingDenied else {
            // only clear cache since access to health kit is denied
            await insulinDeliveryStore.purgeCachedInsulinDeliveryObjects()
            return
        }

        try await insulinDeliveryStore.purgeDoseEntriesForDevice(testingPumpManager.testingDevice)
    }

    func deleteTestingCGMData() async throws {
        guard let testingCGMManager = cgmManager as? TestingCGMManager else {
            return
        }

        let glucoseSharingDenied = self.healthStore.authorizationStatus(for: HealthKitSampleStore.glucoseType) == .sharingDenied
        guard !glucoseSharingDenied else {
            // only clear cache since access to health kit is denied
            try await glucoseStore.purgeCachedGlucoseObjects()
            return
        }

        try await glucoseStore.purgeAllGlucose(for: testingCGMManager.testingDevice)
    }
    
    func deleteTestingCarbData(before: Date = Date()) async throws {
        guard cgmManager is TestingCGMManager, pumpManager is TestingPumpManager else {
            return
        }
        
        try await carbStore.deleteAllCarbEntries()
    }
    
    func deleteTestingAlertData() async throws {
        guard cgmManager is TestingCGMManager, pumpManager is TestingPumpManager else {
            return
        }
        
        await withCheckedContinuation { [weak alertStore = alertManager.alertStore] continuation in
            alertStore?.purge(before: Date(), completion: { _ in
                continuation.resume()
            })
        }
    }
}

extension DeviceDataManager: BolusDurationEstimator {
    func estimateBolusDuration(bolusUnits: Double) -> TimeInterval? {
        pumpManager?.estimatedDuration(toBolus: bolusUnits)
    }
}

extension Notification.Name {
    static let PumpManagerChanged = Notification.Name(rawValue:  "com.loopKit.notification.PumpManagerChanged")
    static let CGMManagerChanged = Notification.Name(rawValue:  "com.loopKit.notification.CGMManagerChanged")
    static let SmartwatchManagerChanged = Notification.Name(rawValue:  "com.loopKit.notification.SmartwatchManagerChanged")
    static let PumpEventsAdded = Notification.Name(rawValue:  "com.loopKit.notification.PumpEventsAdded")
}

//MARK: - CGMStalenessMonitorDelegate protocol conformance

extension GlucoseStore : CGMStalenessMonitorDelegate { }


//MARK: TherapySettingsViewModelDelegate
struct CancelTempBasalFailedMaximumBasalRateChangedError: LocalizedError {
    let reason: Error?
    
    var errorDescription: String? {
        return String(format: NSLocalizedString("%@%@ was unable to cancel your current temporary basal rate, which is higher than the new Max Basal limit you have set. This may result in higher insulin delivery than desired.\n\nConsider suspending insulin delivery manually and then immediately resuming to enact basal delivery with the new limit in place.",
                                                comment: "Alert text for failing to cancel temp basal (1: reason description, 2: app name)"),
                      reasonString, Bundle.main.bundleDisplayName)
    }
    
    private var reasonString: String {
        let paragraphEnd = ".\n\n"
        if let localizedError = reason as? LocalizedError {
            let errors = [localizedError.errorDescription, localizedError.failureReason, localizedError.recoverySuggestion].compactMap { $0 }
            if !errors.isEmpty {
                return errors.joined(separator: ". ") + paragraphEnd
            }
        }
        return reason.map { $0.localizedDescription + paragraphEnd } ?? ""
    }
}

//MARK: - RemoteDataServicesManagerDelegate protocol conformance

extension DeviceDataManager : RemoteDataServicesManagerDelegate {
    var shouldSyncGlucoseToRemoteService: Bool {
        guard let cgmManager = cgmManager else {
            return true
        }
        return cgmManager.shouldSyncToRemoteService
    }
}

extension DeviceDataManager: TherapySettingsViewModelDelegate {
    
    func syncBasalRateSchedule(items: [RepeatingScheduleValue<Double>], completion: @escaping (Swift.Result<BasalRateSchedule, Error>) -> Void) {
        pumpManager?.syncBasalRateSchedule(items: items, completion: completion)
    }
    
    func syncDeliveryLimits(deliveryLimits: DeliveryLimits) async throws -> DeliveryLimits
    {
        // FIRST we need to check to make sure if we have to cancel temp basal first
        if let maxRate = deliveryLimits.maximumBasalRate?.doubleValue(for: .internationalUnitsPerHour),
           case .tempBasal(let dose) = basalDeliveryState,
           dose.unitsPerHour > maxRate
        {
            // Temp basal is higher than proposed rate, so should cancel
            try await self.loopControl.cancelActiveTempBasal(for: .maximumBasalRateChanged)
        }
        
        return try await pumpManager?.syncDeliveryLimits(limits: deliveryLimits) ?? deliveryLimits
    }

    func saveCompletion(therapySettings: TherapySettings) {
        settingsManager.mutateLoopSettings { settings in
            settings.glucoseTargetRangeSchedule = therapySettings.glucoseTargetRangeSchedule
            settings.preMealTargetRange = therapySettings.correctionRangeOverrides?.preMeal
            settings.suspendThreshold = therapySettings.suspendThreshold
            settings.basalRateSchedule = therapySettings.basalRateSchedule
            settings.maximumBasalRatePerHour = therapySettings.maximumBasalRatePerHour
            settings.maximumBolus = therapySettings.maximumBolus
            settings.defaultRapidActingModel = therapySettings.defaultRapidActingModel
            settings.carbRatioSchedule = therapySettings.carbRatioSchedule
            settings.insulinSensitivitySchedule = therapySettings.insulinSensitivitySchedule
        }
    }
    
    func pumpSupportedIncrements() -> PumpSupportedIncrements? {
        return pumpManager.map {
            PumpSupportedIncrements(basalRates: $0.supportedBasalRates,
                                    bolusVolumes: $0.supportedBolusVolumes,
                                    maximumBolusVolumes: $0.supportedMaximumBolusVolumes,
                                    maximumBasalScheduleEntryCount: $0.maximumBasalScheduleEntryCount)
        }
    }
}

extension DeviceDataManager: DeviceSupportDelegate {
    var availableSupports: [SupportUI] { [cgmManager, pumpManager].compactMap { $0 as? SupportUI } }

    func generateDiagnosticReport() async -> String {
        let report = [
            "",
            "## DeviceDataManager",
            "* launchDate: \(self.launchDate)",
            "* lastError: \(String(describing: self.lastError))",
            "",
            "cacheStore: \(String(reflecting: self.cacheStore))",
            "",
            self.cgmManager != nil ? String(reflecting: self.cgmManager!) : "cgmManager: nil",
            "",
            self.pumpManager != nil ? String(reflecting: self.pumpManager!) : "pumpManager: nil",
            "",
            self.smartwatchManager != nil ? String(reflecting: self.smartwatchManager!) : "smartwatchManager: nil",
            "",
            await deviceLog.generateDiagnosticReport()
            ]
        return report.joined(separator: "\n")
    }
}

extension DeviceDataManager: PumpManagerDeliveryDelegate {
    func send(bolus: Double?, tempBasal: TempBasalRecommendation?, decisionId: UUID?, to pumpManager: PumpManager) async throws {
        log.default("Enacting dose: %{public}@", String(describing: (bolus, tempBasal)))
        
        try await doseEnactor.enact(bolus: bolus, tempBasal: tempBasal, with: pumpManager) { activationType in
            await self.newDoseId(for: DoseMetadata(origin: .automatic, device: .phone, decisionId: decisionId, activationType: activationType))
        }
    }

    var isAutomaticDosingActive: Bool {
        settingsManager.dosingEnabled && !isManualTempBasalRunning
    }

    var isPumpInoperable: Bool {
        guard let basalDeliveryState else {
            return true
        }
        return basalDeliveryState == .pumpInoperable 
    }
}

extension DeviceDataManager: DeviceStatusProvider {}

extension DeviceDataManager: BolusStateProvider {
    var bolusState: LoopKit.PumpManagerStatus.BolusState? {
        return pumpManager?.status.bolusState
    }
}
