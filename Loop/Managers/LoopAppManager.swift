//
//  LoopAppManager.swift
//  Loop
//
//  Created by Darin Krauss on 2/16/21.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import UIKit
import Intents
import BackgroundTasks
import Combine
import LoopTestingKit
import LoopKit
import LoopKitUI
import MockKit
import HealthKit
import WidgetKit
import LoopCore
import SwiftUI

#if targetEnvironment(simulator)
enum SimulatorError: Error {
    case remoteNotificationsNotAvailable
}
#endif

@MainActor
public protocol AlertPresenter: AnyObject {
    /// Present the alert view controller, with or without animation.
    /// - Parameters:
    ///   - viewControllerToPresent: The alert view controller to present.
    ///   - animated: Animate the alert view controller presentation or not.
    ///   - completion: Completion to call once view controller is presented.
    func present(_ viewControllerToPresent: UIViewController, animated flag: Bool) async

    /// Retract any alerts with the given identifier.  This includes both pending and delivered alerts.

    /// Dismiss the topmost view controller, presumably the alert view controller.
    /// - Parameters:
    ///   - animated: Animate the alert view controller dismissal or not.
    ///   - completion: Completion to call once view controller is dismissed.
    func dismissTopMost(animated: Bool) async

    /// Dismiss an alert, even if it is not the top most alert.
    /// - Parameters:
    ///   - alertToDismiss: The alert to dismiss
    ///   - animated: Animate the alert view controller dismissal or not.
    ///   - completion: Completion to call once view controller is dismissed.
    func dismissAlert(_ alertToDismiss: UIAlertController, animated: Bool) async
}

protocol WindowProvider: AnyObject {
    var window: UIWindow? { get }
}

@MainActor
class LoopAppManager: NSObject {
    private enum State: Int {
        case initialize
        case checkProtectedDataAvailable
        case launchManagers
        case launchOnboarding
        case launchHomeScreen
        case launchComplete

        var next: State { State(rawValue: rawValue + 1) ?? .launchComplete }
    }

    private weak var windowProvider: WindowProvider?
    private lazy var overlayAlertPresenter = OverlayAlertPresenter { [weak self] in self?.windowProvider?.window }
    private var launchOptions: [UIApplication.LaunchOptionsKey: Any]?

    private var pluginManager: PluginManager!
    private var bluetoothStateManager: BluetoothStateManager!
    private var alertManager: AlertManager!
    private var trustedTimeChecker: TrustedTimeChecker!
    private var healthStore: HKHealthStore!
    private var carbStore: CarbStore!
    private var doseStore: DoseStore!
    private var glucoseStore: GlucoseStore!
    private var dosingDecisionStore: DosingDecisionStore!
    private var deviceDataManager: DeviceDataManager!
    private var onboardingManager: OnboardingManager!
    private var alertPermissionsChecker: AlertPermissionsChecker!
    private var supportManager: SupportManager!
    private var settingsManager: SettingsManager!
    private var loggingServicesManager = LoggingServicesManager()
    private var analyticsServicesManager = AnalyticsServicesManager()
    private(set) var testingScenariosManager: TestingScenariosManager?
    private var resetLoopManager: ResetLoopManager!
    private var temporaryPresetsManager: TemporaryPresetsManager!
    private var loopDataManager: LoopDataManager!
    private var mealDetectionManager: MealDetectionManager!
    private var statusExtensionManager: ExtensionDataManager!
    private var watchManager: WatchDataManager!
    private var smartwatchManagerHost: SmartwatchManagerHost!
    private var crashRecoveryManager: CrashRecoveryManager!
    private var cgmEventStore: CgmEventStore!
    private var servicesManager: ServicesManager!
    private var remoteDataServicesManager: RemoteDataServicesManager!
    private var exerciseDataSharing: ExerciseDataSharing!
    private var statefulPluginManager: StatefulPluginManager!
    private var criticalEventLogExportManager: CriticalEventLogExportManager!
    private var deviceLog: PersistentDeviceLog!
    private var requiredUpdateModalPresented = false

