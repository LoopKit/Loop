//
//  ServicesManager.swift
//  Loop
//
//  Created by Darin Krauss on 5/22/19.
//  Copyright © 2019 LoopKit Authors. All rights reserved.
//

import os.log
import LoopKit
import LoopKitUI
import LoopCore
import Combine

@MainActor
class ServicesManager {

    private let pluginManager: PluginManager

    private let alertManager: AlertManager

    let analyticsServicesManager: AnalyticsServicesManager

    let loggingServicesManager: LoggingServicesManager

    let remoteDataServicesManager: RemoteDataServicesManager
    
    let settingsManager: SettingsManager
    
    weak var servicesManagerDelegate: ServicesManagerDelegate?
    weak var servicesManagerDosingDelegate: ServicesManagerDosingDelegate?
    weak var supportManager: SupportManager?
    weak var therapyProfileDelegate: TherapyProfileDelegate?
    
    private var services = [Service]()

    private let servicesLock = UnfairLock()

    private let log = OSLog(category: "ServicesManager")
    
    lazy private var cancellables = Set<AnyCancellable>()

    @PersistedProperty(key: "Services")
    var rawServices: [Service.RawValue]?

    init(
        pluginManager: PluginManager,
        alertManager: AlertManager,
        analyticsServicesManager: AnalyticsServicesManager,
        loggingServicesManager: LoggingServicesManager,
        remoteDataServicesManager: RemoteDataServicesManager,
        settingsManager: SettingsManager,
        servicesManagerDelegate: ServicesManagerDelegate,
        servicesManagerDosingDelegate: ServicesManagerDosingDelegate
    ) {
        self.pluginManager = pluginManager
        self.alertManager = alertManager
        self.analyticsServicesManager = analyticsServicesManager
        self.loggingServicesManager = loggingServicesManager
        self.remoteDataServicesManager = remoteDataServicesManager
        self.settingsManager = settingsManager
        self.servicesManagerDelegate = servicesManagerDelegate
        self.servicesManagerDosingDelegate = servicesManagerDosingDelegate
        restoreState()
    }

    public var availableServices: [ServiceDescriptor] {
        return pluginManager.availableServices + availableStaticServices
    }

