//
//  WatchLoopManager+Cycle.swift
//  WatchApp Extension
//
//  The shared loop cycle (`LoopCycle`, as the phone runs it) on the wrist, one operation at a time
//  on the manager's lane, and the watch's part as its host and pump. One verdict line per cycle.
//

import Foundation
import HealthKit
import LoopKit
import LoopAlgorithm
import LoopCore
import WatchConnectivity
import WatchKit
import os.log

extension WatchLoopManager {

    /// Stock `DeviceDataManager.checkPumpDataAndLoop`, but returns with no pump (between loans, or
    /// before a takeover or resume finishes, there is nothing to decide).
    func checkPumpDataAndLoop() {
        guard let pumpManager = pumpManager else {
            onReadingWithoutPod?()
            if !loggedIdleNoPump {
                loggedIdleNoPump = true
                SportLog.event("loop", "no pod on the watch; cycles paused until the next grant")
            }
            return
        }
        loggedIdleNoPump = false
        onReadingWithPod?()

        // The only entry point that refreshes the pod before computing; its answer can come on the
        // driver's own queue.
        pumpManager.ensureCurrentPumpData { _ in
            DispatchQueue.main.async { self.loop() }
        }
    }

    /// The cycle both apps run (`LoopCycle`), on the lane, then the watch's own steps: the verdict line, the dead-man watchdog (refreshed on
    /// any error-free cycle with a pod held, open or closed), the phone's hold renewal and the display
    /// run. The cycle doses only with the watch's loop closed, and its decision is kept only while the
    /// pod is held.
    func loop() {
        cyclesWaiting += 1
        onLane {
            self.cyclesWaiting -= 1
            self.log.default("Loop running")
            self.lastLoopError = nil
            self.lastRecommendation = nil
            let loopBaseTime = self.now()

            let outcome = await self.cycle.run(at: loopBaseTime)

            if let input = outcome.input, let output = outcome.output {
                self.loopRunState = AlgorithmDisplayState(input: input, output: output)
            }
            // The recommendation as it was to be enacted, and what it sends (nil: nothing of that kind).
            let decided = outcome.recommendation
            let basalAdjustment = outcome.basalAdjustment
            self.lastRecommendation = decided
            // A cycle that decided a dose failed, if at all, at the checks before sending or the send.
            let computeError = decided == nil ? outcome.error : nil
            let enactError = decided == nil ? nil : outcome.error

            if let decided, let input = outcome.input, let output = outcome.output {
                let bolus = decided.bolusUnits.flatMap { $0 > 0 ? $0 : nil }
                if basalAdjustment == nil, bolus == nil {
                    SportLog.event("dosemath", String(format: "no command needed: pod already at %.2f U/hr", decided.basalAdjustment.unitsPerHour))
                } else {
                    SportLog.event("dosemath", self.algorithmSummary(input: input, output: output)
                        + (basalAdjustment.map { String(format: ": temp %.2f U/hr for %.0f min", $0.unitsPerHour, $0.duration / 60) } ?? ": temp unchanged")
                        + (bolus.map { String(format: ", automatic bolus %.2f U", $0) } ?? ""))
                }
            }

            if let computeError {
                SportLog.event("loop", "not dosing: \(computeError.localizedDescription)")
            }

            let error = computeError ?? enactError
            self.lastLoopError = error

            // Open loop first: it still computes with no error, so later arms would report an unsent command.
            let enactVerdict: String
            if !self.appliedClosedLoopEnabled { enactVerdict = "no dose: loop open" }
            else if computeError != nil { enactVerdict = "no dose: not computed" }
            else if let enactError {
                // The pod's or the loop's refusal before sending, versus a send that failed.
                switch enactError {
                case .pumpInoperable, .pumpSuspended, .manualTempBasalRunning, .configurationError, .connectionError:
                    enactVerdict = "no dose: \(enactError.issueId)"
                default:
                    enactVerdict = "dose failed: \(enactError)"
                }
            }
            else if decided == nil { enactVerdict = "no dose decided" }
            else if basalAdjustment == nil && (decided?.bolusUnits ?? 0) <= 0 { enactVerdict = "dose unchanged" }
            else { enactVerdict = "dose sent" }

            let watchdogRefreshed = (error == nil && self.pumpManager != nil)
            if watchdogRefreshed { LoopStallWatchdog.refresh(); self.onCycleLanded?() }
            let sinceCompleted = self.lastLoopCompleted.map { Int(self.now().timeIntervalSince($0)) }

            // Compute and enact judged by the stage that failed.
            let computeSucceeded = computeError == nil

            SportLog.event("loop", String(format: "cycle %@, %@, watchdog %@, last completed %@",
                                          computeSucceeded ? "computed" : "failed",
                                          enactVerdict,
                                          watchdogRefreshed ? "refreshed" : "held",
                                          sinceCompleted.map { "\($0) s ago" } ?? "never"))

            if let error {
                self.log.error("Loop ended with error: %{public}@", String(describing: error))
            } else {
                // As stock, by the cycle's own verdict: only after an enact, which needs the loop closed
                // and the pod held. An End that took the pod during the cycle's pod read leaves a cycle
                // with no error that sent nothing.
                if outcome.enacted {
                    self.lastLoopCompleted = self.now()
                }
                self.log.default("Loop ended (duration %.1fs)", self.now().timeIntervalSince(loopBaseTime))
                // Success only, so the debug screen may describe an older cycle.
                self.updatePredictionBreakdown()
            }

            // The open carb screen's recommendation goes ahead of the display run: it is asked for here,
            // after the decision and its dose are booked, and the rest of the cycle takes its turn behind it.
            // Counted as a cycle waiting, so a store change's display run in between is left to it.
            if let recompute = self.recommendAfterDecision, recompute() {
                self.cyclesWaiting += 1
                self.onLane {
                    self.cyclesWaiting -= 1
                    // A loan that ended meanwhile has nothing left to display or warn about.
                    guard self.pumpManager != nil else { return }
                    await self.finishCycleOnLane()
                }
            } else {
                await self.finishCycleOnLane()
            }
        }
    }