    // HealthStorePreferredGlucoseUnitDidChange will be notified once the user completes the health access form. Set to .milligramsPerDeciliter until then
    public private(set) var displayGlucosePreference = DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter)

    private var displayGlucoseUnitObservers = WeakSet<DisplayGlucoseUnitObserver>()

    private var state: State = .initialize

    private let log = DiagnosticLog(category: "LoopAppManager")
    private let widgetLog = DiagnosticLog(category: "LoopWidgets")

    lazy private var cancellables = Set<AnyCancellable>()

    func initialize(windowProvider: WindowProvider, launchOptions: [UIApplication.LaunchOptionsKey: Any]?) {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(state == .initialize)

        self.windowProvider = windowProvider
        self.launchOptions = launchOptions

        UserDefaults.standard.recordLaunchedVersion(BuildDetails.default.versionDescription)

        if FeatureFlags.siriEnabled && INPreferences.siriAuthorizationStatus() == .notDetermined {
            INPreferences.requestSiriAuthorization { _ in }
        }

        self.state = state.next
    }

    func registerBackgroundTasks() {
        let taskIdentifier = CriticalEventLogExportManager.historicalExportBackgroundTaskIdentifier
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: .main) { task in
            guard let criticalEventLogExportManager = self.criticalEventLogExportManager,
                  let processingTask = task as? BGProcessingTask else {
                self.log.error("Cannot start critical event log export: export manager or processing task unavailable")
                task.setTaskCompleted(success: false)
                return
            }
            DispatchQueue.global(qos: .background).async {
                criticalEventLogExportManager.handleCriticalEventLogHistoricalExportBackgroundTask(processingTask)
            }
        }
        if registered {
            log.debug("Critical event log export background task registered")
        } else {
            log.error("Critical event log export background task not registered")
        }
    }

    func launch() {
        precondition(isLaunchPending)

        UNUserNotificationCenter.current().delegate = self

        Task {
            await resumeLaunch()
        }
    }

    var isLaunchPending: Bool { state == .checkProtectedDataAvailable }

    var isLaunchComplete: Bool { state == .launchComplete }

    var isInInitialState: Bool { state == .initialize }

    private func resumeLaunch() async {
        if state == .checkProtectedDataAvailable {
            checkProtectedDataAvailable()
        }
        if state == .launchManagers {
            await launchManagers()
        }
        if state == .launchOnboarding {
            launchOnboarding()
        }
        if state == .launchHomeScreen {
            NotificationManager.setNotificationCategories()
            await launchHomeScreen()
        }

        if isLaunchComplete {
            askUserToConfirmLoopReset()
        }
    }

    private func checkProtectedDataAvailable() {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(state == .checkProtectedDataAvailable)

        guard isProtectedDataAvailable() else {
            log.default("Protected data not available; deferring launch...")
            return
        }

        self.state = state.next
    }

    private func launchManagers() async {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(state == .launchManagers)

        windowProvider?.window?.tintColor = .loopAccent
        OrientationLock.deviceOrientationController = self

        resetLoopManager = ResetLoopManager(delegate: self)

        let localCacheDuration = Bundle.main.localCacheDuration
        let cacheStore = PersistenceController.controllerInAppGroupDirectory()

        pluginManager = PluginManager()


        bluetoothStateManager = BluetoothStateManager()
        alertManager = AlertManager(alertPresenter: self,
                                    modalAlertPresenter: overlayAlertPresenter,
                                    userNotificationAlertScheduler: UserNotificationAlertScheduler(userNotificationCenter: UNUserNotificationCenter.current()),
                                    expireAfter: Bundle.main.localCacheDuration,
                                    bluetoothProvider: bluetoothStateManager,
                                    analyticsServicesManager: analyticsServicesManager)

        alertPermissionsChecker = AlertPermissionsChecker()
        alertPermissionsChecker.delegate = alertManager

        settingsManager = SettingsManager(
            cacheStore: cacheStore,
            expireAfter: localCacheDuration,
            alertMuter: alertManager.alertMuter,
            analyticsServicesManager: analyticsServicesManager
        )

        // Once settings manager is initialized, we can register for remote notifications
        if FeatureFlags.remoteCommandsEnabled {
            DispatchQueue.main.async {
#if targetEnvironment(simulator)
                self.remoteNotificationRegistrationDidFinish(.failure(SimulatorError.remoteNotificationsNotAvailable))
#else
                UIApplication.shared.registerForRemoteNotifications()
#endif
            }
        }

        healthStore = HKHealthStore()

        let carbHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps: FeatureFlags.observeHealthKitCarbSamplesFromOtherApps, // At some point we should let the user decide which apps they would like to import from.
            type: HealthKitSampleStore.carbType,
            observationStart: Date().addingTimeInterval(-LoopCoreConstants.maximumCarbAbsorptionTimeInterval)
        )

        temporaryPresetsManager = TemporaryPresetsManager(settingsProvider: settingsManager, alertIssuer: alertManager)
        temporaryPresetsManager.presetHistory.delegate = self

        temporaryPresetsManager.addTemporaryPresetObserver(analyticsServicesManager)

        await temporaryPresetsManager.scheduleNextPresetReminder()

        self.carbStore = CarbStore(
            healthKitSampleStore: carbHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration
        )

        let insulinHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps: FeatureFlags.observeHealthKitDoseSamplesFromOtherApps,
            type: HealthKitSampleStore.insulinQuantityType,
            observationStart: Date().addingTimeInterval(-LoopCoreConstants.maximumCarbAbsorptionTimeInterval)
        )

        self.doseStore = await DoseStore(
            healthKitSampleStore: insulinHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration,
            longestEffectDuration: ExponentialInsulinModelPreset.rapidActingAdult.effectDuration,
            lastPumpEventsReconciliation: nil // PumpManager is nil at this point. Will update this via addPumpEvents below
        )

        let glucoseHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps:  FeatureFlags.observeHealthKitGlucoseSamplesFromOtherApps,
            type: HealthKitSampleStore.glucoseType,
            observationStart: Date().addingTimeInterval(-.hours(24))
        )

        self.glucoseStore = await GlucoseStore(
            healthKitSampleStore: glucoseHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration,
            provenanceIdentifier: HKSource.default().bundleIdentifier
        )

        dosingDecisionStore = DosingDecisionStore(store: cacheStore, expireAfter: localCacheDuration)


        NotificationCenter.default.addObserver(forName: .HealthStorePreferredGlucoseUnitDidChange, object: healthStore, queue: nil) { [weak self] _ in
            guard let self else {
                return
            }

            Task { @MainActor in
                if let hkUnit = await self.healthStore.cachedPreferredUnits(for: .bloodGlucose) {
                    let unit = LoopUnit(from: hkUnit)
                    self.displayGlucosePreference.unitDidChange(to: unit)
                    self.notifyObserversOfDisplayGlucoseUnitChange(to: unit)
                }
            }
        }

        crashRecoveryManager = CrashRecoveryManager(alertIssuer: alertManager)

        loopDataManager = LoopDataManager(
            lastLoopCompleted: ExtensionDataManager.context?.lastLoopCompleted,
            temporaryPresetsManager: temporaryPresetsManager,
            settingsProvider: settingsManager,
            doseStore: doseStore,
            glucoseStore: glucoseStore,
            carbStore: carbStore,
            crashRecoveryManager: crashRecoveryManager,
            dosingDecisionStore: dosingDecisionStore,
            trustedTimeOffset: { self.trustedTimeChecker.detectedSystemTimeOffset },
            analyticsServicesManager: analyticsServicesManager,
            carbAbsorptionModel: .piecewiseLinear,
            glucoseUnit: { [displayGlucosePreference] in displayGlucosePreference.unit },
            dosingStrategySelectionEnabled: FeatureFlags.dosingStrategySelectionEnabled
        )

        cacheStore.delegate = loopDataManager

        alertManager.addAlertResponder(managerIdentifier: crashRecoveryManager.managerIdentifier, alertResponder: crashRecoveryManager)
        alertManager.addAlertResponder(managerIdentifier: temporaryPresetsManager.managerIdentifier, alertResponder: temporaryPresetsManager)

        cgmEventStore = CgmEventStore(cacheStore: cacheStore, cacheLength: localCacheDuration)

        let fileManager = FileManager.default
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let deviceLogDirectory = documentsDirectory.appendingPathComponent("DeviceLog")
        if !fileManager.fileExists(atPath: deviceLogDirectory.path) {
            do {
                try fileManager.createDirectory(at: deviceLogDirectory, withIntermediateDirectories: false)
            } catch let error {
                preconditionFailure("Could not create DeviceLog directory: \(error)")
            }
        }
        deviceLog = PersistentDeviceLog(storageFile: deviceLogDirectory.appendingPathComponent("Storage.sqlite"), maxEntryAge: localCacheDuration)

        trustedTimeChecker = LoopTrustedTimeChecker(alertManager: alertManager, deviceLog: deviceLog)


        let exerciseStore = ExerciseStore(healthStore: healthStore, backfillDuration: localCacheDuration)

        remoteDataServicesManager = RemoteDataServicesManager(
            alertStore: alertManager.alertStore,
            carbStore: carbStore,
            doseStore: doseStore,
            dosingDecisionStore: dosingDecisionStore,
            glucoseStore: glucoseStore,
            cgmEventStore: cgmEventStore,
            settingsProvider: settingsManager,
            overrideHistory: temporaryPresetsManager.presetHistory,
            insulinDeliveryStore: doseStore.insulinDeliveryStore,
            deviceLog: deviceLog,
            automationHistoryProvider: loopDataManager,
            exerciseStore: exerciseStore
        )

        exerciseDataSharing = ExerciseDataSharing(exerciseStore: exerciseStore, healthStore: healthStore, remoteDataServicesManager: remoteDataServicesManager)

        settingsManager.remoteDataServicesManager = remoteDataServicesManager

        remoteDataServicesManager.triggerAllUploads()

        servicesManager = ServicesManager(
            pluginManager: pluginManager,
            alertManager: alertManager,
            analyticsServicesManager: analyticsServicesManager,
            loggingServicesManager: loggingServicesManager,
            remoteDataServicesManager: remoteDataServicesManager,
            settingsManager: settingsManager,
            servicesManagerDelegate: loopDataManager,
            servicesManagerDosingDelegate: self
        )

        statefulPluginManager = StatefulPluginManager(pluginManager: pluginManager, servicesManager: servicesManager)

        deviceDataManager = DeviceDataManager(pluginManager: pluginManager,
                                              deviceLog: deviceLog,
                                              alertManager: alertManager,
                                              settingsManager: settingsManager,
                                              healthStore: healthStore,
                                              carbStore: carbStore,
                                              doseStore: doseStore,
                                              glucoseStore: glucoseStore,
                                              cgmEventStore: cgmEventStore,
                                              uploadEventListener: remoteDataServicesManager,
                                              crashRecoveryManager: crashRecoveryManager,
                                              loopControl: loopDataManager,
                                              analyticsServicesManager: analyticsServicesManager,
                                              activeServicesProvider: servicesManager,
                                              activeStatefulPluginsProvider: statefulPluginManager,
                                              bluetoothProvider: bluetoothStateManager,
                                              alertPresenter: self,
                                              cacheStore: cacheStore,
                                              localCacheDuration: localCacheDuration,
                                              displayGlucosePreference: displayGlucosePreference,
                                              displayGlucoseUnitBroadcaster: self
        )

        dosingDecisionStore.delegate = deviceDataManager
        remoteDataServicesManager.delegate = deviceDataManager

        let criticalEventLogs: [CriticalEventLog] = [settingsManager.settingsStore!, glucoseStore, carbStore, dosingDecisionStore, doseStore, temporaryPresetsManager.presetHistory, deviceDataManager.deviceLog, alertManager.alertStore]
        criticalEventLogExportManager = CriticalEventLogExportManager(logs: criticalEventLogs,
                                                                      directory: FileManager.default.exportsDirectoryURL,
                                                                      historicalDuration: localCacheDuration)

        statusExtensionManager = ExtensionDataManager(
            deviceDataManager: deviceDataManager,
            loopDataManager: loopDataManager,
            settingsManager: settingsManager,
            temporaryPresetsManager: temporaryPresetsManager
        )

        watchManager = WatchDataManager(
            deviceManager: deviceDataManager,
            settingsManager: settingsManager,
            loopDataManager: loopDataManager,
            carbStore: carbStore,
            glucoseStore: glucoseStore,
            analyticsServicesManager: analyticsServicesManager,
            temporaryPresetsManager: temporaryPresetsManager,
            alertManager: alertManager,
            healthStore: healthStore
        )

        smartwatchManagerHost = SmartwatchManagerHost(
            deviceManager: deviceDataManager,
            loopDataManager: loopDataManager,
            settingsManager: settingsManager,
            glucoseStore: glucoseStore,
            healthStore: healthStore,
            alertMuter: alertManager.alertMuter,
            // The person on their own watch, as for the Apple Watch: recorded as the
            // user's bolus from a watch, with the watch request in its metadata, and no
            // remote command notification. The host has checked the maximum bolus. A
            // pump error is thrown, so the watch isn't told a failed bolus was delivered.
            deliverBolus: { [weak self] units, request in
                guard let self else {
                    throw SmartwatchActionError.notAllowed
                }
                try await self.deviceDataManager.enactBolus(units: units, metadata: DoseMetadata(origin: .user, device: .watch, remoteRequest: request), activationType: .manualNoRecommendation, throwingUncertainDelivery: true)
                self.analyticsServicesManager.didBolus(source: "Watch")
            },
            // Loop's carb validation (amount, maximum, absorption time, date), as for the
            // Apple Watch: no remote command notification.
            deliverCarbs: { [weak self] grams, date, absorptionTime in
                guard let self else {
                    throw SmartwatchActionError.notAllowed
                }
                try await self.loopDataManager.deliverCarbs(amountInGrams: grams, absorptionTime: absorptionTime, foodType: nil, startDate: date)
                self.analyticsServicesManager.didAddCarbs(source: "Watch")
            },
            // The same path as remote overrides: the preset's own duration, upload.
            startOverride: { [weak servicesManager] name in
                guard let servicesManager else {
                    throw SmartwatchActionError.notAllowed
                }
                try await servicesManager.enactRemoteOverride(name: name, durationTime: nil, remoteAddress: "Watch")
            },
            cancelOverride: { [weak servicesManager] in
                guard let servicesManager else {
                    throw SmartwatchActionError.notAllowed
                }
                try await servicesManager.cancelRemoteOverride()
            }
        )
        deviceDataManager.smartwatchManagerHost = smartwatchManagerHost
        // Forward Loop's alerts to the watch plugin so it buzzes in step with the phone.
        alertManager.addAlertForwarder(smartwatchManagerHost)

        self.mealDetectionManager = MealDetectionManager(
            algorithmStateProvider: loopDataManager,
            settingsProvider: temporaryPresetsManager,
            bolusStateProvider: deviceDataManager
        )

        loopDataManager.deliveryDelegate = deviceDataManager
        loopDataManager.loopTrigger = { [weak deviceDataManager = deviceDataManager] in
            await deviceDataManager?.checkPumpDataAndLoop()
        }

        deviceDataManager.instantiateDeviceManagers()

        settingsManager.deviceStatusProvider = deviceDataManager
        settingsManager.displayGlucosePreference = displayGlucosePreference

        SharedLogging.instance = loggingServicesManager

        criticalEventLogExportManager.scheduleCriticalEventLogHistoricalExportBackgroundTask()


        supportManager = SupportManager(pluginManager: pluginManager,
                                        deviceSupportDelegate: deviceDataManager,
                                        servicesManager: servicesManager,
                                        alertIssuer: alertManager,
                                        criticalEventLogExporterFactory: criticalEventLogExportManager,
                                        diagnosticReportGenerator: self)
        servicesManager.supportManager = supportManager

        supportManager.onRequiredUpdate = { [weak self] in
            self?.handleRequiredVersionUpdate()
        }

        setWhitelistedDevices()

        onboardingManager = OnboardingManager(pluginManager: pluginManager,
                                              bluetoothProvider: bluetoothStateManager,
                                              deviceDataManager: deviceDataManager, 
                                              settingsManager: settingsManager,
                                              statefulPluginManager: statefulPluginManager,
                                              servicesManager: servicesManager,
                                              loopDataManager: loopDataManager,
                                              supportManager: supportManager,
                                              windowProvider: windowProvider,
                                              userDefaults: UserDefaults.appGroup!)

        for support in supportManager.availableSupports {
            if let analyticsService = support as? AnalyticsService {
                analyticsServicesManager.addService(analyticsService)
            }
            support.initializationComplete(for: deviceDataManager.allActivePlugins)
        }

        deviceDataManager.onboardingManager = onboardingManager

        // Analytics: user properties
        analyticsServicesManager.identifyAppName(Bundle.main.bundleDisplayName)

        if let workspaceGitRevision = BuildDetails.default.workspaceGitRevision {
            analyticsServicesManager.identifyWorkspaceGitRevision(workspaceGitRevision)
        }

        analyticsServicesManager.stateProvider = { [settingsManager = settingsManager!] in
            AnalyticsState(
                closedLoop: settingsManager.dosingEnabled,
                dosingStrategy: settingsManager.loopSettings.automaticDosingStrategy.analyticsValue,
                integralRetrospectiveCorrection: UserDefaults.standard.integralRetrospectiveCorrectionEnabled,
                glucoseBasedPartialApplication: UserDefaults.standard.glucoseBasedApplicationFactorEnabled,
                guardAndRunway: UserDefaults.standard.guardAndRunwayEnabled,
                slowRetrospectiveCorrection: UserDefaults.standard.slowRetrospectiveCorrectionEnabled
            )
        }
        analyticsServicesManager.identifyState()
        if let pumpManager = deviceDataManager.pumpManager {
            analyticsServicesManager.identifyPumpType(pumpManager.pluginIdentifier)
            analyticsServicesManager.identifyPumpModel(pumpManager.status.device.model)
        }
        if let cgmManager = deviceDataManager.cgmManager {
            analyticsServicesManager.identifyCGMType(cgmManager.pluginIdentifier)
            analyticsServicesManager.identifyCGMModel(cgmManager.cgmManagerStatus.device?.model)
        }
        let serviceNames = servicesManager.activeServices.map { $0.pluginIdentifier }
        analyticsServicesManager.identify("Services", array: serviceNames)

        if FeatureFlags.scenariosEnabled {
            testingScenariosManager = TestingScenariosManager(
                deviceManager: deviceDataManager,
                supportManager: supportManager,
                pluginManager: pluginManager,
                carbStore: carbStore,
                settingsManager: settingsManager
            )
        }

        analyticsServicesManager.application(didFinishLaunchingWithOptions: launchOptions)

        state = state.next

        await loopDataManager.updateDisplayState()

        NotificationCenter.default.publisher(for: .LoopCycleCompleted)
            .sink { [weak self] _ in
                Task {
                    await self?.loopCycleDidComplete()
                }
            }
            .store(in: &cancellables)
    }

    private func loopCycleDidComplete() async {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            self.widgetLog.default("Refreshing widget. Reason: Loop completed")
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private func launchOnboarding() {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(state == .launchOnboarding)

        onboardingManager.launch {
            DispatchQueue.main.async {
                self.state = self.state.next
                Task {
                    await self.resumeLaunch()
                    await self.alertManager.playbackAlertsFromPersistence()
                }
            }
        }
    }
    
    private lazy var settingsViewModel: SettingsViewModel = {
        let deletePumpDataFunc: () -> PumpManagerViewModel.DeleteTestingDataFunc? = { [weak self] in
            (self?.deviceDataManager.pumpManager is TestingPumpManager) ? {
                Task { [weak self] in try? await self?.deviceDataManager.deleteTestingPumpData()
                }} : nil
        }
        let deleteCGMDataFunc: () -> CGMManagerViewModel.DeleteTestingDataFunc? = { [weak self] in
            (self?.deviceDataManager.cgmManager is TestingCGMManager) ? {
                Task { [weak self] in try? await self?.deviceDataManager.deleteTestingCGMData()
                }} : nil
        }
        let pumpViewModel = PumpManagerViewModel(
            image: { [weak self] in (self?.deviceDataManager.pumpManager as? PumpManagerUI)?.smallImage },
            name: { [weak self] in self?.deviceDataManager.pumpManager?.localizedTitle ?? "" },
            isSetUp: { [weak self] in self?.deviceDataManager.pumpManager?.isOnboarded == true },
            availableDevices: deviceDataManager.availablePumpManagers,
            deleteTestingDataFunc: deletePumpDataFunc
        )

        let cgmViewModel = CGMManagerViewModel(
            image: {[weak self] in (self?.deviceDataManager.cgmManager as? DeviceManagerUI)?.smallImage },
            name: {[weak self] in self?.deviceDataManager.cgmManager?.localizedTitle ?? "" },
            isSetUp: {[weak self] in self?.deviceDataManager.cgmManager?.isOnboarded == true },
            availableDevices: deviceDataManager.availableCGMManagers,
            deleteTestingDataFunc: deleteCGMDataFunc
        )
        let servicesViewModel = ServicesViewModel(showServices: FeatureFlags.includeServicesInSettingsEnabled,
                                                  availableServices: { [weak self] in self?.servicesManager.availableServices ?? [] },
                                                  activeServices: { [weak self] in self?.servicesManager.activeServices ?? [] })
        let versionUpdateViewModel = VersionUpdateViewModel(supportManager: supportManager, guidanceColors: .default)
        
        let viewModel = SettingsViewModel(alertPermissionsChecker: alertPermissionsChecker,
                                          alertMuter: alertManager.alertMuter,
                                          versionUpdateViewModel: versionUpdateViewModel,
                                          pumpManagerSettingsViewModel: pumpViewModel,
                                          cgmManagerSettingsViewModel: cgmViewModel,
                                          servicesViewModel: servicesViewModel,
                                          therapySettings: { [weak self] in self?.settingsManager.therapySettings ?? TherapySettings() },
                                          initialDosingEnabled: self.settingsManager.settings.dosingEnabled,
                                          automaticDosingStrategy: self.settingsManager.settings.automaticDosingStrategy,
                                          lastLoopCompletion: loopDataManager.$lastLoopCompleted,
                                          mostRecentGlucoseDataDate: loopDataManager.$publishedMostRecentGlucoseDataDate,
                                          mostRecentPumpDataDate: loopDataManager.$publishedMostRecentPumpDataDate,
                                          availableSupports: supportManager.availableSupports,
                                          isOnboardingComplete: onboardingManager.isComplete,
                                          therapySettingsViewModelDelegate: deviceDataManager,
                                          presetHistory: temporaryPresetsManager.presetHistory,
                                          deliveryDelegate: deviceDataManager,
                                          deviceManager: deviceDataManager
        )
        
        viewModel.favoriteFoodInsightsDelegate = loopDataManager
        viewModel.smartwatchManagerSettingsViewModel = SmartwatchManagerViewModel(
            image: {[weak self] in self?.deviceDataManager.smartwatchManager?.smallImage },
            name: {[weak self] in self?.deviceDataManager.smartwatchManager?.localizedTitle ?? "" },
            isSetUp: {[weak self] in self?.deviceDataManager.smartwatchManager?.isOnboarded == true },
            availableDevices: deviceDataManager.availableSmartwatchManagers
        )

        viewModel.exerciseDataSharing = exerciseDataSharing
        viewModel.insulinDeliveryHistory = { [weak loopDataManager] days in
            guard let loopDataManager else { throw CancellationError() }
            return try await loopDataManager.insulinDeliveryHistory(days: days)
        }
        viewModel.setupHistory = { [weak settingsManager, weak dosingDecisionStore] in
            let settings = try await settingsManager?.settingsStore?.getStoredSettings() ?? []
            let now = Date()
            let start = settings.map(\.date).min() ?? now
            let experiments = try await ExperimentsHistoryCache().records(since: start, now: now) { readFrom in
                try await dosingDecisionStore?.getDosingDecisions(start: readFrom, end: now, as: ExperimentsRecord.self) ?? []
            }
            return SetupHistory(settings: settings, experiments: experiments, custom: CustomSetupChangeStore().changes)
        }
        viewModel.outcomesPackageBuilder = criticalEventLogExportManager.map { OutcomesPackageBuilder(logs: $0.logs) }

        return viewModel
    }()

    private func launchHomeScreen() async {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(state == .launchHomeScreen)
        
        let viewModel = StatusTableViewModel(
            alertPermissionsChecker: alertPermissionsChecker,
            alertMuter: alertManager.alertMuter,
            deviceDataManager: deviceDataManager,
            onboardingManager: onboardingManager,
            supportManager: supportManager,
            testingScenariosManager: testingScenariosManager,
            settingsManager: settingsManager,
            temporaryPresetsManager: temporaryPresetsManager,
            loopDataManager: loopDataManager,
            diagnosticReportGenerator: self,
            simulatedData: self,
            analyticsServicesManager: analyticsServicesManager,
            servicesManager: servicesManager,
            carbStore: carbStore,
            doseStore: doseStore,
            criticalEventLogExportManager: criticalEventLogExportManager,
            bluetoothStateManager: bluetoothStateManager,
            settingsViewModel: settingsViewModel
        )

        let statusTableView = StatusTableView(viewModel: viewModel)

        self.statusTableViewController = statusTableView.viewController
        
        var rootNavigationController = rootViewController as? RootNavigationController
        if rootNavigationController == nil {
            rootNavigationController = RootNavigationController()
            rootViewController = rootNavigationController
        }

        rootNavigationController?.setViewControllers([
            UIHostingController(
                rootView: statusTableView
                    .environmentObject(deviceDataManager.displayGlucosePreference)
                    .environment(\.appName, Bundle.main.bundleDisplayName)
                    .environment(\.isInvestigationalDevice, FeatureFlags.isInvestigationalDevice)
                    .environment(\.guidanceColors, .default)
                    .environment(\.loopStatusColorPalette, .loopStatus)
                    .environment(\.colorPalette, .default)
                    .environment(\.settingsManager, settingsManager)
                    .environment(\.temporaryPresetsManager, temporaryPresetsManager)
                    .edgesIgnoringSafeArea(.top)
            )
        ], animated: true)

        await deviceDataManager.refreshDeviceData()

        handleRemoteNotificationFromLaunchOptions()

        self.launchOptions = nil

        self.state = state.next

        await alertManager.playbackAlertsFromPersistence()

        if let rootViewController = rootViewController {
            DevelopmentBranchAlerter.alertIfNeeded(viewControllerToPresentFrom: rootViewController)
        }

        // On iOS 26+ builds without the Critical Alerts entitlement, AlarmKit is
        // the audible critical-alert channel. Onboarding requests its
        // authorization, but request it here too for users who onboarded before
        // this build existed. No-op below iOS 26, once decided, or with the
        // entitlement present.
        if !FeatureFlags.criticalAlertsEnabled {
            Task { await CriticalAlertAlarmScheduler.requestAuthorization() }
        }
    }

    // MARK: - Life Cycle

    func didBecomeActive() {
        if let rootViewController = rootViewController {
            AppExpirationAlerter.alertIfNeeded(viewControllerToPresentFrom: rootViewController)
        }
        settingsManager?.didBecomeActive()
        deviceDataManager?.didBecomeActive()
        Task {
            await alertManager?.inferDeliveredLoopNotRunningNotifications()
        }

        widgetLog.default("Refreshing widget. Reason: App didBecomeActive")
        WidgetCenter.shared.reloadAllTimelines()
    }

    func willEnterForeground() {
        analyticsServicesManager.didEnterForeground()
    }

    func didEnterBackground() {
        analyticsServicesManager.didEnterBackground()
    }

    func didReceiveTouch() {
        analyticsServicesManager.didReceiveTouch()
    }

    // MARK: - Remote Notification
    
    func remoteNotificationRegistrationDidFinish(_ result: Swift.Result<Data,Error>) {
        if case .success(let token) = result {
            log.default("DeviceToken: %{public}@", token.hexadecimalString)
        }
        settingsManager.remoteNotificationRegistrationDidFinish(result)
    }

    private func handleRemoteNotificationFromLaunchOptions() {
        handleRemoteNotification(launchOptions?[.remoteNotification] as? [String: AnyObject])
    }

    @discardableResult
    func handleRemoteNotification(_ notification: [String: AnyObject]?) -> Bool {
        guard let notification = notification else {
            return false
        }
        servicesManager.handleRemoteNotification(notification)
        return true
    }
    
    // MARK: - Deeplinking
    
    func handle(_ url: URL) -> Bool {
        guard let deeplink = Deeplink(url: url) else {
            // Not one of Loop's own links: offer it to the watch plugin, for a
            // companion app's callback such as a watch picker.
            return deviceDataManager?.smartwatchManager?.hostDidReceiveURL(url) ?? false
        }

        analyticsServicesManager.didOpenFromLink()

        switch deeplink {
        case let .carbEntry(carbEntryLink):
            if let carbEntryLink {
                switch carbEntryLink {
                case let .carbEntryDetected(value):
                    statusTableViewController?.presentCarbEntryScreen(nil, value: value)
                }
            } else {
                statusTableViewController?.presentCarbEntryScreen(nil)
            }
        case .preMeal:
            statusTableViewController?.presentPresets()
        case .bolus:
            statusTableViewController?.presentBolusScreen()
        case .customPresets:
            statusTableViewController?.presentPresets()
        }
        
        return true
    }

    // MARK: - Continuity

    func userActivity(_ userActivity: NSUserActivity, restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
        if userActivity.activityType == NewCarbEntryIntent.className {
            log.default("Restoring %{public}@ intent", userActivity.activityType)
            rootViewController?.restoreUserActivityState(.forNewCarbEntry())
            return true
        }

        switch userActivity.activityType {
        case NSUserActivity.newCarbEntryActivityType,
             NSUserActivity.viewLoopStatusActivityType:
            log.default("Restoring %{public}@ activity", userActivity.activityType)
            if let rootViewController = rootViewController {
                restorationHandler([rootViewController])
            }
            return true
        default:
            return false
        }
    }

    // MARK: - Interface

    private static let defaultSupportedInterfaceOrientations = UIInterfaceOrientationMask.allButUpsideDown

    var supportedInterfaceOrientations = defaultSupportedInterfaceOrientations {
        didSet {
            if #available(iOS 16.0, *) {
                rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            } else {
                // Fallback on earlier versions
            }
        }
    }

    // MARK: - Private
    
    private func setWhitelistedDevices() {
        var whitelistedCGMs: Set<String> = []
        var whitelistedPumps: Set<String> = []
        
        supportManager.availableSupports.forEach {
            $0.deviceIdentifierWhitelist.cgmDevices.forEach({ whitelistedCGMs.insert($0) })
            $0.deviceIdentifierWhitelist.pumpDevices.forEach({ whitelistedPumps.insert($0) })
        }
        
        deviceDataManager.deviceWhitelist = DeviceWhitelist(cgmDevices: Array(whitelistedCGMs), pumpDevices: Array(whitelistedPumps))
    }

    private func handleRequiredVersionUpdate() {
        settingsManager.mutateLoopSettings { settings in
            settings.dosingEnabled = false
        }
        settingsViewModel.closedLoopPreference = false

        guard !requiredUpdateModalPresented else { return }
        requiredUpdateModalPresented = true

        let appName = Bundle.main.bundleDisplayName
        NotificationManager.sendRequiredUpdateNotification(appName: appName)

        let updateView = RequiredVersionUpdateView(appName: appName) { [weak self] in
            self?.supportManager.openAppStore()
        }
        let hostingController = UIHostingController(rootView: updateView)
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.modalTransitionStyle = .crossDissolve
        hostingController.isModalInPresentation = true
        hostingController.view.backgroundColor = .clear

        rootViewController?.topmostViewController.present(hostingController, animated: true)
    }

    private func isProtectedDataAvailable() -> Bool {
        let fileManager = FileManager.default
        do {
            let documentDirectory = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let fileURL = documentDirectory.appendingPathComponent("protection.test")
            guard fileManager.fileExists(atPath: fileURL.path) else {
                let contents = Data("unimportant".utf8)
                try? contents.write(to: fileURL, options: .completeFileProtectionUntilFirstUserAuthentication)
                // If file doesn't exist, we're at first start, which will be user directed.
                return true
            }
            let contents = try? Data(contentsOf: fileURL)
            return contents != nil
        } catch {
            log.error("Could not create after first unlock test file: %@", String(describing: error))
        }
        return false
    }
    
    private var rootViewController: UIViewController? {
        get { windowProvider?.window?.rootViewController }
        set { windowProvider?.window?.rootViewController = newValue }
    }
    
    private var statusTableViewController: StatusTableViewController?
}

