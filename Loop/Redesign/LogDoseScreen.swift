//
//  LogDoseScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopAlgorithm
import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

/// Logging insulin the pump didn't give, such as from a pen. It drives the same ManualEntryDoseViewModel as
/// ManualEntryDoseView, so the time limit, insulin types and authentication are unchanged; only the layout is new.
///
/// It enters an amount the way the Bolus screen does, so it has to be plain that nothing is given: the screen opens by
/// saying so and says it again beside a button that is blue, not insulin's orange.
struct LogDoseScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dismissAction) private var dismiss

    @ObservedObject var viewModel: ManualEntryDoseViewModel

    @State private var amountText = ""
    @State private var isSaving = false
    @FocusState private var amountFocused: Bool

    /// Most pens turn in half units. Finer amounts can be typed.
    private static let step = 0.5

    private var units: Double { viewModel.enteredBolus.doubleValue(for: .internationalUnit) }
    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }
    /// Text such as "4..4" that isn't an amount, which the view model takes as none.
    private var isUnreadable: Bool { units == 0 && amountText.contains { ("1"..."9").contains($0) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                notice
                amountRow
                if isUnreadable {
                    Text(NSLocalizedString("That isn't an amount", comment: "Under the amount on the bolus screen when what was typed isn't a number, e.g. 4..4"))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.statusCritical)
                        .frame(maxWidth: .infinity)
                }
                LoopCard {
                    when
                    Divider()
                    insulinType
                }
                if units > 0 { effect }
            }
            .padding(.horizontal, LoopDesign.Space.s4)
            .padding(.top, LoopDesign.Space.s2)
            .padding(.bottom, LoopDesign.Space.s6)
            .contentShape(Rectangle())
            .onTapGesture { amountFocused = false }
        }
        .scrollDismissesKeyboard(.immediately)
        .inputForm(isInteractiveDismissDisabled: isSaving)
        .background(P.surface)
        .safeAreaInset(edge: .bottom, spacing: 0) { commit }
        .navigationBarTitle(Text("Log Dose", comment: "Title for dose logging screen"), displayMode: .inline)
        .supportedInterfaceOrientations(.portrait)
        .onDisappear { amountFocused = false }
    }

    private var notice: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(NSLocalizedString("This doesn't give insulin", comment: "Heading on the screen for logging insulin taken outside Loop"))
                .font(LoopDesign.Typeface.headline)
                .accessibilityAddTraits(.isHeader)
            Text(NSLocalizedString("It tells Loop about insulin you took another way, such as with a pen, so Loop can allow for it.", comment: "Under the heading on the screen for logging insulin taken outside Loop"))
                .font(LoopDesign.Typeface.subhead)
        }
        .foregroundStyle(P.ink)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, LoopDesign.Space.s1)
    }

    // MARK: Amount

    private func edit(_ text: String) {
        amountText = text
        viewModel.enteredBolus = LoopQuantity(unit: .internationalUnit, doubleValue: ManualEntryDoseViewModel.doseAmount(from: text))
    }

    private func format(_ units: Double) -> String {
        ManualEntryDoseViewModel.doseAmountFormatter.string(from: units) ?? ""
    }

    private func label(_ units: Double) -> String {
        String(format: NSLocalizedString("%1$@ U", comment: "Format string for an amount of insulin in units. (1: amount)"), format(units))
    }

    private var amountRow: some View {
        HStack(spacing: LoopDesign.Space.s2) {
            nudgeButton(up: false)
                .opacity(amountFocused ? 0 : 1)
            Spacer(minLength: 0)
            amountField
            Spacer(minLength: 0)
            if amountFocused {
                Button { amountFocused = false } label: {
                    Text(NSLocalizedString("Done", comment: "Button that puts the number pad away on the bolus screen"))
                        .font(LoopDesign.Typeface.subhead.weight(.semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: 56, height: 44)
                        .background(P.surfaceRaised, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                nudgeButton(up: true)
            }
        }
    }

    /// As on the Bolus screen, a hidden copy of the text sizes the field, so the unit sits right after it.
    private var amountField: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s1) {
            Text(amountText.isEmpty ? "0" : amountText)
                .font(Font(BolusScreen.amountFont))
                .padding(.trailing, 4)
                .hidden()
                .overlay(alignment: .leading) {
                    LengthLimitedTextField("0", text: Binding(get: { amountText }, set: edit), maxLength: 5)
                        .textFieldStyle(.plain)
                        .font(Font(BolusScreen.amountFont))
                        .foregroundStyle(isUnreadable ? P.statusCritical : P.ink)
                        .keyboardType(.decimalPad)
                        .inputField(focus: $amountFocused)
                        .disabled(isSaving)
                        .frame(minWidth: 40)
                        .accessibilityLabel(NSLocalizedString("Amount to log", comment: "VoiceOver label for the amount on the screen for logging insulin taken outside Loop"))
                        .accessibilityValue(label(units))
                        .accessibilityIdentifier("textField_LogDose")
                }
            Text(NSLocalizedString("U", comment: "Abbreviation for insulin units, after the amount on the bolus screen"))
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .foregroundStyle(P.inkMuted)
                .accessibilityHidden(true)
        }
        .onChange(of: amountFocused) { _, focused in
            // Typing starts from nothing, so digits are never added to an amount that was already there.
            if focused { edit("") }
        }
    }

    private func nextStep(up: Bool) -> Double {
        BolusAmount.step(from: units, up: up, by: Self.step, maximum: nil)
    }

    private func nudgeButton(up: Bool) -> some View {
        let enabled = !isSaving && !amountFocused && (up || units > 0)
        return Button {
            let next = nextStep(up: up)
            edit(next > 0 ? format(next) : "")
        } label: {
            Image(systemName: up ? "plus" : "minus")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(enabled ? P.ink : P.inkMuted.opacity(0.5))
                .frame(width: 52, height: 52)
                .background(P.surfaceRaised, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .frame(width: 56)
        .accessibilityLabel(String(format: up
                                   ? NSLocalizedString("Increase to %1$@", comment: "VoiceOver label for the plus button on the bolus screen. (1: the amount it sets, e.g. 4.4 U)")
                                   : NSLocalizedString("Decrease to %1$@", comment: "VoiceOver label for the minus button on the bolus screen. (1: the amount it sets, e.g. 4.3 U)"),
                                   label(nextStep(up: up))))
        .accessibilityValue(label(units))
        .accessibilityIdentifier(up ? "button_LogDoseMore" : "button_LogDoseLess")
    }

    // MARK: When and which

    private var when: some View {
        AdaptiveRow {
            VStack(alignment: .leading, spacing: 2) {
                Text(NSLocalizedString("When", comment: "Dose details row: the day and time of the dose"))
                    .font(LoopDesign.Typeface.body)
                    .foregroundStyle(P.ink)
                Text(whenInWords)
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
            }
            Spacer(minLength: LoopDesign.Space.s2)
            DatePicker(NSLocalizedString("Date", comment: "Date picker label"), selection: $viewModel.selectedDoseDate,
                       in: ManualEntryDoseViewModel.doseDateRange, displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
                .disabled(isSaving)
        }
    }

    private var whenInWords: String {
        let away = viewModel.selectedDoseDate.timeIntervalSinceNow
        guard abs(away) >= 60 else { return NSLocalizedString("Now", comment: "On the screen for logging insulin: the dose was taken just now") }
        return away < 0
            ? String(format: NSLocalizedString("%1$@ ago", comment: "Insulin screen: how long ago a bolus was given. (1: duration, e.g. 2h 5m)"), LoopFormat.duration(-away))
            : String(format: NSLocalizedString("In %1$@", comment: "On the screen for logging insulin: the dose is for later. (1: duration, e.g. 2h 5m)"), LoopFormat.duration(away))
    }

    private var insulinType: some View {
        AdaptiveRow {
            Text(NSLocalizedString("Insulin Type", comment: "Insulin type label"))
                .font(LoopDesign.Typeface.body)
                .foregroundStyle(P.ink)
            Spacer(minLength: LoopDesign.Space.s2)
            Picker(NSLocalizedString("Insulin Type", comment: "Insulin type label"), selection: $viewModel.selectedInsulinType) {
                ForEach(viewModel.insulinTypePickerOptions, id: \.self) { Text($0.brandName).tag($0) }
            }
            .labelsHidden()
            .tint(P.ink)
            .disabled(isSaving)
        }
        .frame(minHeight: 44)
    }

    // MARK: Effect

    /// What Loop will make of the dose. The same prediction Loop's other log screen charts, in words.
    private var effect: some View {
        // What is worked out for an earlier amount, time or type isn't shown for this one.
        let isCurrent = viewModel.predictedDose?.isFor(units: units, date: viewModel.selectedDoseDate, insulinType: viewModel.selectedInsulinType) == true
        return LoopCard {
            VStack(alignment: .leading, spacing: 2) {
                if let low {
                    Label(String(format: NSLocalizedString("Low around %1$@", comment: "On the bolus screen when glucose is predicted to drop below the glucose safety limit. (1: time it does)"), LoopFormat.time(low.date)), systemImage: "exclamationmark.triangle.fill")
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.statusCritical)
                    Text(String(format: NSLocalizedString("Below your %1$@ %2$@ safety limit", comment: "Under 'Low now' on the bolus screen. (1: glucose safety limit; 2: glucose unit)"), unit.format(low.limit), unit.unitName))
                        .foregroundStyle(P.ink)
                } else if let last = prediction.last {
                    Text(String(format: NSLocalizedString("Heading for %1$@ %2$@", comment: "Title on the bolus screen: where Loop predicts glucose will end up. (1: predicted glucose; 2: glucose unit)"), unit.formatPrediction(last.mgdl), unit.unitName))
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                }
                if let dose = viewModel.predictedDose, dose.date > Date() {
                    Text(String(format: NSLocalizedString("Loop will count it from %1$@.", comment: "On the screen for logging insulin: the dose is for later. (1: time)"), LoopFormat.time(dose.date)))
                        .foregroundStyle(P.inkMuted)
                } else if let dose = viewModel.predictedDose {
                    Text(String(format: NSLocalizedString("Loop will count %1$@ of this as still working.", comment: "On the screen for logging insulin: how much of the dose is still active. (1: amount of insulin, e.g. 1.42 U)"), LoopFormat.doseUnits(dose.stillActive(at: Date()))))
                        .foregroundStyle(P.inkMuted)
                }
            }
            .font(LoopDesign.Typeface.subhead)
            .fixedSize(horizontal: false, vertical: true)
            .opacity(isCurrent ? 1 : 0)
            .overlay(alignment: .leading) { if !isCurrent { ProgressView() } }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHidden(!isCurrent)
    }

    /// Nothing is predicted from an old reading.
    private var prediction: [GlucosePoint] {
        guard let latest = viewModel.glucoseValues.last, -latest.startDate.timeIntervalSinceNow <= LoopCoreConstants.inputDataRecencyInterval else { return [] }
        return viewModel.predictedGlucoseValues.filter { $0.startDate > Date() }
            .map { GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) }
    }

    private var low: (date: Date, limit: Double)? {
        guard let limit = viewModel.suspendThreshold?.doubleValue(for: .milligramsPerDeciliter) else { return nil }
        return prediction.first { $0.mgdl < limit }.map { ($0.date, limit) }
    }

    // MARK: Commit

    private var commit: some View {
        VStack(spacing: LoopDesign.Space.s2) {
            Text(NSLocalizedString("Your pump won't give this dose.", comment: "Over the button that logs insulin taken outside Loop"))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
                .multilineTextAlignment(.center)
            Button {
                if units > 0 { save() } else { amountFocused = true }
            } label: {
                Text(units > 0
                     ? String(format: NSLocalizedString("Log %1$@", comment: "Button that logs insulin taken outside Loop. It gives no insulin. (1: amount of insulin, e.g. 2 U)"), label(units))
                     : NSLocalizedString("Enter an amount", comment: "Button on the bolus screen that opens the number pad while no amount is entered"))
            }
            .buttonStyle(.loopAction(units > 0 ? .primary : .quiet))
            .disabled(isSaving || isUnreadable)
            .accessibilityIdentifier("button_LogDose")
        }
        .padding(.horizontal, LoopDesign.Space.s4)
        .padding(.top, LoopDesign.Space.s3)
        .padding(.bottom, LoopDesign.Space.s1)
        .background { P.surface.ignoresSafeArea(edges: .bottom) }
    }

    private func save() {
        amountFocused = false
        isSaving = true
        Task {
            do {
                try await viewModel.saveManualDose()
                dismiss()
            } catch {
                isSaving = false
            }
        }
    }
}
