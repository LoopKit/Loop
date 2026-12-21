//
//  MockDoseStore.swift
//  LoopTests
//
//  Created by Anna Quinlan on 8/7/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import HealthKit
import LoopKit
@testable import Loop
@testable import LoopCore

class MockDoseStore: DoseStoreProtocol {
    func getNormalizedDoseEntries(start: Date, end: Date?) async throws -> [LoopKit.DoseEntry] {
        return doseHistory ?? [] + addedDoses
    }

    func getBoluses(start: Date?, end: Date?) async throws -> [DoseEntry] {
        let boluses = (bolusHistory ?? doseHistory ?? addedDoses).filter { dose in
            dose.type == .bolus && dose.endDate >= (start ?? .distantPast) && dose.startDate <= (end ?? .distantFuture)
        }
        await afterReadingBoluses?()
        return boluses
    }

    var bolusHistory: [DoseEntry]?
    var afterReadingBoluses: (@MainActor () async -> Void)?

    var addedDoses: [DoseEntry] = []

    func addDoses(_ doses: [DoseEntry], from device: HKDevice?) async throws {
        addedDoses = doses
    }
    
    var lastReservoirValue: LoopKit.ReservoirValue?

    func getTotalUnitsDelivered(since startDate: Date) async throws -> InsulinValue {
        return InsulinValue(startDate: lastAddedPumpData, value: 0)
    }
    
    var lastAddedPumpData = Date.distantPast

    var doseHistory: [DoseEntry]?

    static let dateFormatter = ISO8601DateFormatter.localTimeDate()
    
}
