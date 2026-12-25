//
//  MockGlucoseStore.swift
//  LoopTests
//
//  Created by Anna Quinlan on 8/7/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import LoopKit
@testable import Loop
@testable import LoopCore

class MockGlucoseStore: GlucoseStoreProtocol {

    var getGlucoseSamplesCallCount = 0

    func getGlucoseSamples(start: Date?, end: Date?) async throws -> [StoredGlucoseSample] {
        getGlucoseSamplesCallCount += 1
        return storedGlucose?.filterDateRange(start, end) ?? []
    }

    var addGlucoseSamplesResult: [StoredGlucoseSample]?

    func addGlucoseSamples(_ samples: [NewGlucoseSample]) async throws -> [StoredGlucoseSample] {
        if let addGlucoseSamplesResult {
            return addGlucoseSamplesResult
        }
        // Using the dose store error because we don't need to create GlucoseStore errors just for the mock store
        throw DoseStore.DoseStoreError.configurationError
    }

    let dateFormatter = ISO8601DateFormatter.localTimeDate()
    
    var storedGlucose: [StoredGlucoseSample]?
    
    var latestGlucose: GlucoseSampleValue? {
        return storedGlucose?.last
    }
}

extension MockGlucoseStore {
    public var bundle: Bundle {
        return Bundle(for: type(of: self))
    }

    public func loadFixture<T>(_ resourceName: String) -> T {
        let path = bundle.path(forResource: resourceName, ofType: "json")!
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)), options: []) as! T
    }

}