// MARK: - AlertPresenter

extension LoopAppManager: AlertPresenter {
    func present(_ viewControllerToPresent: UIViewController, animated: Bool) async {
        await withCheckedContinuation { continuation in
            self.rootViewController?.topmostViewController.present(viewControllerToPresent, animated: animated) {
                continuation.resume()
            }
        }
    }

    func dismissTopMost(animated: Bool) async {
        await withCheckedContinuation { continuation in
            rootViewController?.topmostViewController.dismiss(animated: animated) {
                continuation.resume()
            }
        }
    }

    func dismissAlert(_ alertToDismiss: UIAlertController, animated: Bool) async {
        await alertToDismiss.dismiss(animated: animated)
    }
}

// Alerts from the alert manager get their own window, so they never occupy the
// presentation slot of the app's screens and block those screens' own alerts.
@MainActor
final class OverlayAlertPresenter: AlertPresenter {
    private let appWindow: () -> UIWindow?
    private var window: PassthroughWindow?

    init(appWindow: @escaping () -> UIWindow?) {
        self.appWindow = appWindow
    }

    func present(_ viewControllerToPresent: UIViewController, animated: Bool) async {
        guard let root = rootViewController() else {
            return
        }
        await withCheckedContinuation { continuation in
            root.topmostViewController.present(viewControllerToPresent, animated: animated) {
                continuation.resume()
            }
        }
    }

