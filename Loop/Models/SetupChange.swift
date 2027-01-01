//
//  SetupChange.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopAlgorithm

/// A change to the settings that shape dosing, used to tell how long a setup ran.
struct SetupChange: Equatable {
    enum Item: Equatable {
        /// A therapy setting changed; `profile` names the edited profile when profiles other than Default exist.
        case therapySetting(TherapySetting, profile: String? = nil)
        /// Another profile became active.
        case profileSwitch(to: String, from: String)
        case insulinType
        case insulinModel
        case dosingStrategy
        case experiment(ExperimentOption, enabled: Bool)
        /// A change the person marked themselves, such as starting a new routine.
        case custom(CustomSetupChange)
    }

    var date: Date
    /// The setup is known to be unchanged since `date`, but may be older.
    var isLowerBound: Bool
    var items: [Item]
    /// When the setup before this change started, as far as the records show.
    var previousDate: Date? = nil
    /// The therapy settings were first entered, during onboarding.
    var isInitialSetup = false

    /// Changes this close together are reported as one edit.
    static let groupingInterval = TimeInterval(hours: 1)

    /// Changes between consecutive records of a settings history, in any order.
    static func changes(in history: [StoredSettings]) -> [SetupChange] {
        // The insulin type comes from the pump, which has none while it's being replaced
        var insulinType: InsulinType?
        let sorted = history.sorted { $0.date < $1.date }.map { settings in
            var settings = settings
            settings.insulinType = settings.insulinType ?? insulinType
            insulinType = settings.insulinType
            return settings
        }
        // Records without therapy settings are saved before onboarding, and occasionally later
        guard let firstEntered = sorted.firstIndex(where: hasTherapySettings) else {
            return []
        }
        let entered = sorted[firstEntered...].filter(hasTherapySettings)
        var changes = zip(entered, entered.dropFirst()).compactMap { previous, current in
            let items = differences(from: previous, to: current)
            return items.isEmpty ? nil : SetupChange(date: current.date, isLowerBound: false, items: items)
        }
        if firstEntered > 0 {
            let initial = entered[0]
            changes.insert(SetupChange(date: initial.date, isLowerBound: false, items: differences(from: sorted[firstEntered - 1], to: initial), isInitialSetup: true), at: 0)
        }
        return changes
    }

    private static func hasTherapySettings(_ settings: StoredSettings) -> Bool {
        settings.basalRateSchedule != nil || settings.insulinSensitivitySchedule != nil || settings.carbRatioSchedule != nil
    }

    /// Experiments turned on or off between dosing decisions. Decisions from builds that didn't
    /// record experiments are skipped.
    static func changes(in records: [ExperimentsRecord]) -> [SetupChange] {
        var previous: Set<ExperimentOption>?
        var changes: [SetupChange] = []
        for record in records.sorted(by: { $0.date < $1.date }) {
            guard let recorded = record.algorithmExperiments else {
                continue
            }
            let current = Set(recorded.compactMap { ExperimentOption(rawValue: $0.identifier) })
            if let previous, previous != current {
                let items = ExperimentOption.allCases
                    .filter { previous.contains($0) != current.contains($0) }
                    .map { Item.experiment($0, enabled: current.contains($0)) }
                changes.append(SetupChange(date: record.date, isLowerBound: false, items: items))
            }
            previous = current
        }
        return changes
    }

    /// Adds an earlier change's items after this one's, keeping the later date.
    func merging(_ other: SetupChange) -> SetupChange {
        var merged = self
        merged.date = max(date, other.date)
        merged.isInitialSetup = isInitialSetup || other.isInitialSetup
        for item in other.items where !merged.items.contains(item) {
            merged.items.append(item)
        }
        return merged
    }