    /// How a cycle ends, after its decision. Lane work.
    func finishCycleOnLane() async {
        // Both arms, as stock's `loop()` ends: the display run, its forced
        // "updateRemoteRecommendation" decision, then the stock pages' context.
        await updateDisplayStateOnLane(forceStoreRemoteRecommendation: true)

        // Stock's predicted-low alert reads `LoopDataManager.predictedGlucose`, the display
        // run's forecast, on both arms.
        evaluatePredictedLowAlert(displayState.output?.predictedGlucose.map(\.loopKit))
    }

    /// The cycle's fetch, as stock's `LoopDataManager.fetchData`, with the watch's sources (`LoopCycleHost`).
    func fetchData(
        for baseTime: Date? = nil,
        presumePresetEndingNow: Bool = false,
        ensureDosingCoverageStart: Date? = nil,
        ensureCarbCoverageStart: Date? = nil,
        projectOngoingDoses: Bool = false
    ) async throws -> StoredDataAlgorithmInput {
        try await cycle.fetchData(for: baseTime, presumePresetEndingNow: presumePresetEndingNow,
                                  ensureDosingCoverageStart: ensureDosingCoverageStart, ensureCarbCoverageStart: ensureCarbCoverageStart,
                                  projectOngoingDoses: projectOngoingDoses)
    }

    /// As stock's `LoopDataManager`: automatic bolus, unless strategy selection is enabled.
    var currentDosingStrategy: AutomaticDosingStrategy {
        FeatureFlags.dosingStrategySelectionEnabled ? settingsProvider.settings.automaticDosingStrategy : .automaticBolus
    }