    func dismissTopMost(animated: Bool) async {
        guard let root = window?.rootViewController, root.presentedViewController != nil else {
            return
        }
        await root.topmostViewController.dismiss(animated: animated)
        hideIfIdle()
    }

    func dismissAlert(_ alertToDismiss: UIAlertController, animated: Bool) async {
        await alertToDismiss.dismiss(animated: animated)
        hideIfIdle()
    }

    private func rootViewController() -> UIViewController? {
        if let window {
            window.isHidden = false
            return window.rootViewController
        }
        guard let scene = appWindow()?.windowScene else {
            return nil
        }
        let window = PassthroughWindow(windowScene: scene)
        window.windowLevel = .alert
        window.rootViewController = OverlayRootViewController(appWindow: appWindow) { [weak self] in
            self?.hideIfIdle()
        }
        window.isHidden = false
        self.window = window
        return window.rootViewController
    }

    private func hideIfIdle() {
        if window?.rootViewController?.presentedViewController == nil {
            window?.isHidden = true
        }
    }
}

private final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard rootViewController?.presentedViewController != nil else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

private final class OverlayRootViewController: UIViewController {
    private let appWindow: () -> UIWindow?
    private let didDismiss: () -> Void

    init(appWindow: @escaping () -> UIWindow?, didDismiss: @escaping () -> Void) {
        self.appWindow = appWindow
        self.didDismiss = didDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appWindow()?.rootViewController?.supportedInterfaceOrientations ?? super.supportedInterfaceOrientations
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        appWindow()?.rootViewController?.topmostViewController.preferredStatusBarStyle ?? super.preferredStatusBarStyle
    }

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        super.dismiss(animated: flag) { [didDismiss] in
            completion?()
            didDismiss()
        }
    }
}

