//
//  ManualEntryDoseView.swift
//  Loop
//
//  Created by Pete Schwamb on 12/29/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import Combine
import SwiftUI
import LoopKit
import LoopKitUI
import LoopUI


struct ManualEntryDoseView: View {
    @ObservedObject var viewModel: ManualEntryDoseViewModel

    @State private var enteredBolusString = ""
    @State private var isInteractingWithChart = false
    @State private var isSavingDose = false
    @FocusState private var bolusFieldFocused: Bool

    @Environment(\.dismissAction) var dismiss

    var body: some View {
        List {
            self.chartSection
            self.summarySection

            ActionAreaInlineSlot(margin: 0)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
        .insetGroupedListStyle()
        .navigationBarTitle(self.title)
        .supportedInterfaceOrientations(.portrait)
        .inputForm(focus: $bolusFieldFocused)
        .actionAreaInset(inlineAtAccessibilitySizes: true) {
            actionButton.disabled(actionButtonDisabled)
        }
    }
    
    private var title: Text {
        return Text("Log Dose", comment: "Title for dose logging screen")
    }

    private var chartSection: some View {
        Section {
            VStack(spacing: 8) {
                HStack(spacing: 0) {
                    activeCarbsLabel
                    Spacer(minLength: 8)
                    activeInsulinLabel
                }

                // Use a ZStack to allow horizontally clipping the predicted glucose chart,
                // without clipping the point label on highlight, which draws outside the view's bounds.
                ZStack(alignment: .topLeading) {
                    Text("Glucose", comment: "Title for predicted glucose chart on bolus screen")
                        .font(.subheadline)
                        .bold()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(isInteractingWithChart ? 0 : 1)

                    predictedGlucoseChart
                        .padding(.horizontal, -4)
                        .padding(.top, UIFont.preferredFont(forTextStyle: .subheadline).lineHeight + 8) // Leave space for the 'Glucose' label + spacing
                        .clipped()
                }
                .frame(height: ceil(UIScreen.main.bounds.height / 4))
            }
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var activeCarbsLabel: some View {
        LabeledQuantity(
            label: Text("Active Carbs", comment: "Title describing quantity of still-absorbing carbohydrates"),
            quantity: viewModel.activeCarbs,
            unit: .gram
        )
    }
    
    @ViewBuilder
    private var activeInsulinLabel: some View {
        LabeledQuantity(
            label: Text("Active Insulin", comment: "Title describing quantity of still-absorbing insulin"),
            quantity: viewModel.activeInsulin,
            unit: .internationalUnit,
            maxFractionDigits: 2
        )
    }

    private var predictedGlucoseChart: some View {
        PredictedGlucoseChartView(
            chartManager: viewModel.chartManager,
            glucoseUnit: viewModel.glucoseUnit,
            glucoseValues: viewModel.glucoseValues,
            predictedGlucoseValues: viewModel.predictedGlucoseValues,
            targetGlucoseSchedule: viewModel.targetGlucoseSchedule,
            preMealOverride: viewModel.preMealOverride,
            scheduleOverride: viewModel.scheduleOverride,
            dateInterval: viewModel.chartDateInterval,
            isInteractingWithChart: $isInteractingWithChart
        )
    }

    private var summarySection: some View {
        Section {
            VStack(spacing: 16) {
                titleText
                    .bold()
                    .frame(maxWidth: .infinity, alignment: .leading)

                datePicker
            }
            .padding(.top, 8)
            
            insulinTypePicker

            bolusEntryRow
        }
    }
    
    private var titleText: Text {
        return Text("Dose Summary", comment: "Title for card to log dose")
    }

    private var glucoseFormatter: NumberFormatter {
        QuantityFormatter(for: viewModel.glucoseUnit).numberFormatter
    }

    private static let doseAmountFormatter: NumberFormatter = {
        let quantityFormatter = QuantityFormatter(for: .internationalUnit)
        return quantityFormatter.numberFormatter
    }()
    
    private var insulinTypePicker: some View {
        ExpandablePicker(
            with: viewModel.insulinTypePickerOptions,
            selectedValue: $viewModel.selectedInsulinType,
            label: NSLocalizedString("Insulin Type", comment: "Insulin type label")
        )
    }
    private var datePicker: some View {
        // Allow 6 hours before & after due to longest DIA
        ZStack(alignment: .topLeading) {
            DatePicker(
                String(""),
                selection: $viewModel.selectedDoseDate,
                in: Date().addingTimeInterval(-.hours(6))...Date().addingTimeInterval(.hours(6)),
                displayedComponents: [.date, .hourAndMinute]
            )
            .pickerStyle(WheelPickerStyle())
            
            Text(NSLocalizedString("Date", comment: "Date picker label"))
        }
    }
    

    private var bolusEntryRow: some View {
        HStack {
            Text("Bolus", comment: "Label for bolus entry row on bolus screen")
            Spacer()
            HStack(alignment: .firstTextBaseline) {
                LengthLimitedTextField(Self.doseAmountFormatter.string(from: 0.0)!, text: typedBolusEntry, maxLength: 5)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .font(.title)
                    .multilineTextAlignment(.trailing)
                    .foregroundColor(.loopAccent)
                    .inputField(focus: $bolusFieldFocused)
                bolusUnitsLabel
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("textField_Bolus")
    }

    private var bolusUnitsLabel: some View {
        Text(QuantityFormatter(for: .internationalUnit).localizedUnitStringWithPlurality())
            .foregroundColor(Color(.secondaryLabel))
    }

    private var typedBolusEntry: Binding<String> {
        Binding(
            get: { self.enteredBolusString },
            set: { newValue in
                self.enteredBolusString = newValue
                self.viewModel.enteredBolus = LoopQuantity(unit: .internationalUnit, doubleValue: Self.doseAmountFormatter.number(from: newValue)?.doubleValue ?? 0)
            }
        )
    }

    private var enteredBolusAmount: Double {
        Self.doseAmountFormatter.number(from: enteredBolusString)?.doubleValue ?? 0
    }

    private var actionButtonDisabled: Bool {
        enteredBolusAmount <= 0 || isSavingDose
    }

    private var actionButton: some View {
        Button<Text>(
            action: {
                isSavingDose = true
                Task {
                    do {
                        try await self.viewModel.saveManualDose()
                        self.dismiss()
                    } catch {
                        isSavingDose = false
                    }
                }
            },
            label: {
                return Text("Log Dose", comment: "Button text to log a dose")
            }
        )
        .buttonStyle(ActionButtonStyle(.primary))
    }
}

extension InsulinType: @retroactive Labeled {
    public var label: String {
        return title
    }
}
