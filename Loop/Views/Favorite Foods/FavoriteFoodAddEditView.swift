//
//  AddEditFavoriteFoodView.swift
//  Loop
//
//  Created by Noah Brauner on 7/31/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKit
import LoopKitUI

struct FavoriteFoodAddEditView: View {
    private enum Field: Hashable {
        case name, carbQuantity
    }

    @Environment(\.dismiss) var dismiss
    
    @StateObject private var viewModel: FavoriteFoodAddEditViewModel
    
    @FocusState private var focusedField: Field?
    @State private var expandedRow: Row?
    @State private var showHowAbsorptionTimeWorks = false
    
    private var isNewEntry = true
        
    /// Initializer for adding a new favorite food or editing a `StoredFavoriteFood`
    init(originalFavoriteFood: StoredFavoriteFood? = nil, onSave: @escaping (NewFavoriteFood) -> Void) {
        self._viewModel = StateObject(wrappedValue: FavoriteFoodAddEditViewModel(originalFavoriteFood: originalFavoriteFood, onSave: onSave))
        self.isNewEntry = originalFavoriteFood == nil
    }
    
    /// Initializer for presenting the `FavoriteFoodAddEditView` prepopulated from the `CarbEntryView`
    init(carbsQuantity: Double?, foodType: String, absorptionTime: TimeInterval, onSave: @escaping (NewFavoriteFood) -> Void) {
        self._viewModel = StateObject(wrappedValue: FavoriteFoodAddEditViewModel(carbsQuantity: carbsQuantity, foodType: foodType, absorptionTime: absorptionTime, onSave: onSave))
    }
    
    var body: some View {
        if isNewEntry {
            NavigationView {
                content
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            dismissButton
                        }
                    }
                    .navigationBarTitle(String(localized: "New Favorite Food", comment: "Title of new favorite food screen"), displayMode: .inline)
            }
        }
        else {
            content
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        if viewModel.updatedFavoriteFood != nil {
                            dismissButton
                        }
                    }
                }
                .navigationBarBackButtonHidden(viewModel.updatedFavoriteFood != nil)
                .navigationBarTitle(viewModel.originalFavoriteFood?.title ?? "", displayMode: .inline)
        }
    }
    
    private var content: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .edgesIgnoringSafeArea(.all)
            
            ScrollView {
                card
                    .padding(.top, 8)
            }
        }
        .initialFocus($focusedField, equals: .name, when: isNewEntry && viewModel.name.isEmpty)
        .inputForm(focus: $focusedField)
        .actionAreaInset {
            saveActionButton
        }
        .onChange(of: focusedField) { _, field in
            if field != nil {
                expandedRow = nil
            }
        }
        .onDisappear {
            expandedRow = nil
        }
        .alert(item: $viewModel.alert, content: alert(for:))
        .sheet(isPresented: $showHowAbsorptionTimeWorks) {
            HowAbsorptionTimeWorksView()
        }
    }
    
    private var card: some View {
        VStack(spacing: 10) {
            let foodTypeFocused = focusBinding(for: .foodType)
            let absorptionTimeFocused = focusBinding(for: .absorptionTime)
            
            TextFieldRow(text: $viewModel.name, focus: $focusedField, equals: .name, title: String(localized: "Name", comment: "Label for name row on add favorite food screen"), placeholder: String(localized: "Apple", comment: "Default name on add favorite food screen"), next: .carbQuantity)

            CardSectionDivider()

            CarbQuantityRow(quantity: $viewModel.carbsQuantity, focus: $focusedField, equals: .carbQuantity, title: String(localized: "Carb Quantity", comment: "Label for carb quantity row on add favorite food screen"), preferredCarbUnit: viewModel.preferredCarbUnit, next: {
                focusedField = nil
                expandedRow = .foodType
            })

            CardSectionDivider()
            
            EmojiRow(text: $viewModel.foodType, isFocused: foodTypeFocused, emojiType: .food, title: String(localized: "Food Type", comment: "Label for food type entry on add favorite food screen"))

            CardSectionDivider()

            AbsorptionTimePickerRow(absorptionTime: $viewModel.absorptionTime, isFocused: absorptionTimeFocused, validDurationRange: viewModel.absorptionRimesRange, showHowAbsorptionTimeWorks: $showHowAbsorptionTimeWorks)
                .padding(.bottom, 2)
        }
        .padding(.vertical, 12)
        .padding(.horizontal)
        .background(CardBackground())
        .padding(.horizontal)
    }

    private func focusBinding(for row: Row) -> Binding<Bool> {
        Binding(
            get: { expandedRow == row },
            set: { focused in
                if focused {
                    focusedField = nil
                    expandedRow = row
                } else if expandedRow == row {
                    expandedRow = nil
                }
            }
        )
    }

    private func alert(for alert: FavoriteFoodAddEditViewModel.Alert) -> SwiftUI.Alert {
        switch alert {
        case .maxQuantityExceded:
            let message = String(
                format: NSLocalizedString("The maximum allowed amount is %@ grams.", comment: "Alert body displayed for quantity greater than max (1: maximum quantity in grams)"),
                NumberFormatter.localizedString(from: NSNumber(value: viewModel.maxCarbEntryQuantity.doubleValue(for: viewModel.preferredCarbUnit)), number: .none)
            )
            let okMessage = NSLocalizedString("com.loudnate.LoopKit.errorAlertActionTitle", value: "OK", comment: "The title of the action used to dismiss an error alert")
            return SwiftUI.Alert(
                title: Text("Large Meal Entered", comment: "Title of the warning shown when a large meal was entered"),
                message: Text(message),
                dismissButton: .cancel(Text(okMessage), action: viewModel.clearAlert)
            )
        case .warningQuantityValidation:
            let message = String(
                format: NSLocalizedString("Did you intend to enter %1$@ grams as the amount of carbohydrates for this meal?", comment: "Alert body when entered carbohydrates is greater than threshold (1: entered quantity in grams)"),
                NumberFormatter.localizedString(from: NSNumber(value: viewModel.carbsQuantity ?? 0), number: .none)
            )
            return SwiftUI.Alert(
                title: Text("Large Meal Entered", comment: "Title of the warning shown when a large meal was entered"),
                message: Text(message),
                primaryButton: .default(Text("No, edit amount", comment: "The title of the action used when rejecting the the amount of carbohydrates entered."), action: viewModel.clearAlert),
                secondaryButton: .cancel(Text("Yes", comment: "The title of the action used when confirming entered amount of carbohydrates."), action: viewModel.clearAlertAndSave)
            )
        }
    }
}

extension FavoriteFoodAddEditView {
    private var dismissButton: some View {
        Button(action: dismiss.callAsFunction) {
            Text("Cancel")
        }
    }
    
    private var saveActionButton: some View {
        Button(action: viewModel.save) {
            Text("Save")
        }
        .buttonStyle(ActionButtonStyle())
        .disabled(viewModel.updatedFavoriteFood == nil)
        .accessibilityIdentifier("button_Save")
    }
}

extension FavoriteFoodAddEditView {
    enum Row {
        case foodType, absorptionTime
    }
}