extension UIViewController {
    func dismiss(animated flag: Bool) async {
        await withCheckedContinuation { continuation in
            self.dismiss(animated: flag) {
                continuation.resume()
            }
        }
    }
}

@MainActor
protocol DisplayGlucoseUnitBroadcaster: AnyObject {
    func addDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver)
    func removeDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver)
    func notifyObserversOfDisplayGlucoseUnitChange(to displayGlucoseUnit: LoopUnit)
}

extension LoopAppManager: DisplayGlucoseUnitBroadcaster {
    func addDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver) {
        displayGlucoseUnitObservers.insert(observer)
        Task { @MainActor in
            observer.unitDidChange(to: self.displayGlucosePreference.unit)
        }
    }

    func removeDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver) {
        displayGlucoseUnitObservers.remove(observer)
        displayGlucoseUnitObservers.cleanupDeallocatedElements()
    }

    func notifyObserversOfDisplayGlucoseUnitChange(to displayGlucoseUnit: LoopUnit) {
        self.displayGlucoseUnitObservers.forEach {
            $0.unitDidChange(to: displayGlucoseUnit)
        }
    }
}

// MARK: - DeviceOrientationController

extension LoopAppManager: @preconcurrency DeviceOrientationController {
    func setDefaultSupportedInferfaceOrientations() {
        supportedInterfaceOrientations = Self.defaultSupportedInterfaceOrientations
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension LoopAppManager: UNUserNotificationCenterDelegate {

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        switch notification.request.identifier {
        // TODO: Until these notifications are converted to use the new alert system, they shall still show in the foreground
        case LoopNotificationCategory.bolusFailure.rawValue,
             LoopNotificationCategory.pumpBatteryLow.rawValue,
             LoopNotificationCategory.pumpExpired.rawValue,
             LoopNotificationCategory.pumpFault.rawValue,
             LoopNotificationCategory.remoteBolus.rawValue,
             LoopNotificationCategory.remoteBolusFailure.rawValue,
             LoopNotificationCategory.remoteCarbs.rawValue,
             LoopNotificationCategory.remoteCarbsFailure.rawValue,
             LoopNotificationCategory.missedMeal.rawValue,
             LoopNotificationCategory.requiredUpdate.rawValue:
            completionHandler([.badge, .sound, .list, .banner])
        default:
            // For all others, banners are not to be displayed while in the foreground
            completionHandler([.badge, .sound, .list])
        }
    }


    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        log.default("didReceive UNNotificationResponse: %{public}@", String(describing: response))
        switch response.actionIdentifier {
        case NotificationManager.Action.retryBolus.rawValue:
            if  let units = response.notification.request.content.userInfo[LoopNotificationUserInfoKey.bolusAmount.rawValue] as? Double,
                let startDate = response.notification.request.content.userInfo[LoopNotificationUserInfoKey.bolusStartDate.rawValue] as? Date,
                let activationTypeRawValue = response.notification.request.content.userInfo[LoopNotificationUserInfoKey.bolusActivationType.rawValue] as? BolusActivationType.RawValue,
                let activationType = BolusActivationType(rawValue: activationTypeRawValue),
                startDate.timeIntervalSinceNow >= TimeInterval(minutes: -5)
            {
                analyticsServicesManager.didRetryBolus()
                let decisionId = UUID(uuidString: response.notification.request.content.userInfo[LoopNotificationUserInfoKey.decisionId.rawValue] as? String ?? "")
                try? await deviceDataManager?.enactBolus(units: units, metadata: DoseMetadata(origin: .user, device: .phone, decisionId: decisionId), activationType: activationType)
            }
        case NotificationManager.Action.acknowledgeAlert.rawValue:
            let userInfo = response.notification.request.content.userInfo
            if let alertIdentifier = userInfo[LoopNotificationUserInfoKey.alertTypeID.rawValue] as? LoopKit.Alert.AlertIdentifier,
               let managerIdentifier = userInfo[LoopNotificationUserInfoKey.managerIDForAlert.rawValue] as? String
            {
                try? await alertManager?.acknowledgeAlert(identifier: Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier:
                                                                                    alertIdentifier))
            }

        case UNNotificationDefaultActionIdentifier:
            analyticsServicesManager.didOpenFromNotification()
            guard response.notification.request.identifier == LoopNotificationCategory.missedMeal.rawValue else {
                break
            }

            let carbActivity = NSUserActivity.forNewCarbEntry()
            let userInfo = response.notification.request.content.userInfo
            
            if
                let mealTime = userInfo[LoopNotificationUserInfoKey.missedMealTime.rawValue] as? Date,
                let carbAmount = userInfo[LoopNotificationUserInfoKey.missedMealCarbAmount.rawValue] as? Double
            {
                let missedEntry = NewCarbEntry(syncIdentifier: UUID().uuidString, quantity: LoopQuantity(unit: .gram,
                                                                         doubleValue: carbAmount),
                                                    startDate: mealTime,
                                                    foodType: nil,
                                                    absorptionTime: nil)
                carbActivity.update(from: missedEntry, isMissedMeal: true)
            }
            
            rootViewController?.restoreUserActivityState(carbActivity)
            
        default:
            let userInfo = response.notification.request.content.userInfo
            if let alertIdentifier = userInfo[LoopNotificationUserInfoKey.alertTypeID.rawValue] as? LoopKit.Alert.AlertIdentifier,
               let managerIdentifier = userInfo[LoopNotificationUserInfoKey.managerIDForAlert.rawValue] as? String
            {
                let identifier = Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: alertIdentifier)
                try? await alertManager.userDidSelectAction(alertIdentifier: identifier, actionIdentifier: response.actionIdentifier)
            }
        }
    }

}


