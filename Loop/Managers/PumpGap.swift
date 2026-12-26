//
//  PumpGap.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit

/// Time with no pump attached, kept so the user can be asked about insulin taken another way.
struct PumpGap: Codable, Equatable {
    static let minimumDurationToAsk: TimeInterval = .hours(1)

    /// When the pump came off, while no pump has been added since.
    private(set) var removedAt: Date?

    /// The start of a gap the user has not been asked about yet.
    private(set) var unansweredSince: Date?

    mutating func record(_ events: [NewPumpEvent]) {
        for event in events.sorted(by: { $0.date < $1.date }) {
            switch event.type {
            case .pumpRemoved:
                removedAt = removedAt ?? event.date
            case .pumpAdded:
                if let removedAt, event.date.timeIntervalSince(removedAt) > Self.minimumDurationToAsk {
                    unansweredSince = min(removedAt, unansweredSince ?? removedAt)
                }
                removedAt = nil
            default:
                break
            }
        }
    }

    mutating func markAnswered() {
        unansweredSince = nil
    }
}
