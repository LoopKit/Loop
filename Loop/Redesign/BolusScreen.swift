//
//  BolusScreen.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Charts
import LoopAlgorithm
import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

/// Giving a bolus in the redesign. It drives the same BolusEntryViewModel as BolusEntryView, so the recommendation,
/// the checks before delivery and the order things are saved in are unchanged; only the layout is new.
///
/// The screen reads from top to bottom as what happens, how much, do it. The chart draws two futures, with this bolus
/// and without it, and fills the gap between them: that gap is the insulin, so a bigger bolus visibly opens it.
/// The amount and the button stay together at the bottom, so the chart is still in view while the amount changes.
struct BolusScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dismissAction) private var dismiss
    @Environment(\.appName) private var appName
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ObservedObject var viewModel: BolusEntryViewModel

    @State private var amount = BolusAmount()
    @State private var hasLoaded = false
    @FocusState private var amountFocused: Bool
    @FocusState private var fingerstickFocused: Bool

    /// What one tap of − or + changes. Finer amounts can be typed.
    private static let step = 0.1

    /// The system separator disappears on a card in a dark sheet.
    fileprivate static let hairline = P.inkMuted.opacity(0.3)

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }
    private var typing: Bool { amountFocused || fingerstickFocused }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                if let override = viewModel.scheduleOverride ?? viewModel.preMealOverride {
                    ActivePresetRow(override: override)
                }
                if let notice {
                    noticeView(notice)
                }
                // Before the view model is listening, a reading typed here would be lost.
                if viewModel.isManualGlucoseEntryEnabled, hasLoaded {
                    LoopCard {
                        ManualGlucoseEntryRow(quantity: $viewModel.manualGlucoseQuantity, isFocused: $fingerstickFocused)
                    }
                }
                if typeSize.isAccessibilitySize {
                    // At these sizes the amount would fall off the first screen, so it comes before the chart.
                    if let outcome { outcomeSummary(outcome) }
                    dock
                }
                outcomeCard
            }
            .padding(.horizontal, LoopDesign.Space.s4)
            .padding(.top, LoopDesign.Space.s2)
            .padding(.bottom, LoopDesign.Space.s6)
            .contentShape(Rectangle())
            .onTapGesture(perform: endEditing)
        }
        .scrollDismissesKeyboard(.immediately)
        .inputForm(isInteractiveDismissDisabled: viewModel.enacting)
        .background(P.surface)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Pinned, unless text is so large that it would cover the chart for good.
            if !typeSize.isAccessibilitySize {
                dock
                    .padding(.horizontal, LoopDesign.Space.s4)
                    .padding(.top, LoopDesign.Space.s3)
                    .padding(.bottom, LoopDesign.Space.s1)
                    .background {
                        P.surface
                            .overlay(alignment: .top) { Rectangle().fill(P.separator.opacity(0.35)).frame(height: 0.5) }
                            .ignoresSafeArea(edges: .bottom)
                    }
            }
        }
        .navigationBarTitle(title, displayMode: .inline)
        .supportedInterfaceOrientations(.portrait)
        .alert(item: $viewModel.activeAlert) {
            BolusEntryView.alert(for: $0, viewModel: viewModel, displayGlucosePreference: displayGlucosePreference)
        }
        .onReceive(viewModel.$recommendedBolus, perform: recommendationUpdated)
        .onReceive(viewModel.$manualGlucoseQuantity.dropFirst()) { _ in
            // The view model has just zeroed the bolus, so the amount on screen goes with it.
            change { $0.readingChanged() }
        }
        .onChange(of: viewModel.enacting) { _, enacting in
            // A recommendation that arrived while the bolus was being confirmed was held back. It wasn't given, so apply it now.
            guard !enacting, viewModel.isRecommendationCurrent, amount.isOutOfDate(with: viewModel.recommendedBolusAmount) else { return }
            recommendationUpdated(viewModel.recommendedBolus)
            if viewModel.activeAlert == nil { viewModel.activeAlert = .recommendationChanged }
        }
        .onChange(of: outcome?.low?.date) { _, low in
            guard low != nil, let warning = lowFromThisBolus else { return }
            AccessibilityNotification.Announcement(Self.lowTitle(warning)).post()
        }
        .onDisappear(perform: endEditing)
        .task {
            viewModel.comparesPredictionWithoutBolus = true
            await viewModel.generateRecommendationAndStartObserving()
            hasLoaded = true
        }
    }

    private var title: Text {
        if viewModel.carbEntryChange == nil {
            return Text("Bolus", comment: "Title for bolus entry screen")
        }
        return Text("Meal bolus", comment: "Title of the redesigned bolus screen when carbs are being added with it")
    }

    private func endEditing() {
        amountFocused = false
        fingerstickFocused = false
    }

    // MARK: Amount

    /// Every change goes through here, so the amount on screen and the one that would be given can't part.
    private func change(_ update: (inout BolusAmount) -> Void) {
        update(&amount)
        viewModel.updateEnteredBolus(amount.text)
    }

    private func recommendationUpdated(_ recommendation: LoopQuantity?) {
        // While a bolus is being confirmed, the amount shown stays the one being given.
        guard !viewModel.enacting else { return }
        let hadCleared = amount.wasCleared
        change { $0.recommendationUpdated(recommendation?.doubleValue(for: .internationalUnit), format: viewModel.formatBolusAmount) }
        if amount.wasCleared && !hadCleared {
            // Digits still being typed would otherwise start a new amount: the 5 of 1.5 would become 5.
            amountFocused = false
            AccessibilityNotification.Announcement(NSLocalizedString("Recommendation changed. Amount cleared.", comment: "Under the amount on the bolus screen when an update from Loop has cleared the amount the person had entered")).post()
        }
    }

    private func useRecommendation() {
        endEditing()
        change { $0.follow(viewModel.recommendedBolusAmount, format: viewModel.formatBolusAmount) }
    }

    private func nextStep(up: Bool) -> Double {
        BolusAmount.step(from: viewModel.enteredBolusAmount, up: up, by: Self.step, maximum: maximum)
    }

    private func nudge(up: Bool) {
        let units = nextStep(up: up)
        change { $0.edit(units > 0 ? viewModel.formatBolusAmount(units) : "") }
    }

    /// Text such as "4..4" that isn't an amount, which the view model takes as no bolus.
    private var isUnreadable: Bool {
        viewModel.enteredBolusAmount == 0 && amount.text.contains { ("1"..."9").contains($0) }
    }

    private var maximum: Double? { viewModel.maximumBolus?.doubleValue(for: .internationalUnit) }
    private var isOverMaximum: Bool { maximum.map { viewModel.enteredBolusAmount > $0 } ?? false }

    /// What the pump will be asked for, which is the typed amount rounded to what it can deliver.
    private var deliverable: Double {
        let rounded = viewModel.deliverableBolusAmount
        return rounded > 0 ? rounded : viewModel.enteredBolusAmount
    }

    private func units(_ amount: Double) -> String {
        String(format: NSLocalizedString("%1$@ U", comment: "Format string for an amount of insulin in units. (1: amount)"), viewModel.formatBolusAmount(amount))
    }

    private var dock: some View {
        VStack(spacing: LoopDesign.Space.s3) {
            VStack(spacing: LoopDesign.Space.s1) {
                amountRow
                recommendationLine
            }
            actionButton
        }
    }

    /// Five characters have to fit between the buttons on the narrowest phones too.
    private static let amountFont: UIFont = {
        let size: CGFloat = UIScreen.main.bounds.width < 360 ? 40 : 56
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
        return UIFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size)
    }()

    private var amountRow: some View {
        HStack(spacing: LoopDesign.Space.s2) {
            nudgeButton(up: false)
                .opacity(amountFocused ? 0 : 1)
            Spacer(minLength: 0)
            amountField
            Spacer(minLength: 0)
            if amountFocused {
                Button(action: endEditing) {
                    Text(NSLocalizedString("Done", comment: "Button that puts the number pad away on the bolus screen"))
                        .font(LoopDesign.Typeface.subhead.weight(.semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, LoopDesign.Space.s2)
                        .frame(width: 64, height: 44)
                        .background(P.surfaceRaised, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("button_KeyboardDone")
            } else {
                nudgeButton(up: true)
            }
        }
    }

    /// Typed on the iPhone's number pad. A hidden copy of the text sizes the field, so the unit sits right after it.
    private var amountField: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s1) {
            Text(amount.text.isEmpty ? "0" : amount.text)
                .font(Font(Self.amountFont))
                .padding(.trailing, 4)
                .hidden()
                .overlay(alignment: .leading) {
                    LengthLimitedTextField("0", text: Binding(get: { amount.text }, set: { text in change { $0.edit(text) } }), maxLength: 5)
                        .textFieldStyle(.plain)
                        .font(Font(Self.amountFont))
                        .foregroundStyle(isOverMaximum || isUnreadable ? P.criticalInk : P.insulinHero)
                        .keyboardType(.decimalPad)
                        .inputField(focus: $amountFocused)
                        .disabled(viewModel.enacting || !hasLoaded)
                        .frame(minWidth: 40)
                        .accessibilityLabel(Text("Bolus", comment: "Label for bolus entry row on bolus screen"))
                        .accessibilityValue(units(viewModel.enteredBolusAmount))
                        .accessibilityHint(NSLocalizedString("Clears the amount so you can type another", comment: "VoiceOver hint for the amount on the bolus screen"))
                        .accessibilityIdentifier("textField_Bolus")
                }
            Text(NSLocalizedString("U", comment: "Abbreviation for insulin units, after the amount on the bolus screen"))
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .foregroundStyle(P.inkMuted)
                .accessibilityHidden(true)
        }
        .onChange(of: amountFocused) { _, focused in
            // Typing starts from nothing, so digits are never added to an amount that was already there.
            if focused { change { $0.edit("") } }
        }
    }

    private func nudgeButton(up: Bool) -> some View {
        let enabled = hasLoaded && !viewModel.enacting && !amountFocused
            && (up ? viewModel.enteredBolusAmount < (maximum ?? 0) : viewModel.enteredBolusAmount > 0)
        return Button { nudge(up: up) } label: {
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
                                   units(nextStep(up: up))))
        .accessibilityValue(units(viewModel.enteredBolusAmount))
        .accessibilityIdentifier(up ? "button_BolusMore" : "button_BolusLess")
    }

    /// The amount against Loop's recommendation, in words, with the way back to it. A predicted low is said here as well
    /// as over the chart, because this is where the amount is changed and given.
    private var recommendationLine: some View {
        FlowRowCentred(spacing: LoopDesign.Space.s3) {
            Group {
                if let low = lowFromThisBolus {
                    Label(Self.lowTitle(low), systemImage: "exclamationmark.triangle.fill")
                        .fontWeight(.semibold)
                } else {
                    Text(recommendationText)
                        .fontWeight(isAboveRecommendation ? .semibold : .regular)
                }
            }
            .foregroundStyle(isOverMaximum || isUnreadable || lowFromThisBolus != nil ? P.criticalInk : isAboveRecommendation ? P.ink : P.inkMuted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("staticText_RecommendedBolus")
            if canUseRecommendation {
                Button(action: useRecommendation) {
                    Text(useRecommendationTitle)
                        .fontWeight(.semibold)
                        .foregroundStyle(P.accentInk)
                        .padding(.horizontal, LoopDesign.Space.s4)
                        .frame(minHeight: 44)
                        .background(P.surfaceRaised, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("button_UseRecommendation")
            }
        }
        .font(LoopDesign.Typeface.subhead)
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private var isAboveRecommendation: Bool {
        guard hasLoaded, let recommended else { return false }
        return viewModel.enteredBolusAmount > recommended && !matchesRecommendation
    }

    /// Only when the amount on screen is the one the prediction is for.
    private var lowFromThisBolus: BolusOutcome.Low? {
        guard !isOverMaximum, viewModel.enteredBolusAmount > 0, !outcomeIsCatchingUp else { return nil }
        return outcome?.low
    }

    private static func lowTitle(_ low: BolusOutcome.Low) -> String {
        low.isNow
            ? NSLocalizedString("Low now", comment: "On the bolus screen when glucose is already below the glucose safety limit")
            : String(format: NSLocalizedString("Low around %1$@", comment: "On the bolus screen when glucose is predicted to drop below the glucose safety limit. (1: time it does)"), LoopFormat.time(low.date))
    }

    /// Nothing while Loop works one out for a new reading, so the one for the reading before can't be used.
    private var recommended: Double? { viewModel.isRecommendationCurrent ? viewModel.recommendedBolusAmount : nil }

    private var matchesRecommendation: Bool {
        guard let recommended else { return false }
        return viewModel.formatBolusAmount(recommended) == viewModel.formatBolusAmount(viewModel.enteredBolusAmount)
    }

    private var canUseRecommendation: Bool {
        hasLoaded && !viewModel.enacting && recommended != nil && !matchesRecommendation
    }

    private var useRecommendationTitle: String {
        guard let recommended, recommended > 0 else {
            return NSLocalizedString("Clear", comment: "Button on the bolus screen that clears the amount when Loop recommends no bolus")
        }
        return String(format: NSLocalizedString("Use %1$@", comment: "Button on the bolus screen that sets the amount to Loop's recommendation. (1: amount of insulin, e.g. 4.4 U)"), units(recommended))
    }

    private var recommendationText: String {
        if isOverMaximum, let maximum {
            return String(format: NSLocalizedString("Over your %1$@ maximum", comment: "Under the amount on the bolus screen when it is above the maximum bolus setting. (1: maximum bolus, e.g. 10 U)"), units(maximum))
        }
        if isUnreadable {
            return NSLocalizedString("That isn't an amount", comment: "Under the amount on the bolus screen when what was typed isn't a number, e.g. 4..4")
        }
        guard hasLoaded, viewModel.isRecommendationCurrent else {
            return NSLocalizedString("Working out a recommendation…", comment: "Under the amount on the bolus screen while Loop calculates")
        }
        guard let recommended else {
            return NSLocalizedString("No recommendation right now", comment: "Under the amount on the bolus screen when Loop can't recommend a bolus")
        }
        if amount.wasCleared {
            guard recommended > 0 else {
                return NSLocalizedString("Amount cleared. Loop now recommends no bolus.", comment: "Under the amount on the bolus screen when an update from Loop has cleared the amount the person had entered, and the recommended bolus is now zero")
            }
            return NSLocalizedString("Recommendation changed. Amount cleared.", comment: "Under the amount on the bolus screen when an update from Loop has cleared the amount the person had entered")
        }
        guard recommended > 0 else {
            return NSLocalizedString("Loop recommends no bolus", comment: "Under the amount on the bolus screen when the recommended bolus is zero")
        }
        if matchesRecommendation {
            return NSLocalizedString("Loop's recommendation", comment: "Under the amount on the bolus screen when it is the amount Loop recommends")
        }
        guard viewModel.enteredBolusAmount > 0 else {
            return String(format: NSLocalizedString("Loop recommends %1$@", comment: "Under the amount on the bolus screen when nothing is entered. (1: recommended amount of insulin, e.g. 4.4 U)"), units(recommended))
        }
        return isAboveRecommendation
            ? NSLocalizedString("More than Loop recommends", comment: "Under the amount on the bolus screen")
            : NSLocalizedString("Less than Loop recommends", comment: "Under the amount on the bolus screen")
    }

    // MARK: Action

    private var actionButton: some View {
        // Saving without the bolus Loop recommends mustn't look like the usual next tap.
        let skipsRecommendation = viewModel.actionButtonAction == .saveWithoutBolusing && (!viewModel.isRecommendationCurrent || (recommended ?? 0) > 0)
        let prominent = viewModel.primaryButton == .actionButton && viewModel.actionButtonAction != .enterBolus && !isOverMaximum && !skipsRecommendation
        let disabled = viewModel.enacting || isOverMaximum || isUnreadable || !hasLoaded
        return Button {
            if viewModel.actionButtonAction == .enterBolus {
                amountFocused = true
            } else {
                endEditing()
                Task {
                    if await viewModel.didPressActionButton() {
                        dismiss()
                    }
                }
            }
        } label: {
            HStack(spacing: LoopDesign.Space.s2) {
                if viewModel.enacting {
                    ProgressView().tint(P.onFill)
                }
                Text(actionTitle)
                    .multilineTextAlignment(.center)
                    .contentTransition(.numericText())
            }
            .font(LoopDesign.Typeface.headline)
            .foregroundStyle(prominent && hasLoaded ? P.onFill : P.ink)
            .padding(.horizontal, LoopDesign.Space.s3)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(prominent && hasLoaded ? actionFill : P.surfaceSunken, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.button, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: LoopDesign.Radius.button, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(isOverMaximum || isUnreadable || !hasLoaded ? 0.5 : 1)
        .accessibilityIdentifier("button_bolusAction")
    }

    /// Insulin's colour only ever means the tap gives insulin; saving carbs or a reading takes theirs.
    private var actionFill: Color {
        guard viewModel.actionButtonAction == .saveWithoutBolusing else { return P.insulin }
        return viewModel.carbEntryChange == nil ? P.glucose : P.carbs
    }

    /// Says exactly what the tap does, with the amounts.
    private var actionTitle: String {
        let carbs = viewModel.carbEntryChange.map { LoopFormat.enteredGrams($0.quantity.doubleValue(for: .gram)) }
        switch viewModel.actionButtonAction {
        case .deliver:
            return String(format: NSLocalizedString("Deliver %1$@", comment: "Button on the bolus screen. (1: amount of insulin, e.g. 4.4 U)"), units(deliverable))
        case .saveAndDeliver:
            if let carbs {
                return String(format: NSLocalizedString("Save %1$@ and deliver %2$@", comment: "Button on the bolus screen that saves the carbs and gives the bolus. (1: carbs, e.g. 35 g; 2: amount of insulin, e.g. 4.4 U)"), carbs, units(deliverable))
            }
            return String(format: NSLocalizedString("Save reading and deliver %1$@", comment: "Button on the bolus screen that saves a fingerstick reading and gives the bolus. (1: amount of insulin, e.g. 4.4 U)"), units(deliverable))
        case .saveWithoutBolusing:
            if let carbs {
                return String(format: NSLocalizedString("Save %1$@ without a bolus", comment: "Button on the bolus screen that saves the carbs and gives no insulin. (1: carbs, e.g. 35 g)"), carbs)
            }
            return NSLocalizedString("Save reading without a bolus", comment: "Button on the bolus screen that saves a fingerstick reading and gives no insulin")
        case .enterBolus:
            return NSLocalizedString("Enter an amount", comment: "Button on the bolus screen that opens the number pad while no amount is entered")
        }
    }

    // MARK: Outcome

    private var outcome: BolusOutcome? {
        // Loop predicts from the last reading however old it is, which is no basis for saying where glucose is heading.
        guard !viewModel.isGlucoseDataStale || viewModel.manualGlucoseSample != nil else { return nil }
        return viewModel.bolusComparison.flatMap { BolusOutcome($0, readings: viewModel.glucoseValues, safetyLimit: viewModel.glucoseSafetyLimit) }
    }

    /// The prediction on screen is for an earlier amount while a new one is worked out.
    private var outcomeIsCatchingUp: Bool {
        guard let comparison = viewModel.bolusComparison else { return false }
        return abs(comparison.units - viewModel.deliverableBolusAmount) > 0.0001
    }

    /// The chart takes the height the rest of the screen leaves it, and gives some up to the number pad.
    private var chartHeight: CGFloat {
        guard typing else { return min(max(UIScreen.main.bounds.height - 570, 200), 340) }
        return viewModel.isManualGlucoseEntryEnabled ? 100 : 150
    }

    private var outcomeCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let outcome {
                    VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
                        if !typeSize.isAccessibilitySize {
                            outcomeSummary(outcome)
                        }
                        BolusOutcomeChart(outcome: outcome, unit: unit, targetBands: targetBands(in: outcome.window),
                                          withBolusLabel: units(outcome.units), lowLabel: outcome.low.map(Self.lowTitle), height: chartHeight)
                            .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: outcome.units)
                    }
                } else {
                    ChartPlaceholder(message: hasLoaded && viewModel.isGlucoseDataStale
                                     ? NSLocalizedString("Without a recent reading, Loop can't say where your glucose is heading", comment: "In place of the chart on the bolus screen when there is no recent glucose")
                                     : hasLoaded
                                     ? NSLocalizedString("Loop can't predict your glucose right now", comment: "In place of the chart on the bolus screen when there is no prediction")
                                     : NSLocalizedString("Working out your prediction…", comment: "In place of the chart on the bolus screen while Loop calculates"),
                                     height: hasLoaded ? 100 : chartHeight)
                }
            }
            .padding(LoopDesign.Space.s4)

            // What the recommendation leaves out or allows for is said while an amount is typed too.
            if !FeatureFlags.usePositiveMomentumAndRCForManualBoluses {
                forecastInfo
            }
            if let presetText {
                Text(presetText)
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .bottom], LoopDesign.Space.s4)
            }
            // The number pad would cut these off, so they make way for it.
            if !typing {
                Rectangle().fill(Self.hairline).frame(height: 0.5)
                inputs
            }
        }
        .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func outcomeSummary(_ outcome: BolusOutcome) -> some View {
        let given = outcome.units > 0
            ? String(format: NSLocalizedString("with %1$@", comment: "Part of the prediction on the bolus screen: the bolus it is for. (1: amount of insulin, e.g. 4.4 U)"), units(outcome.units))
            : NSLocalizedString("with no bolus", comment: "Part of the prediction on the bolus screen: no bolus is entered")
        return VStack(alignment: .leading, spacing: 2) {
            if let low = outcome.low {
                Label(Self.lowTitle(low), systemImage: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(P.criticalInk)
                Text(lowReason(low, in: outcome))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.ink)
            } else {
                Text(String(format: NSLocalizedString("Heading for %1$@ %2$@", comment: "Title on the bolus screen: where Loop predicts glucose will end up. (1: predicted glucose; 2: glucose unit)"),
                            unit.formatPrediction(outcome.withBolus.last?.mgdl ?? 0), unit.unitName))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(P.ink)
                Text(String(format: NSLocalizedString("By %1$@ %2$@", comment: "Under where glucose is heading on the bolus screen. (1: time; 2: 'with 4.4 U' or 'with no bolus')"),
                            LoopFormat.time(outcome.window.end), given))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .opacity(outcomeIsCatchingUp ? 0.5 : 1)
        .accessibilityElement(children: .combine)
    }

    private func lowReason(_ low: BolusOutcome.Low, in outcome: BolusOutcome) -> String {
        let limit = unit.format(low.limit)
        if low.isNow {
            return String(format: NSLocalizedString("Below your %1$@ %2$@ safety limit", comment: "Under 'Low now' on the bolus screen. (1: glucose safety limit; 2: glucose unit)"), limit, unit.unitName)
        }
        if outcome.isLowWithoutBolus {
            return String(format: NSLocalizedString("Below your %1$@ %2$@ safety limit, even with no bolus", comment: "Under a predicted low on the bolus screen that happens with or without insulin. (1: glucose safety limit; 2: glucose unit)"), limit, unit.unitName)
        }
        return String(format: NSLocalizedString("%1$@ takes you below your %2$@ %3$@ safety limit", comment: "Under a predicted low on the bolus screen. (1: amount of insulin, e.g. 9 U; 2: glucose safety limit; 3: glucose unit)"), units(outcome.units), limit, unit.unitName)
    }

    private var forecastInfo: some View {
        Button { viewModel.activeAlert = .forecastInfo } label: {
            HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s2) {
                Text("Forecasted blood glucose may still be higher than target range.")
                    .foregroundStyle(P.inkMuted)
                    .multilineTextAlignment(.leading)
                Image(systemName: "info.circle")
                    .foregroundStyle(P.accentInk)
            }
            .font(LoopDesign.Typeface.footnote)
            .padding([.horizontal, .bottom], LoopDesign.Space.s4)
        }
        .buttonStyle(.plain)
    }

    /// What the recommendation already takes into account.
    private var inputs: some View {
        AdaptiveRow(spacing: 0) {
            if viewModel.carbEntryChange != nil {
                input(NSLocalizedString("This meal", comment: "Label of the carbs being added, under the chart on the bolus screen"),
                      value: viewModel.carbEntryChange.map(meal) ?? "–", color: P.carbsInk, detail: viewModel.carbEntryChange.map(mealTime))
            } else {
                input(NSLocalizedString("Glucose", comment: "Label of the latest reading, under the chart on the bolus screen"),
                      value: viewModel.glucoseValues.last.map { unit.format($0.quantity.doubleValue(for: .milligramsPerDeciliter)) } ?? "–", color: P.ink,
                      detail: viewModel.glucoseValues.last.map { LoopFormat.time($0.startDate) })
            }
            inputDivider
            input(NSLocalizedString("IOB", comment: "Abbreviation for insulin on board; label of a tile on the Now screen"),
                  value: viewModel.activeInsulin.map { LoopFormat.doseUnits($0.doubleValue(for: .internationalUnit)) } ?? "–", color: P.insulinInk)
            inputDivider
            input(NSLocalizedString("COB", comment: "Abbreviation for carbs on board; label of a tile on the Now screen"),
                  value: viewModel.activeCarbs.map { LoopFormat.grams($0.doubleValue(for: .gram)) } ?? "–", color: P.carbsInk)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func meal(_ change: CarbEntryChange) -> String {
        let amount = LoopFormat.enteredGrams(change.quantity.doubleValue(for: .gram))
        guard let emoji = change.foodType ?? viewModel.selectedCarbAbsorptionTimeEmoji else { return amount }
        return String(format: NSLocalizedString("%1$@ %2$@", comment: "Format string combining carb entry quantity and absorption time emoji"), amount, emoji)
    }

    private func mealTime(_ change: CarbEntryChange) -> String {
        let eaten = LoopFormat.time(change.startDate)
        guard let absorption = change.absorptionTime else { return eaten }
        return String(format: NSLocalizedString("%1$@, over %2$@", comment: "When the meal on the bolus screen was eaten and how long it takes to absorb. (1: time; 2: duration, e.g. 3h)"), eaten, LoopFormat.duration(absorption))
    }

    private var inputDivider: some View {
        Rectangle().fill(Self.hairline).frame(width: 0.5).padding(.vertical, LoopDesign.Space.s3)
    }

    private func input(_ label: String, value: String, color: Color, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
            Text(value)
                .font(LoopDesign.Typeface.statValueSmall)
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let detail {
                Text(detail)
                    .font(LoopDesign.Typeface.caption)
                    .foregroundStyle(P.inkMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, LoopDesign.Space.s4)
        .padding(.vertical, LoopDesign.Space.s3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private var presetText: String? {
        guard (viewModel.scheduleOverride ?? viewModel.preMealOverride) != nil,
              let effect = viewModel.presetEffectedRecommendation, effect.showPredictionDifference,
              effect.recommendedAmount == recommended else { return nil }
        return String(format: NSLocalizedString("Your preset changes the recommendation from %1$@ to %2$@.", comment: "Under the chart on the bolus screen while a preset is on. (1: recommended bolus without the preset; 2: with it)"),
                      units(effect.originalAmount), units(effect.recommendedAmount))
    }

    /// A pre-meal preset ends when carbs are saved, so for a meal it has no say in what comes after.
    private func activeInterval(of override: TemporaryScheduleOverride) -> DateInterval {
        let interval = override.activeInterval
        guard viewModel.carbEntryChange != nil, override.context == .preMeal else { return interval }
        let end = min(interval.end, max(Date(), interval.start))
        return DateInterval(start: interval.start, end: end)
    }

    /// The schedule's targets, with an active preset's target over the time it applies.
    private func targetBands(in window: DateInterval) -> [TargetBand] {
        guard let schedule = viewModel.targetGlucoseSchedule else { return [] }
        func range(_ value: ClosedRange<LoopQuantity>) -> ClosedRange<Double> {
            value.lowerBound.doubleValue(for: .milligramsPerDeciliter)...value.upperBound.doubleValue(for: .milligramsPerDeciliter)
        }
        let scheduled = schedule.quantityBetween(start: window.start, end: window.end).map {
            TargetBand(start: max($0.startDate, window.start), end: min($0.endDate, window.end), range: range($0.value))
        }
        guard let override = viewModel.preMealOverride ?? viewModel.scheduleOverride,
              let target = override.settings.targetRange,
              let active = activeInterval(of: override).intersection(with: window), active.duration > 0 else {
            return scheduled.filter { $0.end > $0.start }
        }
        let outside = scheduled.flatMap { band in
            [TargetBand(start: band.start, end: min(band.end, active.start), range: band.range),
             TargetBand(start: max(band.start, active.end), end: band.end, range: band.range)]
        }
        return (outside + [TargetBand(start: active.start, end: active.end, range: range(target))]).filter { $0.end > $0.start }
    }

    // MARK: Notices

    /// The view model's notice, unless the chart's heading already says it: that Loop recommends nothing because of a low.
    private var notice: BolusEntryViewModel.Notice? {
        guard viewModel.isNoticeVisible, let notice = viewModel.activeNotice else { return nil }
        if case .predictedGlucoseBelowSuspendThreshold = notice, outcome?.low != nil { return nil }
        return notice
    }

    private func noticeView(_ notice: BolusEntryViewModel.Notice) -> some View {
        let (title, message, critical) = noticeContent(notice)
        let tint = critical ? P.statusCritical : P.statusWarning
        return VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s3) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(critical ? P.criticalInk : P.statusWarning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(LoopDesign.Typeface.headline)
                    Text(message).font(LoopDesign.Typeface.subhead)
                }
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
            }
            if viewModel.isManualGlucosePromptVisible {
                Button { viewModel.isManualGlucoseEntryEnabled = true } label: {
                    Text("Enter Fingerstick Glucose", comment: "Button text prompting manual glucose entry on bolus screen")
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("button_EnterFingerstickGlucose")
            }
        }
        .padding(LoopDesign.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous).strokeBorder(tint.opacity(0.45), lineWidth: 1))
    }

    /// The same words as BolusEntryView's notices.
    private func noticeContent(_ notice: BolusEntryViewModel.Notice) -> (title: String, message: String, critical: Bool) {
        switch notice {
        case .predictedGlucoseBelowSuspendThreshold(let suspendThreshold):
            return (NSLocalizedString("No Bolus Recommended", comment: "Title for bolus screen notice when no bolus is recommended"),
                    String(format: NSLocalizedString("Your glucose is below or predicted to go below your glucose safety limit, %@.", comment: "Caption for bolus screen notice when no bolus is recommended due to prediction dropping below glucose safety limit"), displayGlucosePreference.format(suspendThreshold)),
                    false)
        case .staleGlucoseData:
            return (NSLocalizedString("No Recent Glucose Data", comment: "Title for bolus screen notice when glucose data is missing or stale"),
                    NSLocalizedString("Enter a blood glucose from a meter for a recommended bolus amount.", comment: "Caption for bolus screen notice when glucose data is missing or stale"),
                    false)
        case .futureGlucoseData:
            return (NSLocalizedString("Invalid Future Glucose", comment: "Title for bolus screen notice when glucose data is in the future"),
                    NSLocalizedString("Check your device time and/or remove any invalid data from Apple Health.", comment: "Caption for bolus screen notice when glucose data is in the future"),
                    false)
        case .stalePumpData:
            return (NSLocalizedString("No Recent Pump Data", comment: "Title for bolus screen notice when pump data is missing or stale"),
                    String(format: NSLocalizedString("Your pump data is stale. %1$@ cannot recommend a bolus amount.", comment: "Caption for bolus screen notice when pump data is missing or stale"), appName),
                    true)
        case .predictedGlucoseInRange, .glucoseBelowTarget:
            return (NSLocalizedString("No Bolus Recommended", comment: "Title for bolus screen notice when no bolus is recommended"),
                    NSLocalizedString("Based on your predicted glucose, no bolus is recommended.", comment: "Caption for bolus screen notice when no bolus is recommended for the predicted glucose"),
                    false)
        }
    }
}

// MARK: - Amount

/// The amount being entered, and how it gives way when Loop's recommendation changes.
///
/// As on Loop's other bolus screen, an amount nobody has touched follows the recommendation, and one changed by hand is
/// cleared when the recommendation changes, so it is never given against numbers it wasn't chosen for. An update that
/// leaves the recommendation as it was leaves the amount alone.
struct BolusAmount: Equatable {
    private(set) var text = ""
    private(set) var edited = false
    /// A new recommendation has just cleared what was entered, which the screen has to say.
    private(set) var wasCleared = false
    private var recommendation: Double?

    mutating func edit(_ text: String) {
        self.text = text
        edited = true
        wasCleared = false
    }

    mutating func follow(_ recommendation: Double?, format: (Double) -> String) {
        self.recommendation = recommendation
        edited = false
        wasCleared = false
        text = recommendation.flatMap { $0 > 0 ? format($0) : nil } ?? ""
    }

    mutating func recommendationUpdated(_ recommendation: Double?, format: (Double) -> String) {
        guard edited else { return follow(recommendation, format: format) }
        guard isOutOfDate(with: recommendation) else { return }
        self.recommendation = recommendation
        if !text.isEmpty {
            text = ""
            wasCleared = true
        }
    }

    /// A new fingerstick reading starts the amount again.
    mutating func readingChanged() {
        text = ""
    }

    func isOutOfDate(with recommendation: Double?) -> Bool {
        self.recommendation != recommendation
    }

    /// The next whole step, so 4.35 goes to 4.4 or 4.3.
    static func step(from units: Double, up: Bool, by step: Double, maximum: Double?) -> Double {
        let perUnit = (1 / step).rounded()
        let steps = units * perUnit
        let next = up ? (steps + 0.001).rounded(.down) + 1 : (steps - 0.001).rounded(.up) - 1
        return min(max(next, 0) / perUnit, maximum ?? .infinity)
    }
}

// MARK: - Outcome

/// The two futures the chart draws, in mg/dL, and the low point if this bolus leads to one.
struct BolusOutcome {
    let units: Double
    let readings: [GlucosePoint]
    let withBolus: [GlucosePoint]
    let withoutBolus: [GlucosePoint]
    let safetyLimit: Double?
    let window: DateInterval
    let now: Date

    init?(_ comparison: BolusEntryViewModel.BolusComparison, readings: [GlucoseValue], safetyLimit: LoopQuantity?, now: Date = Date()) {
        func points(_ values: [GlucoseValue]) -> [GlucosePoint] {
            values.map { GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) }
        }
        let withBolus = points(comparison.withBolus)
        guard let last = withBolus.last, last.date > now else { return nil }
        let window = DateInterval(start: now.addingTimeInterval(-3600), end: last.date)
        self.units = comparison.units
        self.now = now
        self.window = window
        self.withBolus = withBolus.filter { window.contains($0.date) }
        self.withoutBolus = points(comparison.withoutBolus).filter { window.contains($0.date) }
        self.readings = points(readings).filter { window.contains($0.date) }
        self.safetyLimit = safetyLimit?.doubleValue(for: .milligramsPerDeciliter)
    }

    struct Low {
        let date: Date
        let limit: Double
        let isNow: Bool
    }

    /// When glucose first drops below the safety limit, if this bolus, or none, leads there.
    var low: Low? {
        guard let limit = safetyLimit else { return nil }
        if let latest = readings.last, latest.mgdl < limit { return Low(date: now, limit: limit, isNow: true) }
        return withBolus.first { $0.date >= now && $0.mgdl < limit }.map { Low(date: $0.date, limit: limit, isNow: false) }
    }

    var isLowWithoutBolus: Bool {
        guard let limit = safetyLimit else { return false }
        return withoutBolus.contains { $0.date >= now && $0.mgdl < limit }
    }

    /// Predictions can run far below anything a sensor reads, even below zero. Lines stop there rather than run along the bottom.
    static let lowestDrawn = GlucoseUnitStyle.lowestReadable

    private static func drawn(_ points: [GlucosePoint]) -> [GlucosePoint] {
        guard let end = points.firstIndex(where: { $0.mgdl < lowestDrawn }) else { return points }
        return Array(points[...end])
    }

    var drawnWithBolus: [GlucosePoint] { Self.drawn(withBolus) }
    var drawnWithoutBolus: [GlucosePoint] { Self.drawn(withoutBolus) }

    struct Gap: Identifiable {
        let date: Date
        let with: Double
        let without: Double
        var id: Date { date }
    }

    /// What the bolus does, every half hour counting back from the end, leaving out where the two futures haven't parted yet.
    var gap: [Gap] {
        let without = Dictionary(drawnWithoutBolus.map { ($0.date, $0.mgdl) }, uniquingKeysWith: { first, _ in first })
        let gaps = withBolus.compactMap { point in without[point.date].map { Gap(date: point.date, with: max(point.mgdl, Self.lowestDrawn), without: $0) } }
        return stride(from: gaps.count - 1, through: 0, by: -6).map { gaps[$0] }.filter { $0.without - $0.with > 4 }
    }
}

/// Glucose with and without the bolus. The strokes between the lines are what the insulin does, and the last
/// one, with an arrowhead, is the whole of it.
struct BolusOutcomeChart: View {
    let outcome: BolusOutcome
    let unit: GlucoseUnitStyle
    let targetBands: [TargetBand]
    let withBolusLabel: String
    let lowLabel: String?
    let height: CGFloat

    @State private var selection: Date?

    private static let labelWidth: CGFloat = 62

    /// Set by the future without the bolus, so the scale holds still while the amount changes.
    private var domain: ClosedRange<Double> {
        let highest = (outcome.withoutBolus + outcome.withBolus + outcome.readings).map(\.mgdl).max() ?? 180
        return unit.dayDomain.lowerBound...unit.value(max(highest + 18, 216))
    }

    private var ticks: [Double] {
        (unit.dayTicks + [unit.isMmol ? 22 : 400]).filter { domain.contains($0) }
    }

    private func clamp(_ mgdl: Double) -> Double {
        min(max(unit.value(mgdl), domain.lowerBound), domain.upperBound)
    }

    private var hours: [Date] {
        let calendar = Calendar.current
        guard var hour = calendar.dateInterval(of: .hour, for: outcome.now)?.end else { return [] }
        var marks: [Date] = []
        while hour <= outcome.window.end {
            if hour.timeIntervalSince(outcome.now) > 40 * 60, calendar.component(.hour, from: hour) % 2 == 0 { marks.append(hour) }
            hour.addTimeInterval(3600)
        }
        return marks
    }

    var body: some View {
        Chart {
            ForEach(Array(targetBands.enumerated()), id: \.offset) { _, band in
                RectangleMark(xStart: .value("Start", band.start), xEnd: .value("End", band.end),
                              yStart: .value("Low", clamp(band.range.lowerBound)), yEnd: .value("High", clamp(band.range.upperBound)))
                    .foregroundStyle(P.targetBand)
            }
            if outcome.units > 0 {
                // Strokes at full strength rather than a tint, which turns brown on a dark card.
                ForEach(outcome.gap) { point in
                    let isLast = point.id == outcome.gap.first?.id
                    RuleMark(x: .value("Time", point.date), yStart: .value("With", clamp(point.with)), yEnd: .value("Without", clamp(point.without)))
                        .foregroundStyle(P.insulin)
                        .lineStyle(StrokeStyle(lineWidth: isLast ? 3 : 1.5))
                    if isLast {
                        PointMark(x: .value("Time", point.date), y: .value("With", clamp(point.with)))
                            .symbol {
                                Image(systemName: "arrowtriangle.down.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(P.insulin)
                                    .offset(y: -6)
                            }
                    }
                }
                ForEach(Array(outcome.drawnWithoutBolus.enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)), series: .value("Series", "without"))
                        .foregroundStyle(P.inkMuted)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [2, 3]))
                }
            }
            if let low = outcome.low {
                RuleMark(xStart: .value("Start", outcome.window.start), xEnd: .value("End", outcome.window.end), y: .value("Safety limit", clamp(low.limit)))
                    .foregroundStyle(P.statusCritical)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(Array(outcome.drawnWithBolus.enumerated()), id: \.offset) { _, point in
                LineMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)), series: .value("Series", "with"))
                    .foregroundStyle(P.glucose)
                    .lineStyle(StrokeStyle(lineWidth: 3.5, dash: [6, 3]))
            }
            ForEach(Array(outcome.readings.enumerated()), id: \.offset) { _, point in
                PointMark(x: .value("Time", point.date), y: .value("Glucose", clamp(point.mgdl)))
                    .symbolSize(18)
                    .foregroundStyle(P.glucose)
                    .annotation(position: .topLeading, spacing: 2) {
                        if point == outcome.readings.last {
                            Text(unit.format(point.mgdl))
                                .font(.system(.footnote, design: .rounded).weight(.bold).monospacedDigit())
                                .foregroundStyle(P.ink)
                        }
                    }
            }
            if let low = outcome.low, !low.isNow {
                PointMark(x: .value("Time", low.date), y: .value("Glucose", clamp(low.limit)))
                    .symbolSize(90)
                    .foregroundStyle(P.statusCritical)
            }
            RuleMark(x: .value("Now", outcome.now))
                .foregroundStyle(P.inkMuted)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            if let selection {
                RuleMark(x: .value("Selected", selection))
                    .foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: height)
        .chartXScale(domain: outcome.window.start...outcome.window.end, range: .plotDimension(startPadding: 0, endPadding: Self.labelWidth))
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: [outcome.now] + hours) { value in
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -24) {
                    if let date = value.as(Date.self) {
                        Text(date == outcome.now ? NSLocalizedString("now", comment: "Prediction chart x-axis label marking the current time") : LoopFormat.time(date))
                            .frame(width: 48)
                    }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { _ in
                AxisGridLine().foregroundStyle(BolusScreen.hairline)
                AxisValueLabel().font(LoopDesign.Typeface.caption).foregroundStyle(P.inkMuted)
            }
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let frame = proxy.plotFrame.map({ geometry[$0] }) {
                    endLabels(proxy: proxy, plot: frame)
                }
            }
            ScrubOverlay(proxy: proxy, selection: $selection, clampTo: outcome.window)
        }
        .overlay(alignment: .top) {
            if let selection {
                ScrubCallout(rows: scrubRows(at: selection)).allowsHitTesting(false)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    /// Each line is named where it ends, so there's no legend to match up.
    @ViewBuilder
    private func endLabels(proxy: ChartProxy, plot: CGRect) -> some View {
        if let with = outcome.withBolus.last, let yWith = proxy.position(forY: clamp(with.mgdl)),
           let x = proxy.position(forX: outcome.window.end) {
            let without = outcome.units > 0 ? outcome.withoutBolus.last : nil
            let yWithout = without.flatMap { proxy.position(forY: clamp($0.mgdl)) }
            // Two lines of text each, so they need this much room between them, and room above the axis.
            let separation: CGFloat = 34
            let low = min(max(yWith, yWithout == nil ? separation / 2 : separation * 1.5), plot.height - separation / 2)
            let high = yWithout.map { max(min($0, low - separation), separation / 2) }
            endLabel(value: unit.formatPrediction(with.mgdl), name: outcome.units > 0 ? withBolusLabel : nil, color: P.ink)
                .position(x: plot.minX + x + Self.labelWidth / 2 + 4, y: plot.minY + low)
            if let without, let high {
                endLabel(value: unit.formatPrediction(without.mgdl), name: NSLocalizedString("no bolus", comment: "Names the line on the bolus screen's chart that shows glucose without the bolus. Keep it short."), color: P.inkMuted)
                    .position(x: plot.minX + x + Self.labelWidth / 2 + 4, y: plot.minY + high)
            }
        }
    }

    private func endLabel(value: String, name: String?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
                .foregroundStyle(color)
            if let name {
                Text(name)
                    .font(LoopDesign.Typeface.caption)
                    .foregroundStyle(P.inkMuted)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(width: Self.labelWidth - 4, alignment: .leading)
    }

    private func nearest(_ points: [GlucosePoint], to date: Date) -> String? {
        points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= 10 * 60 ? "\(unit.formatPrediction($0.mgdl)) \(unit.unitName)" : nil }
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        guard date > outcome.now else {
            if let value = nearest(outcome.readings, to: date) { rows.append(.init(label: nil, value: value, color: P.glucoseInk)) }
            return rows
        }
        if outcome.units > 0, let value = nearest(outcome.withoutBolus, to: date) {
            rows.append(.init(label: NSLocalizedString("no bolus", comment: "Names the line on the bolus screen's chart that shows glucose without the bolus. Keep it short."), value: value, color: P.ink))
        }
        if let value = nearest(outcome.withBolus, to: date) {
            rows.append(.init(label: outcome.units > 0 ? withBolusLabel : nil, value: value, color: P.glucoseInk))
        }
        return rows
    }

    private var accessibilitySummary: String {
        [lowLabel, predictionSummary].compactMap { $0 }.joined(separator: ". ")
    }

    private var predictionSummary: String {
        guard let with = outcome.withBolus.last, let without = outcome.withoutBolus.last else { return "" }
        guard outcome.units > 0 else {
            return String(format: NSLocalizedString("Loop predicts %1$@ %2$@ by %3$@", comment: "VoiceOver summary of the prediction chart. (1: predicted glucose value; 2: glucose unit, mmol/L or mg/dL; 3: time of the prediction)"), unit.formatPrediction(with.mgdl), unit.unitName, LoopFormat.time(with.date))
        }
        return String(format: NSLocalizedString("By %1$@, Loop predicts %2$@ %3$@ with %4$@, or %5$@ with no bolus", comment: "VoiceOver summary of the bolus screen's chart. (1: time; 2: predicted glucose with the bolus; 3: glucose unit; 4: amount of insulin; 5: predicted glucose without the bolus)"),
                      LoopFormat.time(with.date), unit.formatPrediction(with.mgdl), unit.unitName, withBolusLabel, unit.formatPrediction(without.mgdl))
    }
}

/// Text and a button side by side when they fit, one above the other when they don't.
private struct FlowRowCentred<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) { content }
            VStack(spacing: 0) { content }
        }
    }
}
