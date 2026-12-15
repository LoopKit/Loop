//
//  SimpleBolusView.swift
//  Loop
//
//  Created by Pete Schwamb on 9/23/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKit
import LoopKitUI
import LoopCore

struct SimpleBolusView: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dismissAction) var dismiss
    
    private enum Field: Hashable {
        case glucose, carbs, bolus
    }

    @FocusState private var focusedField: Field?
    @State private var isClosedLoopOffInformationalModalVisible = false

    @ObservedObject var viewModel: SimpleBolusViewModel

    private var enteredManualGlucose: Binding<String> {
        Binding(
            get: { viewModel.manualGlucoseString },
            set: { newValue in
                guard newValue != viewModel.manualGlucoseString else { return }
                viewModel.manualGlucoseString = newValue
            }
        )
    }

    private var enteredCarbString: Binding<String> {
        Binding(
            get: { viewModel.enteredCarbString },
            set: { newValue in
                guard newValue != viewModel.enteredCarbString else { return }
                viewModel.enteredCarbString = newValue
            }
        )
    }
    
    private var enteredBolusString: Binding<String> {
        Binding(
            get: { viewModel.enteredBolusString },
            set: { newValue in
                guard newValue != viewModel.enteredBolusString else { return }
                viewModel.enteredBolusString = newValue
                viewModel.didEditBolusAmount = true
            }
        )
    }

    init(viewModel: SimpleBolusViewModel) {
        self.viewModel = viewModel
    }
    
    var title: String {
        if viewModel.displayMealEntry {
            return NSLocalizedString("Simple Meal Calculator", comment: "Title of simple bolus view when displaying meal entry")
        } else {
            return NSLocalizedString("Simple Bolus Calculator", comment: "Title of simple bolus view when not displaying meal entry")
        }
    }
        
    var body: some View {
        ScrollViewReader { scrollProxy in
            List() {
                self.infoSection
                self.summarySection

                ActionAreaInlineSlot(margin: 0)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            .contentMargins(.top, 16, for: .scrollContent)
            .insetGroupedListStyle()
            .keepKeyboardFieldVisible(focusedField, in: scrollProxy)
            .navigationBarTitle(Text(self.title), displayMode: .inline)
            .initialFocus($focusedField, equals: .glucose, when: viewModel.manualGlucoseString.isEmpty)
            .inputForm(focus: $focusedField)
            .actionAreaInset(inlineAtAccessibilitySizes: true) {
                actionAreaContent
            }
        }
        .alert(item: self.$viewModel.activeAlert, content: self.alert(for:))
    }
    
    private func formatGlucose(_ quantity: LoopQuantity) -> String {
        return displayGlucosePreference.format(quantity)
    }
    
    private var infoSection: some View {
        HStack {
            Image("Open Loop")
            Text("When out of Closed Loop mode, the app uses a simplified bolus calculator like a typical pump.")
                .font(.footnote)
                .foregroundColor(.secondary)
            infoButton
        }
    }
    
    private var infoButton: some View {
        Button(
            action: {
                self.viewModel.activeAlert = .infoPopup
            },
            label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 25))
                    .foregroundColor(.accentColor)
            }
        )
    }
    
    private var summarySection: some View {
        Section {
            glucoseEntryRow
                .id(Field.glucose)
            if viewModel.displayMealEntry {
                carbEntryRow
                    .id(Field.carbs)
            }
            recommendedBolusRow
            bolusEntryRow
                .id(Field.bolus)
        }
    }
    
    private var carbEntryRow: some View {
        HStack {
            Text("Carbohydrates", comment: "Label for carbohydrates entry row on simple bolus screen")
            Spacer()
            HStack(alignment: .firstTextBaseline) {
                LengthLimitedTextField(viewModel.carbPlaceholder, text: enteredCarbString, maxLength: 5)
                    .textFieldStyle(.plain)
                    .font(.title)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .inputField(focus: $focusedField, equals: .carbs)
                    .accessibilityLabel(Text("Carbohydrates"))
                carbUnitsLabel
            }
            .fixedSize()
            .modifier(LabelBackground())
            .accessibilityIdentifier("textField_Carbohydrates")
        }
    }

    private var glucoseEntryRow: some View {
        HStack {
            Text("Current Glucose", comment: "Label for glucose entry row on simple bolus screen")
            Spacer()
            HStack(alignment: .firstTextBaseline) {
                LengthLimitedTextField(
                    "– – –",
                    text: enteredManualGlucose,
                    maxLength: 4
                )
                .textFieldStyle(.plain)
                .font(.title.weight(.heavy))
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .inputField(focus: $focusedField, equals: .glucose, next: viewModel.displayMealEntry ? .carbs : nil)
                .accessibilityLabel(Text("Current Glucose"))
                .accessibilityIdentifier("textField_CurrentGlucose")

                glucoseUnitsLabel
            }
            .fixedSize()
            .modifier(LabelBackground())
        }
    }
    
    private var recommendedBolusRow: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Recommended Bolus", comment: "Label for recommended bolus row on simple bolus screen")
                Spacer()
                HStack(alignment: .firstTextBaseline) {
                    Text(viewModel.recommendedBolus)
                        .font(.title)
                        .foregroundColor(Color(.label))
                        .padding([.top, .bottom], 4)
                        .accessibilityIdentifier("staticText_RecommendedBolus")
                    bolusUnitsLabel
                }
            }
            .padding(.trailing, 8)
            if let activeInsulin = viewModel.activeInsulin {
                HStack(alignment: .center, spacing: 3) {
                    Text("Adjusted for")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("Active Insulin")
                        .font(.footnote)
                        .bold()
                    Text(activeInsulin)
                        .font(.footnote)
                        .bold()
                        .foregroundColor(.secondary)
                    bolusUnitsLabel
                        .font(.footnote)
                        .bold()
                }
            }
        }
    }
    
    private var bolusEntryRow: some View {
        HStack {
            Text("Bolus", comment: "Label for bolus entry row on simple bolus screen")
            Spacer()
            HStack(alignment: .firstTextBaseline) {
                LengthLimitedTextField("0", text: enteredBolusString, maxLength: 5)
                    .textFieldStyle(.plain)
                    .font(.title)
                    .foregroundStyle(Color.loopAccent)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .inputField(focus: $focusedField, equals: .bolus)
                    .accessibilityLabel(Text("Bolus"))
                
                bolusUnitsLabel
            }
            .fixedSize()
            .modifier(LabelBackground())
            .accessibilityIdentifier("textField_Bolus")
        }
    }

    private var carbUnitsLabel: some View {
        Text(QuantityFormatter(for: .gram).localizedUnitStringWithPlurality())
            .foregroundColor(Color(.secondaryLabel))
    }
    
    private var glucoseUnitsLabel: some View {
        Text(displayGlucosePreference.formatter.localizedUnitStringWithPlurality())
            .fixedSize()
            .foregroundColor(Color(.secondaryLabel))
    }

    private var bolusUnitsLabel: Text {
        Text(QuantityFormatter(for: .internationalUnit).localizedUnitStringWithPlurality())
            .foregroundColor(Color(.secondaryLabel))
    }

    @ViewBuilder
    private var actionAreaContent: some View {
        if viewModel.isNoticeVisible {
            warning(for: viewModel.activeNotice!)
                .transition(AnyTransition.opacity.combined(with: .move(edge: .bottom)))
        }
        actionButton
    }
    
    private var actionButton: some View {
        Button<Text>(
            action: {
                Task {
                    if await viewModel.saveAndDeliver() {
                        self.dismiss()
                    }
                }
            },
            label: {
                switch viewModel.actionButtonAction {
                case .saveWithoutBolusing:
                    return Text("Save without Bolusing", comment: "Button text to save carbs and/or manual glucose entry without a bolus")
                case .saveAndDeliver:
                    return Text("Save Carbs & Deliver", comment: "Button text to save carbs and/or manual glucose entry and deliver a bolus")
                case .enterBolus:
                    return Text("Enter Bolus", comment: "Button text to begin entering a bolus")
                case .deliver:
                    return Text("Deliver", comment: "Button text to deliver a bolus")
                }
            }
        )
        .disabled(viewModel.actionButtonDisabled || viewModel.actionButtonAction == .enterBolus)
        .buttonStyle(ActionButtonStyle(.primary))
        .accessibilityIdentifier("button_bolusAction")
    }
    
    private func alert(for alert: SimpleBolusViewModel.Alert) -> SwiftUI.Alert {
        switch alert {
        case .carbEntryPersistenceFailure:
            return SwiftUI.Alert(
                title: Text("Unable to Save Carb Entry", comment: "Alert title for a carb entry persistence error"),
                message: Text("An error occurred while trying to save your carb entry.", comment: "Alert message for a carb entry persistence error")
            )
        case .manualGlucoseEntryPersistenceFailure:
            return SwiftUI.Alert(
                title: Text("Unable to Save Manual Glucose Entry", comment: "Alert title for a manual glucose entry persistence error"),
                message: Text("An error occurred while trying to save your manual glucose entry.", comment: "Alert message for a manual glucose entry persistence error")
            )
        case .bolusNotDelivered:
            return SwiftUI.Alert(
                title: Text("Bolus Not Delivered", comment: "Alert title when the pump refused the bolus and nothing was saved"),
                message: Text(viewModel.bolusNotDeliveredMessage ?? "")
            )
        case .entryNotSavedAfterBolus:
            return SwiftUI.Alert(
                title: Text("Entry Not Saved", comment: "Alert title when the bolus went to the pump but the carb or glucose entry could not be saved"),
                message: Text("Your bolus was sent to the pump, but your entry could not be saved. Add it again without a bolus.", comment: "Alert message when the bolus went to the pump but the carb or glucose entry could not be saved"),
                dismissButton: .default(Text("OK", comment: "Button to dismiss an alert")) { dismiss() }
            )
        case .carbsNotSavedAfterBolus:
            return SwiftUI.Alert(
                title: Text("Carbs Not Saved", comment: "Alert title when the bolus went to the pump but the carb entry could not be saved"),
                message: Text("Your bolus was sent to the pump, but your carb entry could not be saved. Add the carbs again without a bolus.", comment: "Alert message when the bolus went to the pump but the carb entry could not be saved"),
                dismissButton: .default(Text("OK", comment: "Button to dismiss an alert")) { dismiss() }
            )
        case .infoPopup:
            return closedLoopOffInformationalModal()
        }
        
    }
        
    private func warning(for notice: SimpleBolusViewModel.Notice) -> some View {
        
        switch notice {
        case .glucoseBelowSuspendThreshold:
            let title: Text
            if viewModel.bolusRecommended {
                title = Text("Low Glucose", comment: "Title for bolus screen warning when glucose is below suspend threshold, but a bolus is recommended")
            } else {
                title = Text("No Bolus Recommended", comment: "Title for bolus screen warning when glucose is below suspend threshold, and a bolus is not recommended")
            }
            let suspendThresholdString = formatGlucose(viewModel.suspendThreshold!)
            return WarningView(
                title: title,
                caption: Text(String(format: NSLocalizedString("Your glucose is below your glucose safety limit, %1$@.", comment: "Format string for bolus screen warning when no bolus is recommended due input value below glucose safety limit. (1: suspendThreshold)"), suspendThresholdString))
            )
        case .glucoseWarning:
            let warningThresholdString = formatGlucose(LoopConstants.simpleBolusCalculatorGlucoseWarningLimit)
            return WarningView(
                title: Text("Low Glucose", comment: "Title for bolus screen warning when glucose is below glucose warning limit."),
                caption: Text(String(format: NSLocalizedString("Your glucose is below %1$@. Are you sure you want to bolus?", comment: "Format string for simple bolus screen warning when glucose is below glucose warning limit."), warningThresholdString))
            )
        case .glucoseBelowRecommendationLimit:
            let caption: String
            if viewModel.displayMealEntry {
                caption = NSLocalizedString("Your glucose is low. Eat carbs and consider waiting to bolus until your glucose is in a safe range.", comment: "Format string for meal bolus screen warning when no bolus is recommended due to glucose input value below recommendation threshold")
            } else {
                caption = NSLocalizedString("Your glucose is low. Eat carbs and monitor closely.", comment: "Bolus screen warning when no bolus is recommended due to glucose input value below recommendation threshold for meal bolus")
            }
            return WarningView(
                title: Text("No Bolus Recommended", comment: "Title for bolus screen warning when no bolus is recommended"),
                caption: Text(caption)
            )
        case .glucoseOutOfAllowedInputRange:
            let glucoseMinString = formatGlucose(LoopConstants.validManualGlucoseEntryRange.lowerBound)
            let glucoseMaxString = formatGlucose(LoopConstants.validManualGlucoseEntryRange.upperBound)
            return WarningView(
                title: Text("Glucose Entry Out of Range", comment: "Title for bolus screen warning when glucose entry is out of range"),
                caption: Text(String(format: NSLocalizedString("A manual glucose entry must be between %1$@ and %2$@.", comment: "Warning for simple bolus when glucose entry is out of range. (1: upper bound) (2: lower bound)"), glucoseMinString, glucoseMaxString)))
        case .maxBolusExceeded:
            return WarningView(
                title: Text("Maximum Bolus Exceeded", comment: "Title for bolus screen warning when max bolus is exceeded"),
                caption: Text(String(format: NSLocalizedString("Your maximum bolus amount is %1$@.", comment: "Warning for simple bolus when max bolus is exceeded. (1: maximum bolus)"), viewModel.maximumBolusAmountString )))
        case .recommendationExceedsMaxBolus:
            return WarningView(
                title: Text("Recommended Bolus Exceeds Maximum Bolus", comment: "Title for bolus screen warning when recommended bolus exceeds max bolus"),
                caption: Text(String(format: NSLocalizedString("Your recommended bolus exceeds your maximum bolus amount of %1$@.", comment: "Warning for simple bolus when recommended bolus exceeds max bolus. (1: maximum bolus)"), viewModel.maximumBolusAmountString )))
        case .carbohydrateEntryTooLarge:
            let maximumCarbohydrateString = QuantityFormatter(for: .gram).string(from: LoopConstants.maxCarbEntryQuantity)!
            return WarningView(
                title: Text("Carbohydrate Entry Too Large", comment: "Title for bolus screen warning when carbohydrate entry is too large"),
                caption: Text(String(format: NSLocalizedString("The maximum amount allowed is %1$@.", comment: "Warning for simple bolus when carbohydrate entry is too large. (1: maximum carbohydrate entry)"), maximumCarbohydrateString)))
        }
    }
    
    private func closedLoopOffInformationalModal() -> SwiftUI.Alert {
        return SwiftUI.Alert(
            title: Text("Closed Loop OFF", comment: "Alert title for closed loop off informational modal"),
            message: Text(String(format: NSLocalizedString("%1$@ is operating with Closed Loop in the OFF position. Your pump and CGM will continue operating, but the app will not adjust dosing automatically.", comment: "Alert message for closed loop off informational modal. (1: app name)"), Bundle.main.bundleDisplayName))
        )
    }

}