    static func differences(from a: StoredSettings, to b: StoredSettings) -> [Item] {
        var items: [Item] = []
        let previousProfile = TherapyProfiles.activeName(a.activeProfileName)
        let profile = TherapyProfiles.activeName(b.activeProfileName)
        // The active profile cannot be deleted, so a previous profile missing from the new settings was renamed
        if previousProfile != profile, b.resolvedTherapyProfiles.contains(where: { $0.name == previousProfile }) {
            // The schedules changed with the switch, to the values of the profile switched to. A scheduled switch
            // between two stored profiles repeats a setup that is already in place.
            let isScheduledSwitchBetweenStoredProfiles = b.activeProfileSwitchTrigger == .scheduled
                && a.resolvedTherapyProfiles.contains(where: { $0.name == profile })
            if !isScheduledSwitchBetweenStoredProfiles {
                items.append(.profileSwitch(to: profile, from: previousProfile))
            }
        } else {
            let editedProfile = b.therapyProfiles.isEmpty ? nil : profile
            if a.basalRateSchedule?.items != b.basalRateSchedule?.items {
                items.append(.therapySetting(.basalRate, profile: editedProfile))
            }
            if !sameSchedule(a.insulinSensitivitySchedule, b.insulinSensitivitySchedule) {
                items.append(.therapySetting(.insulinSensitivity, profile: editedProfile))
            }
            if !sameSchedule(a.carbRatioSchedule, b.carbRatioSchedule) {
                items.append(.therapySetting(.carbRatio, profile: editedProfile))
            }
            if !sameRanges(a.glucoseTargetRangeSchedule?.quantityRanges.map(\.value), b.glucoseTargetRangeSchedule?.quantityRanges.map(\.value))
                || a.glucoseTargetRangeSchedule?.quantityRanges.map(\.startTime) != b.glucoseTargetRangeSchedule?.quantityRanges.map(\.startTime) {
                items.append(.therapySetting(.glucoseTargetRange, profile: editedProfile))
            }
        }
        // A scheduled switch brings these edits into use without being listed itself
        let scheduledNames = Set(b.scheduledSwitches.map(\.profileName))
        for edited in b.resolvedTherapyProfiles where edited.name != profile && scheduledNames.contains(edited.name) {
            guard let original = a.resolvedTherapyProfiles.first(where: { $0.name == edited.name }) else {
                continue
            }
            let differing = edited.schedulesDiffering(from: original)
            let settings: [(TherapyProfileSchedule, TherapySetting)] = [(.basalRate, .basalRate), (.insulinSensitivity, .insulinSensitivity),
                                                                        (.carbRatio, .carbRatio), (.correctionRange, .glucoseTargetRange)]
            items += settings.filter { differing.contains($0.0) }.map { .therapySetting($0.1, profile: edited.name) }
        }
        if !sameRanges(a.preMealTargetRange.map { [$0] }, b.preMealTargetRange.map { [$0] }) {
            items.append(.therapySetting(.preMealCorrectionRangeOverride))
        }
        if !sameQuantity(a.suspendThreshold?.quantity, b.suspendThreshold?.quantity) {
            items.append(.therapySetting(.suspendThreshold))
        }
        if a.maximumBasalRatePerHour != b.maximumBasalRatePerHour || a.maximumBolus != b.maximumBolus {
            items.append(.therapySetting(.deliveryLimits))
        }
        if let aType = a.insulinType, let bType = b.insulinType, aType != bType {
            items.append(.insulinType)
        }
        if a.defaultRapidActingModel != b.defaultRapidActingModel {
            items.append(.insulinModel)
        }
        if a.automaticDosingStrategy != b.automaticDosingStrategy {
            items.append(.dosingStrategy)
        }
        return items
    }

    private static func sameSchedule(_ a: SingleQuantitySchedule?, _ b: SingleQuantitySchedule?) -> Bool {
        guard let a, let b else {
            return a == nil && b == nil
        }
        let aItems = a.quantities, bItems = b.quantities
        return aItems.count == bItems.count && zip(aItems, bItems).allSatisfy { x, y in
            x.startTime == y.startTime && sameQuantity(x.value, y.value)
        }
    }

    private static func sameRanges(_ a: [ClosedRange<LoopQuantity>]?, _ b: [ClosedRange<LoopQuantity>]?) -> Bool {
        guard let a, let b else {
            return a == nil && b == nil
        }
        return a.count == b.count && zip(a, b).allSatisfy { x, y in
            sameQuantity(x.lowerBound, y.lowerBound) && sameQuantity(x.upperBound, y.upperBound)
        }
    }

    // A value saved in mmol/L is rounded to 0.1, which can be ~2% from the same value in mg/dL
    private static func sameQuantity(_ a: LoopQuantity?, _ b: LoopQuantity?) -> Bool {
        guard let a, let b else {
            return a == nil && b == nil
        }
        let x = a.doubleValue(for: a.unit), y = b.doubleValue(for: a.unit)
        let tolerance = a.unit == b.unit ? 1e-9 : 0.02
        return abs(x - y) <= tolerance * max(abs(x), abs(y))
    }
}

/// The date of a dosing decision and the experiments it ran with, decoded without the rest of the decision.
struct ExperimentsRecord: Codable, Equatable {
    let date: Date
    /// Nil for builds that didn't record experiments.
    let algorithmExperiments: [AlgorithmExperiment]?

