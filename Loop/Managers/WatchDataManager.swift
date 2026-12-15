//
//  WatchDataManager.swift
//  Loop
//
//  Created by Nathan Racklyeft on 5/29/16.
//  Copyright © 2016 Nathan Racklyeft. All rights reserved.
//

import HealthKit
import UIKit
import WatchConnectivity
import LoopKit
import LoopCore


enum WatchDataManagerError: Error {
    case decodingError
    case expiredBolusRecommendation
}

/// A bolus the pump refused outright. The phone composes the whole message, because it
/// is the side that knows whether a carb entry came with the bolus.
struct WatchBolusNotDeliveredError: Error {
    let watchMessage: String

    init(_ error: Error, hadCarbEntry: Bool) {
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let nothingSaved = hadCarbEntry
            ? NSLocalizedString("Your carb entry has not been saved, so you do not need to enter it again.", comment: "Reassurance on the watch that a carb entry behind a refused bolus was not saved")
            : NSLocalizedString("Nothing has been saved.", comment: "Reassurance on the watch that a refused bolus saved nothing")
        watchMessage = reason + "\n\n" + nothingSaved
    }
}

struct WatchCarbsNotSavedAfterBolusError: Error {}

@MainActor
final class WatchDataManager: NSObject {

    private unowned let deviceManager: DeviceDataManager
    private unowned let settingsManager: SettingsManager
    private unowned let loopDataManager: LoopDataManager
    private unowned let carbStore: CarbStore
    private unowned let glucoseStore: GlucoseStore
    private unowned let analyticsServicesManager: AnalyticsServicesManager?
    private unowned let temporaryPresetsManager: TemporaryPresetsManager
    private unowned let alertManager: AlertManager