    func setupService(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<ServiceViewController, Service>, Error> {
        switch setupServiceUI(withIdentifier: identifier) {
        case .failure(let error):
            return .failure(error)
        case .success(let success):
            switch success {
            case .userInteractionRequired(let viewController):
                return .success(.userInteractionRequired(viewController))
            case .createdAndOnboarded(let serviceUI):
                return .success(.createdAndOnboarded(serviceUI))
            }
        }
    }

    struct UnknownServiceIdentifierError: Error {}
    
    fileprivate func setupServiceUI(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<ServiceViewController, ServiceUI>, Error> {
        guard let serviceUIType = serviceUITypeByIdentifier(identifier) else {
            return .failure(UnknownServiceIdentifierError())
        }

        let result = serviceUIType.setupViewController(colorPalette: .default, pluginHost: self, allowDebugFeatures: FeatureFlags.allowDebugFeatures)
        if case .createdAndOnboarded(let serviceUI) = result {
            serviceOnboarding(didCreateService: serviceUI)
            serviceOnboarding(didOnboardService: serviceUI)
        }

        return .success(result)
    }

    func serviceUITypeByIdentifier(_ identifier: String) -> ServiceUI.Type? {
        return pluginManager.getServiceTypeByIdentifier(identifier) ?? staticServicesByIdentifier[identifier] as? ServiceUI.Type
    }

    private func serviceTypeFromRawValue(_ rawValue: Service.RawStateValue) -> Service.Type? {
        guard let identifier = rawValue["serviceIdentifier"] as? String else {
            return nil
        }

        return serviceUITypeByIdentifier(identifier)
    }

    private func serviceFromRawValue(_ rawValue: Service.RawStateValue) -> Service? {
        guard let serviceType = serviceTypeFromRawValue(rawValue),
            let rawState = rawValue["state"] as? Service.RawStateValue
            else {
                return nil
        }

        return serviceType.init(rawState: rawState)
    }

    public var activeServices: [Service] {
        return servicesLock.withLock { services }
    }

    public func getServices() -> [Service] {
        return servicesLock.withLock { services }
    }

    public func addActiveService(_ service: Service) {
        servicesLock.withLock {
            service.serviceDelegate = self
            service.stateDelegate = self

            services.append(service)

            if let analyticsService = service as? AnalyticsService {
                analyticsServicesManager.addService(analyticsService)
            }
            if let loggingService = service as? LoggingService {
                loggingServicesManager.addService(loggingService)
            }
            if let remoteDataService = service as? RemoteDataService {
                remoteDataServicesManager.addService(remoteDataService)
            }
            if let provider = service as? SupportProviding {
                supportManager?.addSupport(provider.createSupport())
            }

            saveState()
        }
    }

    public func removeActiveService(_ service: Service) {
        servicesLock.withLock {
            if let provider = service as? SupportProviding {
                supportManager?.removeSupport(provider.createSupport())
            }
            if let remoteDataService = service as? RemoteDataService {
                remoteDataServicesManager.removeService(remoteDataService)
            }
            if let loggingService = service as? LoggingService {
                loggingServicesManager.removeService(loggingService)
            }
            if let analyticsService = service as? AnalyticsService {
                analyticsServicesManager.removeService(analyticsService)
            }

            services.removeAll { $0.pluginIdentifier == service.pluginIdentifier }

            service.serviceDelegate = nil
            service.stateDelegate = nil

            saveState()
        }
    }

    private func saveState() {
        rawServices = services.compactMap { $0.rawValue }
        UserDefaults.appGroup?.clearLegacyServicesState()
    }

    private func restoreState() {
        let rawServices = rawServices ?? UserDefaults.appGroup?.legacyServicesState ?? []
        rawServices.forEach { rawValue in
            if let service = serviceFromRawValue(rawValue) {
                service.serviceDelegate = self
                service.stateDelegate = self

                services.append(service)

                if let analyticsService = service as? AnalyticsService {
                    analyticsServicesManager.restoreService(analyticsService)
                }
                if let loggingService = service as? LoggingService {
                    loggingServicesManager.restoreService(loggingService)
                }
                if let remoteDataService = service as? RemoteDataService {
                    remoteDataServicesManager.restoreService(remoteDataService)
                }
            }
        }
    }
    
    func handleRemoteNotification(_ notification: [String: AnyObject]) {
        Task {
            log.default("Remote Notification: Handling notification %{public}@", notification)
            
            guard FeatureFlags.remoteCommandsEnabled else {
                log.error("Remote Notification: Remote Commands not enabled.")
                return
            }
            
            let backgroundTask = await beginBackgroundTask(name: "Handle Remote Notification")
            do {
                try await remoteDataServicesManager.remoteNotificationWasReceived(notification)
            } catch {
                log.error("Remote Notification: Error: %{public}@", String(describing: error))
            }
            
            await endBackgroundTask(backgroundTask)
            log.default("Remote Notification: Finished handling")
        }
    }
    
    private func beginBackgroundTask(name: String) async -> UIBackgroundTaskIdentifier? {
        var backgroundTask: UIBackgroundTaskIdentifier?
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: name) {
            guard let backgroundTask = backgroundTask else {return}
            Task {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
            
            self.log.error("Background Task Expired: %{public}@", name)
        }
        
        return backgroundTask
    }
    
    private func endBackgroundTask(_ backgroundTask: UIBackgroundTaskIdentifier?) async {
        guard let backgroundTask else {return}
        UIApplication.shared.endBackgroundTask(backgroundTask)
    }
}

public protocol ServicesManagerDosingDelegate: AnyObject {
    func deliverBolus(amountInUnits: Double, decisionId: UUID?, request: DoseMetadata.RemoteRequest?) async throws
}

public protocol ServicesManagerDelegate: AnyObject {
    func enactOverride(name: String, duration: TemporaryScheduleOverride.Duration?, remoteAddress: String) async throws
    func cancelCurrentOverride() async throws
    func deliverCarbs(amountInGrams: Double, absorptionTime: TimeInterval?, foodType: String?, startDate: Date?) async throws
}

// MARK: - StatefulPluggableDelegate
extension ServicesManager: StatefulPluggableDelegate {
    func pluginDidUpdateState(_ plugin: StatefulPluggable) {
        saveState()
    }

    func pluginWantsDeletion(_ plugin: StatefulPluggable) {
        guard let service = plugin as? Service else { return }
        log.default("Service with identifier '%{public}@' deleted", service.pluginIdentifier)
        removeActiveService(service)
    }
}

// MARK: - PluginHost
extension ServicesManager: PluginHost {
    nonisolated var hostIdentifier: String {
        return Bundle.main.hostIdentifier
    }

    nonisolated var hostVersion: String {
        return Bundle.main.hostVersion
    }
}

// MARK: - ServiceDelegate

extension ServicesManager: ServiceDelegate {
    func enactRemoteOverride(name: String, durationTime: TimeInterval?, remoteAddress: String) async throws {
        
        var duration: TemporaryScheduleOverride.Duration? = nil
        if let durationTime = durationTime {
            
            guard durationTime <= LoopConstants.maxOverrideDurationTime else {
                throw OverrideActionError.durationExceedsMax(LoopConstants.maxOverrideDurationTime)
            }
            
            guard durationTime >= 0 else {
                throw OverrideActionError.negativeDuration
            }
            
            if durationTime == 0 {
                duration = .indefinite
            } else {
                duration = .finite(durationTime)
            }
        }
        
        try await servicesManagerDelegate?.enactOverride(name: name, duration: duration, remoteAddress: remoteAddress)
        await remoteDataServicesManager.performUpload(for: .overrides)
    }
    
    enum OverrideActionError: LocalizedError {
        
        case durationExceedsMax(TimeInterval)
        case negativeDuration
        
        var errorDescription: String? {
            switch self {
            case .durationExceedsMax(let maxDurationTime):
                return String(format: NSLocalizedString("Duration exceeds: %1$.1f hours", comment: "Override error description: duration exceed max (1: max duration in hours)."), maxDurationTime.hours)
            case .negativeDuration:
                return String(format: NSLocalizedString("Negative duration not allowed", comment: "Override error description: negative duration error."))
            }
        }
    }
    
    func cancelRemoteOverride() async throws {
        try await servicesManagerDelegate?.cancelCurrentOverride()
        await remoteDataServicesManager.performUpload(for: .overrides)
    }
    
    func deliverRemoteCarbs(amountInGrams: Double, absorptionTime: TimeInterval?, foodType: String?, startDate: Date?) async throws {
        do {
            try await servicesManagerDelegate?.deliverCarbs(amountInGrams: amountInGrams, absorptionTime: absorptionTime, foodType: foodType, startDate: startDate)
            NotificationManager.sendRemoteCarbEntryNotification(amountInGrams: amountInGrams)
            await remoteDataServicesManager.performUpload(for: .carb)
            analyticsServicesManager.didAddCarbs(source: "Remote")
        } catch {
            NotificationManager.sendRemoteCarbEntryFailureNotification(for: error, amountInGrams: amountInGrams)
            throw error
        }
    }
    
    func deliverRemoteBolus(amountInUnits: Double, decisionId: UUID?) async throws {
        try await deliverRemoteBolus(amountInUnits: amountInUnits, decisionId: decisionId, request: nil)
    }

    func deliverRemoteBolus(amountInUnits: Double, decisionId: UUID?, request: DoseMetadata.RemoteRequest?) async throws {
        do {
            
            guard amountInUnits > 0 else {
                throw BolusActionError.invalidBolus
            }
            
            guard let maxBolusAmount = settingsManager.loopSettings.maximumBolus else {
                throw BolusActionError.missingMaxBolus
            }
            
            guard amountInUnits <= maxBolusAmount else {
                throw BolusActionError.exceedsMaxBolus
            }
            
            try await servicesManagerDosingDelegate?.deliverBolus(amountInUnits: amountInUnits, decisionId: decisionId, request: request)
            NotificationManager.sendRemoteBolusNotification(amount: amountInUnits)
            await remoteDataServicesManager.performUpload(for: .dose)
            analyticsServicesManager.didBolus(source: "Remote")
        } catch {
            NotificationManager.sendRemoteBolusFailureNotification(for: error, amountInUnits: amountInUnits)
            throw error
        }
    }
    
    nonisolated var supportedRemoteActions: Set<RemoteActionKind> {
        let actions: Set<RemoteActionKind> = [.override, .cancelOverride, .carbs, .bolus]
        return actions.union(RemoteActionKind.profileActions)
    }

    func switchRemoteTherapyProfile(name: String, expectedFingerprint: String, request: DoseMetadata.RemoteRequest?) async throws {
        do {
            try await availableTherapyProfileDelegate().activateTherapyProfile(named: name, expectedFingerprint: expectedFingerprint, trigger: .remote, request: request)
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Profile '%1$@' activated", comment: "Remote profile switch notification (1: profile name)"), name), request: request), category: .remoteProfile)
        } catch {
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Profile '%1$@' not activated: %2$@", comment: "Remote profile switch failure notification (1: profile name, 2: reason)"), name, error.localizedDescription), request: request), category: .remoteProfileFailure)
            throw error
        }
        await remoteDataServicesManager.performUpload(for: .settings)
    }

    func saveRemoteTherapyProfile(_ profile: TherapyProfile, originalName: String?, expectedFingerprint: String?, request: DoseMetadata.RemoteRequest?) async throws {
        do {
            if originalName != nil, expectedFingerprint == nil {
                throw TherapyProfileError.fingerprintRequired
            }
            try await availableTherapyProfileDelegate().saveTherapyProfile(profile, originalName: originalName, expectedFingerprint: expectedFingerprint)
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Profile '%1$@' saved", comment: "Remote profile save notification (1: profile name)"), profile.name), request: request), category: .remoteProfile)
        } catch {
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Profile '%1$@' not saved: %2$@", comment: "Remote profile save failure notification (1: profile name, 2: reason)"), profile.name, error.localizedDescription), request: request), category: .remoteProfileFailure)
            throw error
        }
        await remoteDataServicesManager.performUpload(for: .settings)
    }

    func deleteRemoteTherapyProfile(name: String, expectedFingerprint: String, request: DoseMetadata.RemoteRequest?) async throws {
        do {
            let delegate = try availableTherapyProfileDelegate()
            let removedSwitches = delegate.scheduledProfileSwitches.filter { $0.profileName == name }.count
            try await delegate.deleteTherapyProfile(named: name, expectedFingerprint: expectedFingerprint)
            var message = String(format: NSLocalizedString("Profile '%1$@' deleted", comment: "Remote profile delete notification (1: profile name)"), name)
            if removedSwitches > 0 {
                message += ", " + String(format: NSLocalizedString("%1$d scheduled switches removed", comment: "Remote profile delete notification: scheduled switches to the deleted profile were removed (1: number of scheduled switches)"), removedSwitches)
            }
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(message, request: request), category: .remoteProfile)
        } catch {
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Profile '%1$@' not deleted: %2$@", comment: "Remote profile delete failure notification (1: profile name, 2: reason)"), name, error.localizedDescription), request: request), category: .remoteProfileFailure)
            throw error
        }
        await remoteDataServicesManager.performUpload(for: .settings)
    }

    func saveRemoteScheduledProfileSwitches(_ entries: [ScheduledProfileSwitch], expectedFingerprint: String, request: DoseMetadata.RemoteRequest?) async throws {
        do {
            try await availableTherapyProfileDelegate().saveScheduledProfileSwitches(entries, expectedFingerprint: expectedFingerprint)
            let descriptions = ScheduledProfileSwitches.sortedAsWeek(entries).map { entry in
                entry.paused
                    ? String(format: NSLocalizedString("%1$@ (paused)", comment: "A paused scheduled switch in a notification (1: scheduled switch)"), entry.localizedDescription)
                    : entry.localizedDescription
            }
            let message = descriptions.isEmpty
                ? NSLocalizedString("All scheduled switches were removed remotely", comment: "Remote scheduled switches notification when the list was cleared")
                : String(format: NSLocalizedString("Scheduled switches changed remotely: %1$@", comment: "Remote scheduled switches notification (1: the scheduled switches)"), descriptions.joined(separator: ", "))
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(message, request: request), category: .remoteProfile)
        } catch {
            NotificationManager.sendRemoteTherapyProfileNotification(message: Self.remoteMessage(String(format: NSLocalizedString("Scheduled switches not saved: %1$@", comment: "Remote scheduled switches failure notification (1: reason)"), error.localizedDescription), request: request), category: .remoteProfileFailure)
            throw error
        }
        await remoteDataServicesManager.performUpload(for: .settings)
    }