    /// The first record with experiments, then each record where they changed.
    static func transitions(_ records: [ExperimentsRecord]) -> [ExperimentsRecord] {
        var kept: [ExperimentsRecord] = []
        var previous: Set<String>?
        for record in records.sorted(by: { $0.date < $1.date }) {
            guard let experiments = record.algorithmExperiments else {
                continue
            }
            let identifiers = Set(experiments.map(\.identifier))
            if identifiers != previous {
                kept.append(ExperimentsRecord(date: record.date, algorithmExperiments: experiments.map { AlgorithmExperiment(identifier: $0.identifier) }))
                previous = identifiers
            }
        }
        return kept
    }
}

/// The experiment transitions read from dosing decisions so far, so each decision is read once.
struct ExperimentsHistoryCache {
    private struct Stored: Codable {
        var records: [ExperimentsRecord]
        var readThrough: Date
    }

    private let defaults: UserDefaults
    private let key = "com.loopkit.Loop.experimentsHistory"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Reads the decisions since the last call with `read(start)` and returns every transition since `start`.
    func records(since start: Date, now: Date, read: (Date) async throws -> [ExperimentsRecord]) async throws -> [ExperimentsRecord] {
        let stored = defaults.data(forKey: key).flatMap { try? PropertyListDecoder().decode(Stored.self, from: $0) }
        let readFrom = max(start, stored?.readThrough ?? start)
        let records = ExperimentsRecord.transitions((stored?.records ?? []) + (try await read(readFrom)))
        // Keep the last record before `start`, which says what was in effect then
        let current = records.filter { $0.date >= start }
        let kept = (records.last { $0.date < start }.map { [$0] } ?? []) + current
        defaults.set(try? PropertyListEncoder().encode(Stored(records: kept, readThrough: now)), forKey: key)
        return kept
    }
}

/// A change the person marks on a date, with an optional note such as "started walking in the mornings".
struct CustomSetupChange: Codable, Equatable, Identifiable {
    var id = UUID()
    var date: Date
    var note: String?
}

struct CustomSetupChangeStore {
    private let defaults: UserDefaults
    private let key = "com.loopkit.Loop.customSetupChanges"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var changes: [CustomSetupChange] {
        defaults.data(forKey: key).flatMap { try? PropertyListDecoder().decode([CustomSetupChange].self, from: $0) } ?? []
    }

    func add(_ change: CustomSetupChange) {
        save(changes + [change])
    }

    func remove(id: UUID) {
        save(changes.filter { $0.id != id })
    }

    private func save(_ changes: [CustomSetupChange]) {
        defaults.set(try? PropertyListEncoder().encode(changes), forKey: key)
    }
}

/// Every setup change in Loop's records, from the settings history, the experiments recorded
/// on dosing decisions and the changes the person marked.
struct SetupHistory: Equatable {
    /// Oldest first, each with the date of the change before it.
    let changes: [SetupChange]
    /// The oldest record. The setup before the first change is known only since then.
    let start: Date?

    init(settings: [StoredSettings], experiments: [ExperimentsRecord], custom: [CustomSetupChange] = []) {
        let marked = custom.map { SetupChange(date: $0.date, isLowerBound: false, items: [.custom($0)]) }
        let individual = (SetupChange.changes(in: settings) + SetupChange.changes(in: experiments) + marked).sorted { $0.date < $1.date }
        var groups: [SetupChange] = []
        for change in individual {
            if let last = groups.last, change.date <= last.date + SetupChange.groupingInterval {
                groups[groups.count - 1] = change.merging(last)
            } else {
                groups.append(change)
            }
        }
        let start = (settings.map(\.date) + experiments.filter { $0.algorithmExperiments != nil }.map(\.date) + custom.map(\.date)).min()
        self.start = start
        changes = groups.indices.map { index in
            var change = groups[index]
            change.previousDate = index > 0 ? groups[index - 1].date : start
            return change
        }
    }

    /// The latest change, or without one, a lower bound at the oldest record.
    var latest: SetupChange? {
        changes.last ?? start.map { SetupChange(date: $0, isLowerBound: true, items: []) }
    }

    /// When the setup that `change` started was replaced, or nil if it's current.
    func end(of change: SetupChange) -> Date? {
        changes.first { $0.date > change.date }?.date
    }

    var customChanges: [CustomSetupChange] {
        changes.flatMap(\.customChanges)
    }
}

extension SetupChange {
    var customChanges: [CustomSetupChange] {
        items.compactMap {
            if case .custom(let change) = $0 { return change }
            return nil
        }
    }
}