    init(
        deviceManager: DeviceDataManager,
        settingsManager: SettingsManager,
        loopDataManager: LoopDataManager,
        carbStore: CarbStore,
        glucoseStore: GlucoseStore,
        analyticsServicesManager: AnalyticsServicesManager?,
        temporaryPresetsManager: TemporaryPresetsManager,
        alertManager: AlertManager,
        healthStore: HKHealthStore
    ) {
        self.deviceManager = deviceManager
        self.settingsManager = settingsManager
        self.loopDataManager = loopDataManager
        self.carbStore = carbStore
        self.glucoseStore = glucoseStore
        self.analyticsServicesManager = analyticsServicesManager
        self.temporaryPresetsManager = temporaryPresetsManager
        self.alertManager = alertManager
        self.sleepStore = SleepStore(healthStore: healthStore)
        self.lastBedtimeQuery = UserDefaults.appGroup?.lastBedtimeQuery ?? .distantPast
        self.bedtime = UserDefaults.appGroup?.bedtime

        super.init()

        NotificationCenter.default.addObserver(self, selector: #selector(updateWatch(_:)), name: .LoopDataUpdated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(loopCycleCompleted), name: .LoopCycleCompleted, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pumpManagerChanged), name: .PumpManagerChanged, object: deviceManager)

        watchSession?.delegate = self
        watchSession?.activate()

        pumpManagerChanged()
    }

    let log = DiagnosticLog(category: "WatchDataManager")

    var watchSession: WCSession? = {
        if WCSession.isSupported() {
            return WCSession.default
        } else {
            return nil
        }
    }()

    private var lastSentUserInfo: LoopSettingsUserInfo?
    private var lastSentBolusVolumes: [Double]?
    private weak var observedPumpManager: PumpManager?

    private var contextDosingDecisions: [Date: BolusDosingDecision] {
        get { lockedContextDosingDecisions.value }
        set { lockedContextDosingDecisions.value = newValue }
    }
    private var lockedContextDosingDecisions: Locked<[Date: BolusDosingDecision]> = Locked([:])

    private let contextDosingDecisionExpirationDuration: TimeInterval = -.minutes(5)

    let sleepStore: SleepStore
    
    var lastBedtimeQuery: Date {
        didSet {
            UserDefaults.appGroup?.lastBedtimeQuery = lastBedtimeQuery
        }
    }
    
    var bedtime: Date? {
        didSet {
            UserDefaults.appGroup?.bedtime = bedtime
        }
    }
    
    private func updateBedtimeIfNeeded() {
        let now = Date()
        let lastUpdateInterval = now.timeIntervalSince(lastBedtimeQuery)
        
        guard lastUpdateInterval >= TimeInterval(hours: 24) else {
            // increment the bedtime by 1 day if it's before the current time, but we don't need to make another HealthKit query yet
            if let bedtime = bedtime, bedtime < now {
                let calendar = Calendar.current
                let hourComponent = calendar.component(.hour, from: bedtime)
                let minuteComponent = calendar.component(.minute, from: bedtime)
                
                if let newBedtime = calendar.nextDate(after: now, matching: DateComponents(hour: hourComponent, minute: minuteComponent), matchingPolicy: .nextTime) {
                    self.bedtime = newBedtime
                }
            }
            
            return
        }

        sleepStore.getAverageSleepStartTime() { (result) in

            self.lastBedtimeQuery = now
            
            switch result {
                case .success(let bedtime):
                    self.bedtime = bedtime
                case .failure:
                    self.bedtime = nil
            }
        }
    }

    @objc private func updateWatch(_ notification: Notification) {
        guard
            let rawUpdateContext = notification.userInfo?[LoopDataManager.LoopUpdateContextKey] as? LoopUpdateContext.RawValue,
            let updateContext = LoopUpdateContext(rawValue: rawUpdateContext)
        else {
            return
        }

        // Any update context should trigger a watch update
        sendWatchContextIfNeeded()

        if case .preferences = updateContext {
            sendSettingsIfNeeded()
        }
    }

    @objc private func loopCycleCompleted() {
        lastCycleGlucoseDate = loopDataManager.latestGlucose?.startDate
        if let session = watchSession, session.isComplicationEnabled, session.remainingComplicationUserInfoTransfers == 0 {
            analyticsServicesManager?.watchComplicationTransfersExhaustedAtLoopCycle()
        }
        sendWatchContextIfNeeded()
    }

    private var lastComplicationContext: WatchContext?

    /// The glucose the last loop cycle ran on.
    private var lastCycleGlucoseDate: Date?

    private let minTrendDrift: Double = 20
    private lazy var minTrendUnit = LoopUnit.milligramsPerDeciliter

    private func sendSettingsIfNeeded() {
        let userInfo = LoopSettingsUserInfo(
            loopSettings: settingsManager.loopSettings,
            scheduleOverride: temporaryPresetsManager.scheduleOverride,
            showsActivityPresets: temporaryPresetsManager.showsActivityPresets)

        guard let session = watchSession, session.isPaired, session.isWatchAppInstalled else {
            return
        }

        guard case .activated = session.activationState else {
            session.activate()
            return
        }

        guard userInfo != lastSentUserInfo else {
            return
        }

        lastSentUserInfo = userInfo

        // clear any old pending settings transfers
        for transfer in session.outstandingUserInfoTransfers {
            if (transfer.userInfo["name"] as? String) == LoopSettingsUserInfo.name {
                log.default("Cancelling old setings transfer")
                transfer.cancel()
            }
        }

        let rawUserInfo = userInfo.rawValue
        //log.default("Transferring LoopSettingsUserInfo: %{public}@", rawUserInfo)
        session.transferUserInfo(rawUserInfo)
    }

    @objc private func sendSupportedBolusVolumesIfNeeded() {
        guard
            let volumes = deviceManager.pumpManager?.supportedBolusVolumes,
            let session = watchSession,
            session.isPaired,
            session.isWatchAppInstalled
        else {
            return
        }

        guard case .activated = session.activationState else {
            session.activate()
            return
        }

        guard volumes != lastSentBolusVolumes else {
            return
        }

        for xfer in session.outstandingUserInfoTransfers {
            if (xfer.userInfo["name"] as? String) == SupportedBolusVolumesUserInfo.name {
                // We have an outstanding SupportedBolusVolumesUserInfo xfer in progress
                return
            }
        }

        lastSentBolusVolumes = volumes

        log.default("Transferring supported bolus volumes")
        session.transferUserInfo(SupportedBolusVolumesUserInfo(supportedBolusVolumes: volumes).rawValue)
    }

    @objc private func pumpManagerChanged() {
        observedPumpManager?.removeStatusObserver(self)
        observedPumpManager = deviceManager.pumpManager
        observedPumpManager?.addStatusObserver(self, queue: .main)
        sendSupportedBolusVolumesIfNeeded()
        sendWatchContextIfNeeded()
    }

    private func sendWatchContextIfNeeded() {
        guard let session = watchSession, session.isPaired, session.isWatchAppInstalled else {
            return
        }

        guard case .activated = session.activationState else {
            session.activate()
            return
        }

        // Each context runs a bolus recommendation; requests made while one is built share the next.
        guard watchContextTask == nil else {
            watchContextRequested = true
            return
        }
        watchContextTask = Task {
            repeat {
                watchContextRequested = false
                let context = await createWatchContext()
                self.sendWatchContext(context)
            } while watchContextRequested
            watchContextTask = nil
        }
    }

    private var watchContextTask: Task<Void, Never>?
    private var watchContextRequested = false

    private func sendWatchContext(_ context: WatchContext) {
        guard let session = watchSession, session.isPaired, session.isWatchAppInstalled else {
            return
        }

        guard case .activated = session.activationState else {
            session.activate()
            return
        }

        let complicationShouldUpdate: Bool
        updateBedtimeIfNeeded()

        if let lastContext = lastComplicationContext,
            let lastGlucose = lastContext.glucose, let lastGlucoseDate = lastContext.glucoseDate,
            let newGlucose = context.glucose, let newGlucoseDate = context.glucoseDate
        {
            let enoughTimePassed = newGlucoseDate.timeIntervalSince(lastGlucoseDate) >= session.complicationUserInfoTransferInterval(bedtime: bedtime)
            let enoughTrendDrift = abs(newGlucose.doubleValue(for: minTrendUnit) - lastGlucose.doubleValue(for: minTrendUnit)) >= minTrendDrift

            complicationShouldUpdate = enoughTimePassed || enoughTrendDrift
        } else {
            complicationShouldUpdate = true
        }

        // Until the loop has run on this reading, the context carries the previous loop's time; the complication waits for the one sent after the cycle.
        let awaitingCycle = context.isClosedLoop == true && (context.glucoseDate ?? .distantPast) > (lastCycleGlucoseDate ?? .distantPast)

        let method: String
        if session.isComplicationEnabled && complicationShouldUpdate && !awaitingCycle {
            log.default("transferCurrentComplicationUserInfo")
            session.transferCurrentComplicationUserInfo(context.rawValue)
            lastComplicationContext = context
            method = "complication"
        } else {
            do {
                log.default("updateApplicationContext")
                try session.updateApplicationContext(context.rawValue)
                method = "applicationContext"
            } catch let error {
                log.error("%{public}@", String(describing: error))
                method = "failed: \(error)"
            }
        }
        recordSend(method, context, session: session)
    }

    private struct ContextSend {
        let date: Date
        let method: String
        let complicationEnabled: Bool
        let remainingComplicationTransfers: Int
        let glucoseDate: Date?
        let loopLastRunDate: Date?
    }

    /// The last day of context sends, for the issue report.
    private var recentContextSends: [ContextSend] = []

    private func recordSend(_ method: String, _ context: WatchContext, session: WCSession) {
        let now = Date()
        recentContextSends.removeAll { $0.date < now.addingTimeInterval(.hours(-24)) }
        recentContextSends.append(ContextSend(
            date: now,
            method: method,
            complicationEnabled: session.isComplicationEnabled,
            remainingComplicationTransfers: session.remainingComplicationUserInfoTransfers,
            glucoseDate: context.glucoseDate,
            loopLastRunDate: context.loopLastRunDate
        ))
    }

    @MainActor
    private func createWatchContext(recommendingBolusFor potentialCarbEntry: NewCarbEntry? = nil, reason: String = "update") async -> WatchContext {
        let glucose = loopDataManager.latestGlucose
        let pumpStatus = deviceManager.pumpManager?.status
        let basalDeliveryState = pumpStatus?.basalDeliveryState

        let displayState = loopDataManager.displayState
        let (_, algoOutput) = displayState.asTuple

        let carbsOnBoard = loopDataManager.activeCarbs

        let context = WatchContext(glucose: glucose, glucoseUnit: self.deviceManager.displayGlucosePreference.unit)
        context.reservoirLevel = pumpStatus?.reservoirLevel
        context.loopLastRunDate = loopDataManager.lastLoopCompleted
        context.cob = carbsOnBoard?.quantity.doubleValue(for: .gram)

        if let glucoseDisplay = self.deviceManager.glucoseDisplay(for: glucose) {
            context.glucoseTrend = glucoseDisplay.trendType
            context.glucoseTrendRate = glucoseDisplay.trendRate
        }

        context.cgmManagerState = self.deviceManager.cgmManager?.rawValue
        if let sharing = self.deviceManager.cgmManager as? PluginConfigurationSharing, sharing.isConfigurationSharingEnabled {
            context.cgmConfiguration = sharing.exportConfiguration().rawValue
        }

        let settings = self.settingsManager.loopSettings

        context.isClosedLoop = deviceManager.isAutomaticDosingActive
        context.isOnboardingCompleted = deviceManager.cgmManager?.isOnboarded == true && deviceManager.pumpManager?.isOnboarded == true
        context.deviceIssue = deviceManager.cgmManager == nil || deviceManager.cgmManager?.isInoperable == true || deviceManager.cgmManager?.inSignalLoss == true || deviceManager.pumpManager == nil || deviceManager.pumpManager?.isInoperable == true || deviceManager.pumpManager?.inSignalLoss == true || deviceManager.hasBluetoothIssue

        context.potentialCarbEntry = potentialCarbEntry

        let recommendedBolus = try? await loopDataManager.recommendManualBolus(
            manualGlucoseSample: nil,
            carbEntryChange: potentialCarbEntry.map { .add($0) }
        )
        if let recommendedBolus {
            context.recommendedBolusDose = recommendedBolus.amount
            log.debug("watch bolus recommended: %{public}@ (with carb entry: %{public}@", String(describing: recommendedBolus.amount), String(describing: potentialCarbEntry))

            // TEMP DIAGNOSTIC (watch bolus doubling investigation) — remove before merge.
            let carbG = potentialCarbEntry.map { String(format: "%.0f", $0.quantity.doubleValue(for: .gram)) } ?? "nil"
            let glucoseStr = glucose.map { "\(Int($0.quantity.doubleValue(for: .milligramsPerDeciliter)))@\($0.startDate)" } ?? "nil"
            let iobStr = loopDataManager.activeInsulin?.value.description ?? "nil"
            let cobStr = carbsOnBoard?.quantity.doubleValue(for: .gram).description ?? "nil"
            let noticeStr = recommendedBolus.notice.map { String(describing: $0) } ?? "none"
            let diag = "WATCH-BOLUS-DIAG reason=\(reason) now=\(Date()) lastLoop=\(String(describing: loopDataManager.lastLoopCompleted)) carbG=\(carbG) glucose=\(glucoseStr) iob=\(iobStr) cob=\(cobStr) rec=\(recommendedBolus.amount) notice=\(noticeStr)"
            log.default("%{public}@", diag)
            deviceManager.deviceLog.log(managerIdentifier: "WatchBolusDiag", deviceIdentifier: nil, type: .connection, message: diag, completion: nil)
        }

        if let glucose = glucose {
            var sample: StoredGlucoseSample?

            let historicalGlucoseStartDate = Date(timeIntervalSinceNow: -LoopCoreConstants.dosingDecisionHistoricalGlucoseInterval)
            if let input = loopDataManager.displayState.input {
                let start = min(historicalGlucoseStartDate, glucose.startDate)
                sample = input.glucoseHistory.filterDateRange(start, nil).last
            }
            context.glucose = sample?.quantity
            context.glucoseDate = sample?.startDate
            context.glucoseIsDisplayOnly = sample?.isDisplayOnly
            context.glucoseWasUserEntered = sample?.wasUserEntered
            context.glucoseSyncIdentifier = sample?.syncIdentifier
        }

        context.iob = loopDataManager.activeInsulin?.value

        if deviceManager.isPumpInoperable {
            context.insulinDeliveryState = .noDelivery
        } else if deviceManager.isSuspended {
            context.insulinDeliveryState = .suspended
        } else if let automatedTreatmentState = loopDataManager.automatedTreatmentState {
            switch automatedTreatmentState {
            case .neutralNoOverride:
                context.insulinDeliveryState = .neutralNoOverride
            case .neutralOverride:
                context.insulinDeliveryState = .neutralOverride
            case .increasedInsulin:
                context.insulinDeliveryState = .increasedInsulin
            case .decreasedInsulin:
                context.insulinDeliveryState = .decreasedInsulin
            case .minimumDelivery:
                context.insulinDeliveryState = .minimumDelivery
            }
        }

        context.lastManualBolus = loopDataManager.lastManualBolus

        if let basalDeliveryState = basalDeliveryState,
           let basalSchedule = self.temporaryPresetsManager.basalRateScheduleApplyingOverrideHistory,
           let netBasal = basalDeliveryState.getNetBasal(basalSchedule: basalSchedule, maximumBasalRatePerHour: self.settingsManager.settings.maximumBasalRatePerHour)
        {
            context.lastNetTempBasalDose = netBasal.rate
        }

        if let predictedGlucose = algoOutput?.predictedGlucose {
            // Drop the first element in predictedGlucose because it is the current glucose
            let filteredPredictedGlucose = predictedGlucose.dropFirst()
            if filteredPredictedGlucose.count > 0 {
                context.predictedGlucose = WatchPredictedGlucose(values: filteredPredictedGlucose.map(\.loopKit))
            }
        }

        var preMealOverride = self.temporaryPresetsManager.preMealOverride
        if preMealOverride?.hasFinished() == true {
            preMealOverride = nil
        }

        var scheduleOverride = self.temporaryPresetsManager.scheduleOverride
        if scheduleOverride?.hasFinished() == true {
            scheduleOverride = nil
        }

        let glucoseTargetRangeSchedule = scheduleOverride != nil || preMealOverride != nil
            ? self.temporaryPresetsManager.effectiveCorrectionRangeSchedule(presumingMealEntry: potentialCarbEntry != nil)
            : settings.glucoseTargetRangeSchedule
        let dosingDecision = BolusDosingDecision.watchBolus(displayState: displayState, recommendation: recommendedBolus,
                                                            scheduleOverride: scheduleOverride,
                                                            glucoseTargetRangeSchedule: glucoseTargetRangeSchedule)

        // Remove any expired context dosing decisions and add new
        self.contextDosingDecisions = self.contextDosingDecisions.filter { (date, _) in date.timeIntervalSinceNow > self.contextDosingDecisionExpirationDuration }
        self.contextDosingDecisions[context.creationDate] = dosingDecision

        return context
    }

    private func addCarbEntryAndBolus(_ bolus: SetBolusUserInfo) async throws {
        var dosingDecision: BolusDosingDecision
        if let contextDate = bolus.contextDate, let contextDosingDecision = contextDosingDecisions[contextDate] {
            dosingDecision = contextDosingDecision
        } else {
            dosingDecision = BolusDosingDecision(for: .watchBolus)  // The user saved without waiting for recommendation (no bolus)
        }

        // Deliver before saving the carbs. The watch has no way to show what became of
        // an entry after the sheet closes, so a pump that refuses the bolus must leave
        // nothing written for the user to wonder about or enter twice.
        if bolus.value > 0 {
            do {
                try await deviceManager.enactBolus(units: bolus.value, metadata: DoseMetadata(origin: .user, device: .watch, decisionId: dosingDecision.id), activationType: bolus.activationType)
            } catch PumpManagerError.uncertainDelivery {
                // The pump may still deliver, and Loop reconciles the dose higher up.
                // Treating it as delivered is the assumption with the least risk.
                log.error("Watch bolus delivery uncertain; saving the entry as delivered")
            } catch {
                log.error("Unable to enact watch bolus: %{public}@", String(describing: error))
                dosingDecision.carbEntry = nil
                dosingDecision.manualBolusRequested = bolus.value
                await loopDataManager.storeManualBolusDosingDecision(dosingDecision, withDate: bolus.startDate)
                throw WatchBolusNotDeliveredError(error, hadCarbEntry: bolus.carbEntry != nil)
            }
            self.analyticsServicesManager?.didBolus(source: "Watch")
        }

        if let carbEntry = bolus.carbEntry {
            let storedCarbEntry: StoredCarbEntry
            do {
                storedCarbEntry = try await loopDataManager.addCarbEntry(carbEntry)
            } catch where bolus.value > 0 {
                log.error("Watch bolus sent but carb entry not saved: %{public}@", String(describing: error))
                dosingDecision.carbEntry = nil
                dosingDecision.manualBolusRequested = bolus.value
                await loopDataManager.storeManualBolusDosingDecision(dosingDecision, withDate: bolus.startDate)
                throw WatchCarbsNotSavedAfterBolusError()
            }
            dosingDecision.carbEntry = storedCarbEntry
            self.analyticsServicesManager?.didAddCarbs(source: "Watch")
        } else {
            dosingDecision.carbEntry = nil
        }

        dosingDecision.manualBolusRequested = bolus.value
        await loopDataManager.storeManualBolusDosingDecision(dosingDecision, withDate: bolus.startDate)
    }

    func handleWatchMessage(_ message: [String: Any]) async throws -> [String: Any] {
        switch message["name"] as? String {
        case SettingsRequestUserInfo.name?:
            let userInfo = LoopSettingsUserInfo(
                loopSettings: settingsManager.loopSettings,
                scheduleOverride: temporaryPresetsManager.scheduleOverride,
                showsActivityPresets: temporaryPresetsManager.showsActivityPresets)
            return userInfo.rawValue
        case GetBolusRecommendationUserInfo.name?, SetBolusUserInfo.name?:
            let handler = WatchCarbEntryRequestHandler(
                recommend: { entry in
                    await self.createWatchContext(recommendingBolusFor: entry, reason: "fetchBolusRec").rawValue
                },
                saveAndBolus: { bolus in
                    try await self.addCarbEntryAndBolus(bolus)
                    let updatedContext = await self.createWatchContext(reason: "postBolus")
                    self.lastComplicationContext = updatedContext
                    return updatedContext.rawValue
                }
            )
            return try await handler.handle(message)

        case SetPresetUserInfo.name?:
            log.default("Set Preset from watch: %{public}@", String(describing: message))
            if let userInfo = SetPresetUserInfo(rawValue: message) {
                if let presetIdentifier = userInfo.presetIdentifier {
                    temporaryPresetsManager.startPreset(withIdentifier: presetIdentifier)
                    analyticsServicesManager?.didStartPresetOnWatch()
                } else {
                    temporaryPresetsManager.clearOverride()
                }

                // Prevent re-sending these updated settings back to the watch
                lastSentUserInfo?.scheduleOverride = temporaryPresetsManager.scheduleOverride

                if let alertIdentifier = userInfo.alertIdentifier {
                    let id = Alert.Identifier(managerIdentifier: temporaryPresetsManager.managerIdentifier, alertIdentifier: alertIdentifier)
                    try? await alertManager.acknowledgeAlert(identifier: id)
                }
                return [:]
            }

            let context = await createWatchContext(reason: "postSetPreset")
            return context.rawValue
        case AcknowledgeAlertUserInfo.name?:
            log.default("Acknowledge alert from watch: %{public}@", String(describing: message))
            if let userInfo = AcknowledgeAlertUserInfo(rawValue: message) {
                let id = Alert.Identifier(managerIdentifier: userInfo.managerIdentifier, alertIdentifier: userInfo.alertIdentifier)
                analyticsServicesManager?.didAcknowledgeAlertOnWatch()
                try? await alertManager.acknowledgeAlert(identifier: id)
            }
            return [:]
        case CarbBackfillRequestUserInfo.name?:
            if let userInfo = CarbBackfillRequestUserInfo(rawValue: message) {
                do {
                    let objects = try await carbStore.getSyncCarbObjects(start: userInfo.startDate)
                    return WatchHistoricalCarbs(objects: objects).rawValue
                } catch {
                    self.log.error("%{public}@", String(describing: error))
                    return [:]
                }
            } else {
                return [:]
            }
        case GlucoseBackfillRequestUserInfo.name?:
            if let userInfo = GlucoseBackfillRequestUserInfo(rawValue: message) {
                do {
                    let samples = try await glucoseStore.getSyncGlucoseSamples(start: userInfo.startDate.addingTimeInterval(1))
                    return WatchHistoricalGlucose(samples: samples).rawValue
                } catch {
                    self.log.error("Failure getting sync glucose objects: %{public}@", String(describing: error))
                    return [:]
                }
            } else {
                return [:]
            }
        case WatchContextRequestUserInfo.name?:
            analyticsServicesManager?.didRequestWatchContext()
            return await createWatchContext(reason: "contextRequest").rawValue
        case NotificationActionSelection.name?:
            if let selection = NotificationActionSelection(rawValue: message) {
                let identifier = Alert.Identifier(
                    managerIdentifier: selection.managerIdentifier,
                    alertIdentifier: selection.alertIdentifier
                )
                try? await alertManager.userDidSelectAction(alertIdentifier: identifier, actionIdentifier: selection.actionIdentifier)
            }
        default:
            return [:]
        }

        return [:]
    }
}


extension WatchDataManager: PumpManagerStatusObserver {
    nonisolated func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        guard status.reservoirLevel != oldStatus.reservoirLevel else { return }
        Task { @MainActor [weak self] in
            guard let self, self.deviceManager.pumpManager === pumpManager else { return }
            self.sendWatchContextIfNeeded()
        }
    }
}

