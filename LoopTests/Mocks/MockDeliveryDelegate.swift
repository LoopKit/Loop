//
//  MockDeliveryDelegate.swift
//  LoopTests
//
//  Created by Pete Schwamb on 12/1/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
@testable import Loop
@testable import LoopCore

class MockDeliveryDelegate: DeliveryDelegate {
    var isSuspended: Bool = false

    var isManualTempBasalRunning: Bool = false

    var pumpInsulinType: InsulinType?
    
    var basalDeliveryState: PumpManagerStatus.BasalDeliveryState?
    
    var isPumpConfigured: Bool = true

    var pumpManagerStatus: PumpManagerStatus?

    var pumpStatusHighlight: DeviceStatusHighlight?

    var pumpLifecycleProgress: DeviceLifecycleProgress?

    var cgmManagerStatus: CGMManagerStatus?

    var cgmStatusHighlight: DeviceStatusHighlight?

    var cgmLifecycleProgress: DeviceLifecycleProgress?

    var lastEnact: (bolus: Double?, tempBasal: TempBasalRecommendation?)

    func enact(bolus: Double?, tempBasal: TempBasalRecommendation?, decisionId: UUID?) async throws {
        lastEnact = (bolus, tempBasal)
    }

    var lastBolus: Double?
    var lastBolusActivationType: BolusActivationType?
    var bolusError: Error?

    func enactBolus(units: Double, metadata: DoseMetadata, activationType: BolusActivationType) async throws {
        if let bolusError {
            throw bolusError
        }
        lastBolus = units
        lastBolusActivationType = activationType
    }
    
    func roundBasalRate(unitsPerHour: Double) -> Double {
        (unitsPerHour * 20).rounded() / 20.0
    }
    
    func roundBolusVolume(units: Double) -> Double {
        (units * 20).rounded() / 20.0
    }
    

}