    /// `message` with who sent the remote command, when the service says.
    private static func remoteMessage(_ message: String, request: DoseMetadata.RemoteRequest?) -> String {
        guard let requester = request?.requester, !requester.isEmpty else {
            return message
        }
        return String(format: NSLocalizedString("%1$@ (from %2$@)", comment: "Remote profile notification with who sent the command (1: message, 2: sender)"), message, requester)
    }

    private func availableTherapyProfileDelegate() throws -> TherapyProfileDelegate {
        guard let therapyProfileDelegate else {
            throw TherapyProfileActionError.unavailable
        }
        return therapyProfileDelegate
    }

    enum TherapyProfileActionError: LocalizedError {

        case unavailable

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return NSLocalizedString("Profiles are not available", comment: "Therapy profile action error description: no profile handler.")
            }
        }
    }

    enum BolusActionError: LocalizedError {
        
        case invalidBolus
        case missingMaxBolus
        case exceedsMaxBolus
        
        var errorDescription: String? {
            switch self {
            case .invalidBolus:
                return NSLocalizedString("Invalid Bolus Amount", comment: "Bolus error description: invalid bolus amount.")
            case .missingMaxBolus:
                return NSLocalizedString("Missing maximum allowed bolus in settings", comment: "Bolus error description: missing maximum bolus in settings.")
            case .exceedsMaxBolus:
                return NSLocalizedString("Exceeds maximum allowed bolus in settings", comment: "Bolus error description: bolus exceeds maximum bolus in settings.")
            }
        }
    }
}

