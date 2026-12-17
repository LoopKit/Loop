//
//  WatchContext.swift
//  Naterade
//
//  Created by Nathan Racklyeft on 11/25/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved.
//

import Foundation
import LoopKit

public enum InsulinDeliveryWatchState: Int, Equatable {
    case neutralNoOverride
    case neutralOverride
    case increasedInsulin
    case decreasedInsulin
    case minimumDelivery
    case suspended
    case noDelivery
}

@Observable
public final class WatchContext: RawRepresentable {
    public typealias RawValue = [String: Any]

    private let version = 5

    public var creationDate = Date()

    public var displayGlucoseUnit: LoopUnit?

    public var glucose: LoopQuantity?
    public var glucoseCondition: GlucoseCondition?
    public var glucoseTrend: GlucoseTrend?
    public var glucoseTrendRate: LoopQuantity?
    public var glucoseDate: Date?
    public var glucoseIsDisplayOnly: Bool?
    public var glucoseWasUserEntered: Bool?
    public var glucoseSyncIdentifier: String?
    /// The name of the device the reading came from, such as its sensor.
    public var glucoseDeviceName: String?

    public var predictedGlucose: WatchPredictedGlucose?
    public var eventualGlucose: LoopQuantity? {
        return predictedGlucose?.values.last?.quantity
    }

    public var loopLastRunDate: Date?
    public var lastNetTempBasalDose: Double?
    public var lastNetTempBasalDate: Date?
    public var recommendedBolusDose: Double?
    public var insulinDeliveryState: InsulinDeliveryWatchState?
    public var lastManualBolus: LastManualBolus?

    public var potentialCarbEntry: NewCarbEntry?

    public var cob: Double?
    public var iob: Double?
    public var reservoirLevel: ReservoirLevel?
    public var reservoirPercentage: Double?
    public var batteryPercentage: Double?

    public var cgmManagerState: CGMManager.RawStateValue?

    /// The CGM's `SharedPluginConfiguration`, for a watch that reads the sensor itself.
    public var cgmConfiguration: SharedPluginConfiguration.RawValue?

    /// Sport Mode: whether the phone's pump has a device to lend (false after a pod is deactivated,
    /// until a new one is paired). nil from a phone that does not say.
    public var pumpHasDevice: Bool?
    /// The pump manager's title, for the watch's words about it. Sent with `pumpHasDevice`.
    public var pumpTitle: String?

    public var isClosedLoop: Bool?
    public var deviceIssue: Bool?
    public var isOnboardingCompleted: Bool?

    /// The night the watch complication rests in, set on the phone: minutes from midnight, and the weekdays
    /// (0 = Sunday) a night starts on.
    public var complicationNightStart: Int?
    public var complicationNightStop: Int?
    public var complicationNightDays: [Int]?