// MARK: - UNUserNotificationCenterDelegate

extension LoopAppManager: TemporaryScheduleOverrideHistoryDelegate {
    nonisolated func temporaryScheduleOverrideHistoryDidUpdate(_ history: TemporaryScheduleOverrideHistory) {
        Task {
            await remoteDataServicesManager.triggerUpload(for: .overrides)
        }
    }
}

extension LoopAppManager: ResetLoopManagerDelegate {
    func askUserToConfirmLoopReset() {
        resetLoopManager.askUserToConfirmLoopReset()
    }
    
    func presentConfirmationAlert(confirmAction: @escaping (PumpManager?, @escaping () -> Void) -> Void, cancelAction: @escaping () -> Void) {
        Task {
            await alertManager.presentLoopResetConfirmationAlert(
                confirmAction: { [weak self] completion in
                    confirmAction(self?.deviceDataManager.pumpManager, completion)
                },
                cancelAction: cancelAction
            )
        }
    }
    
    func loopWillReset() {
        supportManager.availableSupports.forEach { supportUI in
            supportUI.loopWillReset()
        }
    }
    
    func loopDidReset() {
        supportManager.availableSupports.forEach { supportUI in
            supportUI.loopDidReset()
        }
    }
    
    func resetTestingData(completion: @escaping () -> Void) {
        Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    try? await self?.deviceDataManager.deleteTestingCGMData()
                }
                group.addTask {
                    try? await self?.deviceDataManager?.deleteTestingPumpData()
                }
                
