//
//  SmartwatchManagerHost+RemoteActions.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopAlgorithm
import LoopCore
import LoopKit

/// Requests from the watch plugin: presets, boluses, alert mute and carbs. Each
/// gets the checks Loop applies to any request of that kind, such as its maximum
/// bolus, and only the current watch manager's requests are acted on. Whether the
/// watch may ask at all, and how fresh or frequent its requests must be, is the
/// plugin's own setting and policy. Every request and its outcome goes to the
/// device log.
extension SmartwatchManagerHost {
    /// Starts or ends a preset for a request from the watch, through the same path
    /// as remote overrides.
    func smartwatchManager(_ manager: SmartwatchManager, enactOverride presetID: String?) async throws {
        let preset = presetID.flatMap { id in settingsManager.settings.overridePresets.first { $0.id == id } }
        if let presetID {
            logWatchRequest(manager, type: .receive, "Preset request: start \(preset.map { "\"\($0.name)\"" } ?? presetID)")
        } else {
            logWatchRequest(manager, type: .receive, "Preset request: end the running preset")
        }
        guard isCurrentWatch(manager) else {
            logWatchRequest(manager, type: .error, "Preset request rejected: notAllowed (the request isn't from the current watch)")
            throw SmartwatchActionError.notAllowed
        }
        do {
            if presetID != nil {
                guard let preset else {
                    logWatchRequest(manager, type: .error, "Preset request rejected: unknownPreset")
                    throw SmartwatchActionError.unknownPreset
                }
                // Loop starts a preset by name; with another one of the same name it
                // could start that one instead of the one the watch chose.
                guard settingsManager.settings.overridePresets.filter({ $0.name == preset.name }).count == 1 else {
                    logWatchRequest(manager, type: .error, "Preset request rejected: another preset is also named \"\(preset.name)\"")
                    throw SmartwatchActionError.failed("another preset has the same name")
                }
                try await startOverride(preset.name)
                logWatchRequest(manager, type: .delegateResponse, "Preset \"\(preset.name)\" started from the watch")
            } else {
                try await cancelOverride()
                logWatchRequest(manager, type: .delegateResponse, "Preset ended from the watch")
            }
        } catch let error as SmartwatchActionError {
            throw error
        } catch {
            logWatchRequest(manager, type: .error, "Preset request from the watch failed: \(error)")
            throw SmartwatchActionError.failed(String(describing: error))
        }
        signal(.presets)
    }

    // MARK: - Watch bolus

    /// Delivers a bolus the plugin passed on, recorded as the user's bolus from a
    /// watch, as for the Apple Watch. Only for the current watch manager, at most
    /// Loop's maximum bolus, rounded to a volume the pump supports, and one at a
    /// time. Returns once the pump accepted the bolus (it may still be cancelled
    /// while it runs): a pump error, uncertain delivery included, is thrown as
    /// `.deliveryFailed`. The watch request is kept in the dose's metadata.
    func smartwatchManager(_ manager: SmartwatchManager, deliverBolus units: Double, request: DoseMetadata.RemoteRequest?) async throws -> Double {
        let request = Self.watchRequest(request, from: manager.pluginIdentifier)
        logWatchRequest(manager, type: .receive, String(format: "Bolus request: %.3f U", units) + Self.describe(request))
        let maximumBolus = settingsManager.loopSettings.maximumBolus
        let maximumText = maximumBolus.map { String(format: "maximum bolus %.2f U", $0) } ?? "no maximum bolus"
        guard isCurrentWatch(manager) else {
            logWatchRequest(manager, type: .error, "Bolus request rejected: notAllowed (the request isn't from the current watch)")
            throw SmartwatchActionError.notAllowed
        }
        // Checked and set with no suspension in between, so two requests can't
        // both pass.
        guard !isDeliveringWatchBolus else {
            logWatchRequest(manager, type: .error, "Bolus request answered with inProgress: a watch bolus is still being delivered")
            throw SmartwatchActionError.inProgress
        }
        guard units.isFinite, units > 0 else {
            logWatchRequest(manager, type: .error, "Bolus request rejected: invalidAmount")
            throw SmartwatchActionError.invalidAmount
        }
        guard let maximumBolus else {
            logWatchRequest(manager, type: .error, "Bolus request rejected: no maximum bolus is set")
            throw SmartwatchActionError.refusedByHost("no maximum bolus is set")
        }
        guard let pumpManager = deviceManager.pumpManager else {
            logWatchRequest(manager, type: .error, "Bolus request rejected: no pump")
            throw SmartwatchActionError.refusedByHost("no pump")
        }
        let rounded = pumpManager.roundToSupportedBolusVolume(units: units)
        // Both the amount asked for and the one delivered, whichever way the pump rounds.
        guard units <= maximumBolus, rounded <= maximumBolus else {
            logWatchRequest(manager, type: .error, String(format: "Bolus request rejected: exceedsMaximum (%.3f U, rounded %.3f U; %@)", units, rounded, maximumText))
            throw SmartwatchActionError.exceedsMaximum
        }
        guard rounded > 0 else {
            logWatchRequest(manager, type: .error, String(format: "Bolus request rejected: invalidAmount (%.3f U rounds to 0 U)", units))
            throw SmartwatchActionError.invalidAmount
        }

        isDeliveringWatchBolus = true
        defer { isDeliveringWatchBolus = false }
        logWatchRequest(manager, type: .delegate, String(format: "Delivering watch bolus of %.3f U (%@)", rounded, maximumText))
        do {
            try await deliverBolus(rounded, request)
        } catch {
            logWatchRequest(manager, type: .error, "Watch bolus delivery failed: \(error)")
            signal(.loop)
            throw SmartwatchActionError.deliveryFailed(String(describing: error))
        }
        logWatchRequest(manager, type: .delegateResponse, String(format: "Watch bolus of %.3f U delivered", rounded))
        signal(.loop)
        return rounded
    }

    /// What Loop would recommend with the carbs the user is about to add on the
    /// watch, without adding them: like the Apple Watch's recommendation for a
    /// potential carb entry, with the entry the watch's carbs become (dated now).
    /// The bolus itself is checked again when it's requested.
    func smartwatchManager(_ manager: SmartwatchManager, recommendBolusForCarbs grams: Double, absorptionTime: TimeInterval?) async throws -> Double {
        let absorptionTime = absorptionTime ?? LoopCoreConstants.defaultCarbAbsorptionTimes.medium
        logWatchRequest(manager, type: .receive, String(format: "Bolus recommendation request with %.0f g of carbs, %.0f min absorption", grams, absorptionTime / 60))
        guard isCurrentWatch(manager) else {
            logWatchRequest(manager, type: .error, "Bolus recommendation refused: the request isn't from the current watch")
            throw SmartwatchActionError.notAllowed
        }
        let maximumGrams = LoopConstants.maxCarbEntryQuantity.doubleValue(for: .gram)
        guard grams.isFinite, grams >= 0, grams <= maximumGrams,
              absorptionTime >= LoopConstants.minCarbAbsorptionTime, absorptionTime <= LoopConstants.maxCarbAbsorptionTime
        else {
            logWatchRequest(manager, type: .error, String(format: "Bolus recommendation refused: %.0f g over %.0f min isn't a valid carb entry (maximum %.0f g)", grams, absorptionTime / 60, maximumGrams))
            throw SmartwatchActionError.invalidAmount
        }
        let potentialCarbEntry = grams > 0 ? NewCarbEntry(
            syncIdentifier: UUID().uuidString,
            quantity: LoopQuantity(unit: .gram, doubleValue: grams),
            startDate: Date(),
            foodType: nil,
            absorptionTime: absorptionTime
        ) : nil
        let recommendation: ManualBolusRecommendation?
        do {
            recommendation = try await loopDataManager.recommendManualBolus(carbEntryChange: potentialCarbEntry.map { .add($0) })
        } catch {
            logWatchRequest(manager, type: .error, "Bolus recommendation failed: \(error)")
            throw SmartwatchActionError.refusedByHost(String(describing: error))
        }
        let recommended = max(0, recommendation?.amount ?? 0)
        let units = deviceManager.pumpManager?.roundToSupportedBolusVolume(units: recommended) ?? recommended
        let maximumBolus = settingsManager.loopSettings.maximumBolus
        logWatchRequest(manager, type: .delegateResponse, String(format: "Bolus recommendation with %.0f g of carbs: %.2f U%@", grams, units, maximumBolus.map { String(format: " (maximum bolus %.2f U)", $0) } ?? ""))
        return units
    }

    /// Mutes Loop's alerts for a request from the watch, like Mute All Alerts in
    /// Settings: the duration is one Loop offers (the shortest that covers the
    /// request), and the mute shows on the phone with its Unmute button.
    /// Like Mute All Alerts, it silences every alert on the phone, urgent low
    /// included.
    func smartwatchManager(_ manager: SmartwatchManager, muteAlertsFor duration: TimeInterval) async throws -> Date {
        guard isCurrentWatch(manager) else {
            logWatchRequest(manager, type: .error, "Mute request from the watch refused: the request isn't from the current watch")
            throw SmartwatchActionError.notAllowed
        }
        guard duration > 0 else {
            alertMuter.unmuteAlerts()
            logWatchRequest(manager, type: .receive, "Alerts unmuted from the watch")
            return Date()
        }
        let allowed = AlertMuter.allowedDurations
        let muteDuration = allowed.first { $0 >= duration } ?? allowed[allowed.count - 1]
        alertMuter.configuration = AlertMuter.Configuration(startTime: Date(), duration: muteDuration)
        let end = alertMuter.configuration.mutingEndTime ?? Date(timeIntervalSinceNow: muteDuration)
        logWatchRequest(manager, type: .receive, String(format: "Alerts muted from the watch for %.0f min, until %@", muteDuration / 60, String(describing: end)))
        return end
    }

    /// Adds a carb entry the watch asked for, dated as given, with Loop's carb
    /// validation, as for the Apple Watch. Loop's carb entries have no place for
    /// the watch request, so it is logged here.
    func smartwatchManager(_ manager: SmartwatchManager, addCarbEntry grams: Double, absorptionTime: TimeInterval?, date: Date, request: DoseMetadata.RemoteRequest?) async throws -> Double {
        let absorptionTime = absorptionTime ?? LoopCoreConstants.defaultCarbAbsorptionTimes.medium
        let request = Self.watchRequest(request, from: manager.pluginIdentifier)
        logWatchRequest(manager, type: .receive, String(format: "Carb entry request: %.0f g, %.0f min absorption, dated %@", grams, absorptionTime / 60, String(describing: date)) + Self.describe(request))
        guard isCurrentWatch(manager) else {
            logWatchRequest(manager, type: .error, "Carb entry request rejected: notAllowed (the request isn't from the current watch)")
            throw SmartwatchActionError.notAllowed
        }
        guard grams.isFinite, grams > 0 else {
            logWatchRequest(manager, type: .error, "Carb entry request rejected: invalidAmount")
            throw SmartwatchActionError.invalidAmount
        }
        let maximumGrams = LoopConstants.maxCarbEntryQuantity.doubleValue(for: .gram)
        guard grams <= maximumGrams else {
            logWatchRequest(manager, type: .error, String(format: "Carb entry request rejected: exceedsMaximum (maximum %.0f g)", maximumGrams))
            throw SmartwatchActionError.exceedsMaximum
        }
        do {
            try await deliverCarbs(grams, date, absorptionTime)
        } catch {
            logWatchRequest(manager, type: .error, "Watch carb entry failed: \(error)")
            throw SmartwatchActionError.failed(String(describing: error))
        }
        logWatchRequest(manager, type: .delegateResponse, String(format: "Watch carb entry of %.0f g added", grams))
        signal(.loop)
        return grams
    }

    /// The plugin's request with its own identifier as the service, so a plugin
    /// can't record a request as another service's.
    static func watchRequest(_ request: DoseMetadata.RemoteRequest?, from pluginIdentifier: String) -> DoseMetadata.RemoteRequest? {
        guard var request else { return nil }
        request.serviceIdentifier = pluginIdentifier
        return request
    }

    /// The request's id and time for the device log, so a dose can be matched
    /// with the plugin's own log.
    static func describe(_ request: DoseMetadata.RemoteRequest?) -> String {
        guard let request else { return " (no watch request id)" }
        return " (watch request \(request.requestId ?? "without id")" + (request.requestedAt.map { ", confirmed \($0)" } ?? "") + ")"
    }

    private func logWatchRequest(_ manager: SmartwatchManager, type: DeviceLogEntryType, _ message: String) {
        deviceManager.deviceLog.log(managerIdentifier: manager.pluginIdentifier, deviceIdentifier: nil, type: type, message: message, completion: nil)
    }
}