    public init(
        creationDate: Date = Date(),
        glucose: LoopQuantity? = nil,
        displayGlucoseUnit: LoopUnit? = nil,
        glucoseCondition: GlucoseCondition? = nil,
        glucoseTrend: GlucoseTrend? = nil,
        glucoseTrendRate: LoopQuantity? = nil,
        glucoseDate: Date? = nil,
        glucoseIsDisplayOnly: Bool? = nil,
        glucoseWasUserEntered: Bool? = nil,
        glucoseSyncIdentifier: String? = nil,
        predictedGlucose: WatchPredictedGlucose? = nil,
        loopLastRunDate: Date? = nil,
        lastNetTempBasalDose: Double? = nil,
        lastNetTempBasalDate: Date? = nil,
        recommendedBolusDose: Double? = nil,
        potentialCarbEntry: NewCarbEntry? = nil,
        cob: Double? = nil,
        iob: Double? = nil,
        reservoirLevel: ReservoirLevel? = nil,
        reservoirPercentage: Double? = nil,
        batteryPercentage: Double? = nil,
        cgmManagerState: CGMManager.RawStateValue? = nil,
        insulinDeliveryState: InsulinDeliveryWatchState? = nil,
        lastManualBolus: LastManualBolus? = nil,
        isClosedLoop: Bool? = nil,
        deviceIssue: Bool? = nil,
        isOnboardingCompleted: Bool? = nil
    ) {
        self.creationDate = creationDate
        self.displayGlucoseUnit = displayGlucoseUnit
        self.glucose = glucose
        self.glucoseCondition = glucoseCondition
        self.glucoseTrend = glucoseTrend
        self.glucoseTrendRate = glucoseTrendRate
        self.glucoseDate = glucoseDate
        self.glucoseIsDisplayOnly = glucoseIsDisplayOnly
        self.glucoseWasUserEntered = glucoseWasUserEntered
        self.glucoseSyncIdentifier = glucoseSyncIdentifier
        self.predictedGlucose = predictedGlucose
        self.loopLastRunDate = loopLastRunDate
        self.lastNetTempBasalDose = lastNetTempBasalDose
        self.lastNetTempBasalDate = lastNetTempBasalDate
        self.recommendedBolusDose = recommendedBolusDose
        self.potentialCarbEntry = potentialCarbEntry
        self.cob = cob
        self.iob = iob
        self.reservoirLevel = reservoirLevel
        self.reservoirPercentage = reservoirPercentage
        self.batteryPercentage = batteryPercentage
        self.cgmManagerState = cgmManagerState
        self.insulinDeliveryState = insulinDeliveryState
        self.lastManualBolus = lastManualBolus
        self.isClosedLoop = isClosedLoop
        self.deviceIssue = deviceIssue
        self.isOnboardingCompleted = isOnboardingCompleted
    }

    public required init?(rawValue: RawValue) {
        guard rawValue["v"] as? Int == version, let creationDate = rawValue["cd"] as? Date else {
            return nil
        }

        self.creationDate = creationDate
        isClosedLoop = rawValue["cl"] as? Bool
        deviceIssue = rawValue["di"] as? Bool
        isOnboardingCompleted = rawValue["oc"] as? Bool
        complicationNightStart = rawValue["cns"] as? Int
        complicationNightStop = rawValue["cne"] as? Int
        complicationNightDays = rawValue["cnd"] as? [Int]

        if let unitString = rawValue["gu"] as? String {
            displayGlucoseUnit = LoopUnit(from: unitString)
        }
        let unit = displayGlucoseUnit ?? .milligramsPerDeciliter
        if let glucoseValue = rawValue["gv"] as? Double {
            glucose = LoopQuantity(unit: unit, doubleValue: glucoseValue)
        }

        if let rawGlucoseCondition = rawValue["gc"] as? GlucoseCondition.RawValue {
            glucoseCondition = GlucoseCondition(rawValue: rawGlucoseCondition)
        }
        if let rawGlucoseTrend = rawValue["gt"] as? GlucoseTrend.RawValue {
            glucoseTrend = GlucoseTrend(rawValue: rawGlucoseTrend)
        }
        if let glucoseTrendRateValue = rawValue["gtrv"] as? Double {
            glucoseTrendRate = LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: glucoseTrendRateValue)
        }
        glucoseDate = rawValue["gd"] as? Date
        glucoseIsDisplayOnly = rawValue["gdo"] as? Bool
        glucoseWasUserEntered = rawValue["gue"] as? Bool
        glucoseSyncIdentifier = rawValue["gs"] as? String
        glucoseDeviceName = rawValue["gdn"] as? String
        iob = rawValue["iob"] as? Double
        if let data = rawValue["rl"] as? Data {
            reservoirLevel = try? JSONDecoder().decode(ReservoirLevel.self, from: data)
        }
        reservoirPercentage = rawValue["rp"] as? Double
        batteryPercentage = rawValue["bp"] as? Double

        loopLastRunDate = rawValue["ld"] as? Date
        lastNetTempBasalDose = rawValue["ba"] as? Double
        lastNetTempBasalDate = rawValue["bad"] as? Date

        if let rawInsulinDeliveryState = rawValue["ids"] as? InsulinDeliveryWatchState.RawValue {
            insulinDeliveryState = InsulinDeliveryWatchState(rawValue: rawInsulinDeliveryState)
        }

        if let rawLastManualBolus = rawValue["lmb"] as? LastManualBolus.RawValue {
            lastManualBolus = LastManualBolus(rawValue: rawLastManualBolus)
        }