extension WatchDataManager: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            self.log.default("Received message: %{public}@", message)
            do {
                replyHandler(try await handleWatchMessage(message))
            } catch is CarbEntryTimeError {
                replyHandler(["error": "Carb entry exceeds the future-time limit", "carbEntryTimeError": true])
            } catch let error as WatchBolusNotDeliveredError {
                replyHandler(["error": error.watchMessage, "bolusNotDelivered": true])
            } catch is WatchCarbsNotSavedAfterBolusError {
                replyHandler(["error": "Carb entry not saved after bolus", "carbsNotSavedAfterBolus": true])
            } catch {
                replyHandler(["error":String(describing: error)])
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let summary = WatchUsageSummaryUserInfo(rawValue: userInfo)?.summary else {
            let name = String(describing: userInfo["name"])
            Task { @MainActor in
                self.log.error("Unexpected userInfo from watch: %{public}@", name)
            }
            return
        }
        Task { @MainActor in
            self.analyticsServicesManager?.didReceiveWatchUsage(summary)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            switch activationState {
            case .activated:
                if let error = error {
                    log.error("%{public}@", String(describing: error))
                } else {
                    sendSettingsIfNeeded()
                    sendWatchContextIfNeeded()
                    sendSupportedBolusVolumesIfNeeded()
                }
            case .inactive, .notActivated:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        Task { @MainActor in
            if let error = error {
                log.error("%{public}@", String(describing: error))

                // This might be useless, as userInfoTransfer.userInfo seems to be nil when error is non-nil.
                switch userInfoTransfer.userInfo["name"] as? String {
                case nil:
                    lastSentUserInfo = nil
                    sendSettingsIfNeeded()
                    lastSentBolusVolumes = nil
                    sendSupportedBolusVolumesIfNeeded()
                case LoopSettingsUserInfo.name:
                    lastSentUserInfo = nil
                    sendSettingsIfNeeded()
                case SupportedBolusVolumesUserInfo.name:
                    lastSentBolusVolumes = nil
                    sendSupportedBolusVolumesIfNeeded()
                default:
                    break
                }
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        // Nothing to do here
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in
            lastSentUserInfo = nil
            watchSession = WCSession.default
            watchSession?.delegate = self
            watchSession?.activate()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            sendSettingsIfNeeded()
            sendSupportedBolusVolumesIfNeeded()
        }
    }
}


extension WatchDataManager {
    override var debugDescription: String {
        var items = [
            "## WatchDataManager",
            "lastSentUserInfo: \(String(describing: lastSentUserInfo))",
            "lastComplicationContext: \(String(describing: lastComplicationContext))",
            "lastBedtimeQuery: \(String(describing: lastBedtimeQuery))",
            "bedtime: \(String(describing: bedtime))",
            "complicationUserInfoTransferInterval: \(round(watchSession?.complicationUserInfoTransferInterval(bedtime: bedtime).minutes ?? 0)) min"
        ]

        if let session = watchSession {
            items.append(String(reflecting: session))
        } else {
            items.append(contentsOf: [
                "watchSession: nil"
            ])
        }

        items.append("recentContextSends (sent, method, complicationEnabled, remainingComplicationTransfers, glucoseDate, loopLastRunDate):")
        items.append(contentsOf: recentContextSends.reversed().map {
            "* \($0.date), \($0.method), \($0.complicationEnabled), \($0.remainingComplicationTransfers), \(String(describing: $0.glucoseDate)), \(String(describing: $0.loopLastRunDate))"
        })

        return items.joined(separator: "\n")
    }

}

extension WCSession {
    open override var debugDescription: String {
        return [
            "\(self)",
            "* hasContentPending: \(hasContentPending)",
            "* isComplicationEnabled: \(isComplicationEnabled)",
            "* isPaired: \(isPaired)",
            "* isReachable: \(isReachable)",
            "* isWatchAppInstalled: \(isWatchAppInstalled)",
            "* outstandingFileTransfers: \(outstandingFileTransfers)",
            "* outstandingUserInfoTransfers: \(outstandingUserInfoTransfers)",
            "* receivedApplicationContext: \(receivedApplicationContext)",
            "* remainingComplicationUserInfoTransfers: \(remainingComplicationUserInfoTransfers)",
            "* watchDirectoryURL: \(watchDirectoryURL?.absoluteString ?? "nil")",
        ].joined(separator: "\n")
    }
    
    fileprivate func complicationUserInfoTransferInterval(bedtime: Date?) -> TimeInterval {
        let now = Date()
        let timeUntilRefresh: TimeInterval

        if let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0), matchingPolicy: .nextTime) {
            // we can have a more frequent refresh rate if we only refresh when it's likely the user is awake (based on HealthKit sleep data)
            if let nextBedtime = bedtime {
                let timeUntilBedtime = nextBedtime.timeIntervalSince(now)
                // if bedtime is before the current time or more than 24 hours away, use midnight instead
                timeUntilRefresh = (0..<TimeInterval(hours: 24)).contains(timeUntilBedtime) ? timeUntilBedtime : midnight.timeIntervalSince(now)
            }
            // otherwise, since (in most cases) the complications allowance refreshes at midnight, base it on the time remaining until midnight
            else {
                timeUntilRefresh = midnight.timeIntervalSince(now)
            }
        } else {
            timeUntilRefresh = .hours(24)
        }
        
        return timeUntilRefresh / Double(remainingComplicationUserInfoTransfers + 1)
    }
}