                await group.waitForAll()
                completion()
            }
        }
    }
}

// MARK: - ServicesManagerDosingDelegate

extension LoopAppManager: ServicesManagerDosingDelegate {
    func deliverBolus(amountInUnits: Double, decisionId: UUID?, request: RemoteRequest?) async throws {
        try await deviceDataManager.enactBolus(units: amountInUnits, metadata: DoseMetadata(origin: .remote, decisionId: decisionId, remoteRequest: request), activationType: .manualNoRecommendation)
    }
}

protocol DiagnosticReportGenerator: AnyObject {
    func generateDiagnosticReport() async -> String
}


extension LoopAppManager: DiagnosticReportGenerator {
    /// Generates a diagnostic report about the current state
    ///
    /// This operation is performed asynchronously and the completion will be executed on an arbitrary background queue.
    ///
    /// - parameter completion: A closure called once the report has been generated. The closure takes a single argument of the report string.
    func generateDiagnosticReport() async -> String {

        let submodulesInfo = BuildDetails.default.submodules
            .sorted(by: { $0.key < $1.key })
            .map { key, value in
                "*   \(key): \(value.branch), \(value.commitSHA)"
            }
            .joined(separator: "\n")

        let entries: [String] = [
            "## Build Details",
            "* appNameAndVersion: \(Bundle.main.localizedNameAndVersion)",
            "* profileExpiration: \(BuildDetails.default.profileExpirationString)",
            "* sourceRoot: \(BuildDetails.default.sourceRoot ?? "N/A")",
            "* buildDateString: \(BuildDetails.default.buildDateString ?? "N/A")",
            "* xcodeVersion: \(BuildDetails.default.xcodeVersion ?? "N/A")",
            "* Workspace branch: \(BuildDetails.default.workspaceGitBranch ?? "N/A")",
            "* Workspace SHA: \(BuildDetails.default.workspaceGitRevision ?? "N/A")",
            "* Customizations: \(BuildDetails.default.customizations.isEmpty ? "None" : BuildDetails.default.customizations.joined(separator: ", "))",
            "* Submodule name: branch, SHA",
            "\(submodulesInfo)",
            "* Version history (first launch, newest first):",
            UserDefaults.standard.versionHistory.map { "*   \($0)" }.joined(separator: "\n"),
            "",
            "## FeatureFlags",
            "\(FeatureFlags)",
            "",
            await alertManager.generateDiagnosticReport(),
            await deviceDataManager.generateDiagnosticReport(),
            "",
            remoteDataServicesManager.generateDiagnosticReport(),
            "",
            servicesManager.generateDiagnosticReport(),
            "",
            String(reflecting: self.watchManager!),
            "",
            String(reflecting: self.statusExtensionManager!),
            "",
            await loopDataManager.generateDiagnosticReport(),
            "",
            await self.glucoseStore.generateDiagnosticReport(),
            "",
            await self.carbStore.generateDiagnosticReport(),
            "",
            await self.doseStore.generateDiagnosticReport(),
            "",
            await self.mealDetectionManager.generateDiagnosticReport(),
            "",
            await UNUserNotificationCenter.current().generateDiagnosticReport(),
            "",
            UIDevice.current.generateDiagnosticReport(),
            ""
        ]
        return entries.joined(separator: "\n")
    }
}