    /// Stock `LoopDataManager.algorithmExperiments(for:output:)`, from the grant's experiments.
    func algorithmExperiments(for dosingStrategy: AutomaticDosingStrategy, output: AlgorithmOutput<StoredCarbEntry>? = nil) -> [AlgorithmExperiment] {
        AlgorithmExperiment.records(enabled: enabledAlgorithmExperiments, dosingStrategy: dosingStrategy,
                                    volatilityBaseline: guardAndRunwayEnabled ? volatilityBaseline : nil, output: output)
    }

    /// The grant's experiment flags as LoopAlgorithm's experiments, with the phone's volatility baseline.
    var enabledAlgorithmExperiments: Set<ExperimentOption> {
        var experiments: Set<ExperimentOption> = []
        if integralRetrospectiveCorrectionEnabled {
            experiments.insert(.integralRetrospectiveCorrection)
        }
        if glucoseBasedApplicationFactorEnabled {
            experiments.insert(.glucoseBasedApplicationFactor)
        }
        if guardAndRunwayEnabled {
            experiments.insert(.guardAndRunway)
        }
        if slowRetrospectiveCorrectionEnabled {
            experiments.insert(.slowRetrospectiveCorrection)
        }
        return experiments
    }

    /// Stock `LoopDataManager.updateDisplayState`: the display run, fed with doses back a day,
    /// ongoing doses projected (no trim) and `.manualBolus`, stored as `displayState`. Then the
    /// stock pages' context and the glance are republished from it. As in stock, no recency
    /// check gates this run.
    func updateDisplayState(_ completion: ((AlgorithmDisplayState) -> Void)? = nil) {
        onLane {
            await self.updateDisplayStateOnLane()
            completion?(self.displayState)
        }
    }

    /// Stock's other triggers for the display run: a change in the carb or dose store, an override
    /// set or cleared, the loop mode, and a new reading that runs no cycle. Unlike stock, at most one
    /// waits: a display run on the watch takes seconds, and each one waiting delays the cycle behind
    /// it. A request made while one waits is covered by it, and one whose turn comes with a cycle
    /// waiting is left to that cycle, which ends with the display run. Only while a pod is held:
    /// between loans the display run is not refreshed, as before. The run writes to none of the
    /// stores observed (only to the dosing decision store), so it cannot retrigger itself.
    func updateDisplayStateForChange() {
        if displayRunWanted { return }
        displayRunWanted = true
        onLane {
            // Still wanted: any display run since, a cycle's included, has covered it.
            guard self.displayRunWanted else { return }
            guard self.pumpManager != nil, self.cyclesWaiting == 0 else {
                self.displayRunWanted = false
                return
            }
            await self.updateDisplayStateOnLane()
        }
    }

    /// Lane work.
    func updateDisplayStateOnLane(forceStoreRemoteRecommendation: Bool = false) async {
        // Cleared before the run reads the stores, so a change during it asks for another.
        displayRunWanted = false
        noteDisplayRunStarted()
        displayState = await cycle.displayState()

        publishHUDContext()
        refreshGlanceData()

        await updateRemoteRecommendation(force: forceStoreRemoteRecommendation)
    }
}

/// The watch hosts the loop cycle while it holds the pod: the grant's settings, overrides and
/// experiments, and the watch's own loop mode.
extension WatchLoopManager: LoopCycleHost {
    var deliveryDelegate: DeliveryDelegate? { self }

    var activeOverride: TemporaryScheduleOverride? {
        scheduleOverride.flatMap { $0.isActive(at: now()) ? $0 : nil }
    }

    /// The phone's baseline, from the grant.
    func currentVolatilityBaseline(at date: Date) async -> Double? {
        guardAndRunwayEnabled ? volatilityBaseline : nil
    }

    var carbAbsorptionModel: CarbAbsorptionModel { .piecewiseLinear }

    /// Between loans the phone is the controller and stores its own decisions.
    var holdsPump: Bool {
        pumpManager != nil
    }

    /// The watch's own loop mode, not the phone's `dosingEnabled`.
    var isClosedLoop: Bool {
        appliedClosedLoopEnabled
    }

    var controllerStatus: StoredDosingDecision.ControllerStatus {
        WKInterfaceDevice.current().controllerStatus
    }
}