        recommendedBolusDose = rawValue["rbo"] as? Double
        if let rawPotentialCarbEntry = rawValue["pce"] as? NewCarbEntry.RawValue {
            potentialCarbEntry = NewCarbEntry(rawValue: rawPotentialCarbEntry)
        }
        cob = rawValue["cob"] as? Double

        cgmManagerState = rawValue["cgmManagerState"] as? CGMManager.RawStateValue
        cgmConfiguration = rawValue["cgmConfiguration"] as? SharedPluginConfiguration.RawValue
        pumpHasDevice = rawValue["phd"] as? Bool
        pumpTitle = rawValue["ptl"] as? String

        if let rawValue = rawValue["pg"] as? WatchPredictedGlucose.RawValue {
            predictedGlucose = WatchPredictedGlucose(rawValue: rawValue)
        }
    }

    public var rawValue: RawValue {
        var raw: [String: Any] = [
            "v": version,
            "cd": creationDate
        ]

        raw["ba"] = lastNetTempBasalDose
        raw["bad"] = lastNetTempBasalDate
        raw["bp"] = batteryPercentage
        raw["cl"] = isClosedLoop
        raw["di"] = deviceIssue
        raw["oc"] = isOnboardingCompleted
        raw["cns"] = complicationNightStart
        raw["cne"] = complicationNightStop
        raw["cnd"] = complicationNightDays

        raw["cgmManagerState"] = cgmManagerState
        raw["cgmConfiguration"] = cgmConfiguration
        raw["phd"] = pumpHasDevice
        raw["ptl"] = pumpTitle

        raw["cob"] = cob

        let unit = displayGlucoseUnit ?? .milligramsPerDeciliter
        raw["gu"] = displayGlucoseUnit?.unitString
        raw["gv"] = glucose?.doubleValue(for: unit)

        raw["gc"] = glucoseCondition?.rawValue
        raw["gt"] = glucoseTrend?.rawValue
        if let glucoseTrendRate = glucoseTrendRate {
            let unitPerMinute = unit.unitDivided(by: .minute)
            raw["gtru"] = unitPerMinute.unitString
            raw["gtrv"] = glucoseTrendRate.doubleValue(for: unitPerMinute)
        }
        raw["gd"] = glucoseDate
        raw["gdo"] = glucoseIsDisplayOnly
        raw["gue"] = glucoseWasUserEntered
        raw["gs"] = glucoseSyncIdentifier
        raw["gdn"] = glucoseDeviceName
        raw["iob"] = iob
        raw["ld"] = loopLastRunDate
        raw["rl"] = reservoirLevel.flatMap { try? JSONEncoder().encode($0) }

        raw["ids"] = insulinDeliveryState?.rawValue
        raw["lmb"] = lastManualBolus?.rawValue

        raw["rbo"] = recommendedBolusDose
        raw["pce"] = potentialCarbEntry?.rawValue
        raw["rp"] = reservoirPercentage

        raw["pg"] = predictedGlucose?.rawValue

        return raw
    }
}


extension WatchContext {
    public func shouldReplace(_ other: WatchContext) -> Bool {
        if let date = self.glucoseDate, let otherDate = other.glucoseDate {
            // For the same reading, a context from before the loop ran does not replace the one from after: the
            // phone sends both, and they can arrive in either order.
            if date == otherDate, let loop = loopLastRunDate, let otherLoop = other.loopLastRunDate, loop < otherLoop {
                return false
            }
            return date >= otherDate
        } else {
            return true
        }
    }
}

extension WatchContext {
    public var newGlucoseSample: NewGlucoseSample? {
        if let quantity = glucose, let date = glucoseDate, let syncIdentifier = glucoseSyncIdentifier {
            return NewGlucoseSample(date: date,
                                    quantity: quantity,
                                    condition: glucoseCondition,
                                    trend: glucoseTrend,
                                    trendRate: glucoseTrendRate,
                                    isDisplayOnly: glucoseIsDisplayOnly ?? false,
                                    wasUserEntered: glucoseWasUserEntered ?? false,
                                    syncIdentifier: syncIdentifier, syncVersion: 0)
        }
        return nil
    }
}