// MARK: SimulatedData

@MainActor
protocol SimulatedData {
    func generateSimulatedHistoricalCoreData(completion: @escaping (Error?) -> Void)
    func purgeHistoricalCoreData(completion: @escaping (Error?) -> Void)
}

extension LoopAppManager: SimulatedData {
    func generateSimulatedHistoricalCoreData(completion: @escaping (Error?) -> Void) {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        guard settingsManager.settingsStore != nil else {
            fatalError("\(#function) invoke with no settings store")
        }

        Task { @MainActor in
            do {
                try await settingsManager.settingsStore?.generateSimulatedHistoricalSettingsObjects()
                try await self.doseStore.generateSimulatedHistoricalPumpEvents()
                try await self.glucoseStore.generateSimulatedHistoricalGlucoseObjects()
                try await self.carbStore.generateSimulatedHistoricalCarbObjects()
                try await self.dosingDecisionStore.generateSimulatedHistoricalDosingDecisionObjects()
                try await self.deviceDataManager.deviceLog.generateSimulatedHistoricalDeviceLogEntries()
                try await self.alertManager.alertStore.generateSimulatedHistoricalStoredAlerts()
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    func purgeHistoricalCoreData(completion: @escaping (Error?) -> Void) {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        alertManager.alertStore.purgeHistoricalStoredAlerts() { error in
            guard error == nil else {
                completion(error)
                return
            }
            self.deviceDataManager.deviceLog.purgeHistoricalDeviceLogEntries() { error in
                guard error == nil else {
                    completion(error)
                    return
                }
                Task { @MainActor in
                    do {
                        try await self.doseStore.purgeHistoricalPumpEvents()
                        try await self.glucoseStore.purgeHistoricalGlucoseObjects()
                        try await self.dosingDecisionStore.purgeHistoricalDosingDecisionObjects()
                    } catch {
                        completion(error)
                        return
                    }
                    self.carbStore.purgeHistoricalCarbObjects() { error in
                        guard error == nil else {
                            completion(error)
                            return
                        }
                        self.settingsManager.purgeHistoricalSettingsObjects(completion: completion)
                    }
                }
            }
        }
    }
}