extension ServicesManager: AlertIssuer {
    func issueAlert(_ alert: Alert) async {
        await alertManager.issueAlert(alert)
    }

    func retractAlert(identifier: Alert.Identifier) async {
        await alertManager.retractAlert(identifier: identifier)
    }
}

extension ServicesManager: ActiveServicesProvider { }

// MARK: - ServiceOnboardingDelegate

extension ServicesManager: ServiceOnboardingDelegate {
    func serviceOnboarding(didCreateService service: Service) {
        log.default("Service with identifier '%{public}@' created", service.pluginIdentifier)
        addActiveService(service)
    }

    func serviceOnboarding(didOnboardService service: Service) {
        precondition(service.isOnboarded)
        log.default("Service with identifier '%{public}@' onboarded", service.pluginIdentifier)
    }
}

extension ServicesManager {
    var availableSupports: [SupportUI] {
        activeServices.compactMap { ($0 as? SupportUI) ?? ($0 as? SupportProviding)?.createSupport() }
    }

    func generateDiagnosticReport() -> String {
        var report = ["## ServicesManager"]
        for service in activeServices {
            report += ["", String(reflecting: service)]
        }
        return report.joined(separator: "\n")
    }
}

// Service extension for rawValue
extension Service {
    typealias RawValue = [String: Any]

    var rawValue: RawValue {
        return [
            "serviceIdentifier": pluginIdentifier,
            "state": rawState
        ]
    }
}