struct SimpleBolusCalculatorView_Previews: PreviewProvider {
    class MockSimpleBolusViewDelegate: SimpleBolusViewModelDelegate {
        func saveGlucose(sample: NewGlucoseSample) async throws -> StoredGlucoseSample {
            return StoredGlucoseSample(startDate: sample.date, quantity: sample.quantity)
        }
        
        func addCarbEntry(_ carbEntry: LoopKit.NewCarbEntry) async throws -> StoredCarbEntry {
            StoredCarbEntry(
                startDate: carbEntry.startDate,
                quantity: carbEntry.quantity,
                uuid: UUID(),
                provenanceIdentifier: UUID().uuidString,
                syncIdentifier: carbEntry.syncIdentifier,
                syncVersion: 1,
                foodType: carbEntry.foodType,
                absorptionTime: carbEntry.absorptionTime,
                createdByCurrentApp: true,
                userCreatedDate: Date(),
                userUpdatedDate: nil)
        }
        
        func insulinOnBoard(at date: Date) async -> InsulinValue? {
            return nil
        }

        func enactBolus(units: Double, metadata: DoseMetadata, activationType: BolusActivationType) {
        }
        
        func insulinOnBoard(at date: Date, completion: @escaping (DoseStoreResult<InsulinValue>) -> Void) {
            completion(.success(InsulinValue(startDate: date, value: 2.0)))
        }
        
        func computeSimpleBolusRecommendation(at date: Date, mealCarbs: LoopQuantity?, manualGlucose: LoopQuantity?) -> BolusDosingDecision? {
            var decision = BolusDosingDecision(for: .simpleBolus)
            decision.manualBolusRecommendation = ManualBolusRecommendationWithDate(recommendation: ManualBolusRecommendation(amount: 3),
                                                                                   date: Date())
            return decision
        }
        
        func storeManualBolusDosingDecision(_ bolusDosingDecision: BolusDosingDecision, withDate date: Date) {
        }
        
        var displayGlucosePreference: DisplayGlucosePreference {
            return DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter)
        }
        
        var maximumBolus: Double? {
            return 6
        }
        
        var suspendThreshold: LoopQuantity? {
            return LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 75)
        }
    }

    static var previewViewModel: SimpleBolusViewModel = SimpleBolusViewModel(
        delegate: MockSimpleBolusViewDelegate(),
        displayMealEntry: true,
        displayGlucosePreference: DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter)
    )

    static var previews: some View {
        NavigationView {
            SimpleBolusView(viewModel: previewViewModel)
        }
        .previewDevice("iPod touch (7th generation)")
        .environmentObject(DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter))
    }
}
