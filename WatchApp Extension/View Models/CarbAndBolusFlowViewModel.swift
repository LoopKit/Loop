//
//  CarbAndBolusFlowViewModel.swift
//  WatchApp Extension
//
//  Created by Michael Pangburn on 3/31/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import Foundation
import Combine
import WatchKit
import WatchConnectivity
import LoopKit
import LoopCore

@MainActor
final class CarbAndBolusFlowViewModel: ObservableObject {
    enum Error: Swift.Error {
        case potentialCarbEntryMessageSendFailure
        case carbEntryTimeFailure
        case bolusMessageSendFailure
    }

    // MARK: - Published state
    @Published var isComputingRecommendedBolus = false
    @Published var recommendedBolusAmount: Double?
    @Published var bolusPickerValues: BolusPickerValues
    @Published var error: Error?

    // MARK: - Other state
    let interactionStartDate = Date()
    var carbEntryUnderConsideration: NewCarbEntry? {   // CarbAndBolusFlowViewModel+PodLoan.swift reads it
        didSet { if oldValue != carbEntryUnderConsideration { loanRecommendationIsForEntry = false } }
    }
    // During a loan (CarbAndBolusFlowViewModel+PodLoan.swift): one recommendation asked of the watch at a time,
    // whether another was asked for meanwhile, and whether the number shown was computed for the entry considered.
    var loanRecommendationInFlight = false
    var loanRecommendationStale = false
    var loanRecommendationIsForEntry = false
    private var contextUpdateObservation: AnyObject?
    private var contextDate: Date?

    // MARK: - Constants
    private static let defaultSupportedBolusVolumes = (0...600).map { 0.05 * Double($0) } // U
    static let defaultMaxBolus: Double = 10 // U

    // MARK: - Initialization
    let configuration: CarbAndBolusFlow.Configuration

