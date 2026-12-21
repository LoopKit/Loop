//
//  DoseStoreProtocol.swift
//  Loop
//
//  Created by Anna Quinlan on 8/17/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import LoopKit
import HealthKit

public protocol DoseStoreProtocol: AnyObject {
    func getNormalizedDoseEntries(start: Date, end: Date?) async throws -> [DoseEntry]

    func getBoluses(start: Date?, end: Date?) async throws -> [DoseEntry]

    func addDoses(_ doses: [DoseEntry], from device: HKDevice?) async throws

    var lastReservoirValue: ReservoirValue? { get }

    var lastAddedPumpData: Date { get }
}

extension DoseStore: DoseStoreProtocol {}
