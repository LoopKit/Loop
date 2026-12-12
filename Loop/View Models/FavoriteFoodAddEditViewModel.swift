//
//  FavoriteFoodAddEditViewModel.swift
//  Loop
//
//  Created by Noah Brauner on 7/31/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKit
import LoopCore
import LoopAlgorithm

final class FavoriteFoodAddEditViewModel: ObservableObject {
    @Published var name = ""
    
    @Published var carbsQuantity: Double? = nil
    let preferredCarbUnit = LoopUnit.gram
    var maxCarbEntryQuantity: LoopQuantity { UserDefaults.standard.carbEntryLimits.maximumQuantity }
    
    @Published var foodType = ""

    @Published var absorptionTime: TimeInterval
    let minAbsorptionTime = LoopConstants.minCarbAbsorptionTime
    let maxAbsorptionTime = LoopConstants.maxCarbAbsorptionTime
    var absorptionRimesRange: ClosedRange<TimeInterval> {
        return minAbsorptionTime...maxAbsorptionTime
    }
    
    @Published var alert: CarbEntryAmountError?
    
    private let onSave: (NewFavoriteFood) -> ()
    
    init(originalFavoriteFood: StoredFavoriteFood?, onSave: @escaping (NewFavoriteFood) -> ()) {
        self.onSave = onSave
        if let food = originalFavoriteFood {
            self.originalFavoriteFood = food
            self.name = food.name
            self.carbsQuantity = food.carbsQuantity.doubleValue(for: preferredCarbUnit)
            self.foodType = food.foodType
            self.absorptionTime = food.absorptionTime
        }
        else {
            self.absorptionTime = .hours(3)
        }
    }
    
    init(carbsQuantity: Double?, foodType: String, absorptionTime: TimeInterval, onSave: @escaping (NewFavoriteFood) -> ()) {
        self.onSave = onSave
        self.carbsQuantity = carbsQuantity
        self.absorptionTime = absorptionTime
        
        // foodType of Apple 🍎 --> name: Apple, foodType: 🍎
        var name = foodType
        name.removeAll(where: \.isEmoji)
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.foodType = foodType.filter(\.isEmoji)
        self.name = name
    }
    
    var originalFavoriteFood: StoredFavoriteFood?
    private var originalGrams: Double? {
        originalFavoriteFood?.carbsQuantity.doubleValue(for: preferredCarbUnit)
    }

    var hasSavableChanges: Bool {
        guard !name.isEmpty, !foodType.isEmpty,
              CarbEntryLimits.hasPositiveSavedAmount(enteredGrams: carbsQuantity, originalGrams: originalGrams) else { return false }
        guard let original = originalFavoriteFood else { return true }
        return originalGrams != carbsQuantity || original.name != name || original.foodType != foodType
            || original.absorptionTime != absorptionTime
    }
    
    func save() {
        save(confirmedLargeQuantity: false)
    }

    private func save(confirmedLargeQuantity: Bool) {
        guard absorptionTime <= maxAbsorptionTime, hasSavableChanges, let carbsQuantity else { return }

        let quantity: LoopQuantity
        do {
            guard let savedQuantity = try UserDefaults.standard.carbEntryLimits.quantityForSaving(
                enteredGrams: carbsQuantity,
                originalGrams: originalGrams,
                warnForLargeAmounts: !confirmedLargeQuantity
            ) else { return }
            quantity = savedQuantity
        } catch {
            alert = error
            return
        }

        onSave(NewFavoriteFood(name: name, carbsQuantity: quantity, foodType: foodType, absorptionTime: absorptionTime))
    }
    
    func clearAlertAndSave() {
        self.alert = nil
        save(confirmedLargeQuantity: true)
    }
    
    func clearAlert() {
        self.alert = nil
    }
}