    init(
        configuration: CarbAndBolusFlow.Configuration
    ) {
        let loopManager = LoopDataManager.shared
        self.configuration = configuration

        self._bolusPickerValues = Published(
            initialValue: BolusPickerValues(
                supportedVolumes: loopManager.supportedBolusVolumes ?? Self.defaultSupportedBolusVolumes,
                maxBolus: Self.activeMaxBolus(loopManager)
            )
        )

        switch configuration {
        case .carbEntry:
            break
        case .manualBolus:
            // If we start out on the manual bolus screen, fetch a fresh recommendation immediately
            Task { @MainActor in
                await recommendBolus()
            }
        }

        observeLoanDecisions()

        contextUpdateObservation = NotificationCenter.default.addObserver(
            forName: LoopDataManager.didUpdateContextNotification,
            object: loopManager,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleContextUpdate(loopManager: loopManager)
            }
        }
    }

    func handleContextUpdate(loopManager: LoopDataManager) {

        self.bolusPickerValues = BolusPickerValues(
            supportedVolumes: loopManager.supportedBolusVolumes ?? Self.defaultSupportedBolusVolumes,
            maxBolus: Self.activeMaxBolus(loopManager)
        )

        switch self.configuration {
        case .carbEntry:
            // If this new context wasn't generated in response to a potential carb entry message,
            // recompute the recommended bolus for the carb entry under consideration.
            let wasContextGeneratedFromPotentialCarbEntryMessage = loopManager.displayContext?.potentialCarbEntry != nil
            if !wasContextGeneratedFromPotentialCarbEntryMessage, let entry = self.carbEntryUnderConsideration {
                Task { @MainActor in
                    await self.recommendBolus(with: entry)
                }
            }
        case .manualBolus:
            // During a loan the watch's context carries no recommendation: the screen asks the watch's
            // loop for its own, again at each change of what it displays.
            if let session = loanSessionIfActive { return recommendLoanBolus(with: nil, session: session) }
            let activeContext = loopManager.displayContext
            self.contextDate = activeContext?.creationDate
            if self.recommendedBolusAmount != activeContext?.recommendedBolusDose {
                self.recommendedBolusAmount = activeContext?.recommendedBolusDose
            }
        }
    }

    deinit {
        if let observation = contextUpdateObservation {
            NotificationCenter.default.removeObserver(observation)
        }
    }

    func discardCarbEntryUnderConsideration() {
        carbEntryUnderConsideration = nil
        recommendedBolusAmount = nil
    }

    func recommendBolus(forGrams grams: Int, eatenAt carbEntryDate: Date, absorptionTime carbAbsorptionTime: CarbAbsorptionTime, lastEntryDate: Date) async {
        let entry = NewCarbEntry(
            date: lastEntryDate,
            syncIdentifier: UUID().uuidString,
            quantity: LoopQuantity(unit: .gram, doubleValue: Double(grams)),
            startDate: carbEntryDate,
            foodType: carbAbsorptionTime.emoji,
            absorptionTime: absorptionTime(for: carbAbsorptionTime)
        )

        guard entry.quantity.doubleValue(for: .gram) > 0 else {
            return
        }

        carbEntryUnderConsideration = entry
        await recommendBolus(with: entry)
    }

    private func recommendBolus(with entry: NewCarbEntry? = nil) async {
        if let session = loanSessionIfActive { return recommendLoanBolus(with: entry, session: session) }

        do {
            isComputingRecommendedBolus = true
            let context = try await WCSession.default.fetchBolusRecommendation(entry)

            // Only update if this recommendation corresponds to the current carb entry under consideration.
            guard context.potentialCarbEntry == self.carbEntryUnderConsideration else {
                return
            }

            defer {
                self.isComputingRecommendedBolus = false
            }

            self.contextDate = context.creationDate

            // Don't publish a new value if the recommendation has not changed.
            guard self.recommendedBolusAmount != context.recommendedBolusDose else {
                return
            }

            self.recommendedBolusAmount = context.recommendedBolusDose
        } catch {
            isComputingRecommendedBolus = false
            WKInterfaceDevice.current().play(.failure)
            self.error = error is CarbEntryTimeError ? .carbEntryTimeFailure : .potentialCarbEntryMessageSendFailure
        }
    }

    private func absorptionTime(for carbAbsorptionTime: CarbAbsorptionTime) -> TimeInterval {
        let defaultTimes = LoopCoreConstants.defaultCarbAbsorptionTimes

        switch carbAbsorptionTime {
        case .fast:
            return defaultTimes.fast
        case .medium:
            return defaultTimes.medium
        case .slow:
            return defaultTimes.slow
        }
    }

    func addCarbsWithoutBolusing() async throws {
        guard let carbEntry = carbEntryUnderConsideration else {
            assertionFailure("Attempting to add carbs without a carb entry")
            return
        }

        try await sendSetBolusUserInfo(carbEntry: carbEntry, bolus: 0)
    }

    func addCarbsAndDeliverBolus(_ bolusAmount: Double) async throws {
        try await sendSetBolusUserInfo(carbEntry: carbEntryUnderConsideration, bolus: bolusAmount)
    }

    private func sendSetBolusUserInfo(carbEntry: NewCarbEntry?, bolus: Double) async throws {
        if let session = podLoanSession {
            switch session.loanController.bolusRoute(units: bolus) {
            case .watchPump: return podLoanDeliverOnWrist(carbEntry: carbEntry, bolus: bolus, session: session)
            case .refused(let reason): return podLoanRefuseBolus(bolus, reason: reason)
            case .stockRouteToPhone: break
            }
        }

        let bolus = SetBolusUserInfo(value: bolus, startDate: Date(), contextDate: self.contextDate, carbEntry: carbEntry, activationType: .activationTypeFor(recommendedAmount: recommendedBolusAmount, bolusAmount: bolus))
        // The phone saves the entry and pushes a context with it in COB before
        // it replies, so stop treating it as pending before sending.
        let pendingCarbEntry = carbEntryUnderConsideration
        carbEntryUnderConsideration = nil
        let updatedContext: WatchContext
        do {
            updatedContext = try await WCSession.default.sendBolusMessage(bolus)
        } catch {
            carbEntryUnderConsideration = pendingCarbEntry
            throw error
        }
        if bolus.carbEntry != nil {
            if bolus.value == 0 {
                // Notify for a successful carb entry (sans bolus)
                WKInterfaceDevice.current().play(.success)
            }
        }
        LoopDataManager.shared.updateContext(updatedContext)
    }
}

extension CarbAndBolusFlowViewModel.Error: LocalizedError {
    var failureReason: String? {
        switch self {
        case .carbEntryTimeFailure:
            return NSLocalizedString("Carb Entry Time Not Allowed", comment: "Watch alert title for a meal time beyond the future-entry limit")
        case .potentialCarbEntryMessageSendFailure:
            return NSLocalizedString("Unable to Reach iPhone", comment: "The title of the alert controller displayed after a potential carb entry send attempt fails")
        case .bolusMessageSendFailure:
            return NSLocalizedString("Bolus Failed", comment: "The title of the alert controller displayed after a bolus attempt fails")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .carbEntryTimeFailure:
            return NSLocalizedString("Choose an earlier meal time and try again. No carbs were saved and no bolus was delivered.", comment: "Watch recovery instruction after rejecting a future carb entry")
        case .potentialCarbEntryMessageSendFailure:
            return NSLocalizedString("Make sure your iPhone is nearby and try again.", comment: "The recovery message displayed after a potential carb entry send attempt fails")
        case .bolusMessageSendFailure:
            return NSLocalizedString("Make sure your iPhone is nearby and try again.", comment: "The recovery message displayed after a bolus attempt fails")
        }
    }
}

extension CarbAndBolusFlowViewModel.Error: Identifiable {
    var id: Self { self }
}
