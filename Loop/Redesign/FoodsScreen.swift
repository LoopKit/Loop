//
//  FoodsScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import Charts
import LoopKit
import LoopKitUI
import LoopCore
import LoopAlgorithm

private typealias P = LoopDesign.Palette

/// The foods that fill in Add carbs, each beside its carbs running down to nothing, all on one scale, so the large and the
/// small, the quick and the slow, tell themselves apart. It drives the same FavoriteFoodsViewModel as FavoriteFoodsView.
struct FoodsScreen: View {
    @Environment(\.dismissAction) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var viewModel: FavoriteFoodsViewModel
    @State private var editMode: EditMode = .inactive
    @State private var foodToDelete: StoredFavoriteFood?

    init(insightsDelegate: FavoriteFoodInsightsViewModelDelegate? = nil) {
        _viewModel = StateObject(wrappedValue: FavoriteFoodsViewModel(insightsDelegate: insightsDelegate))
    }

    var body: some View {
        NavigationStack {
            List {
                if viewModel.favoriteFoods.isEmpty {
                    Text(NSLocalizedString("Save the foods you eat often. Choosing one in Add carbs fills in its amount, food type and absorption time.", comment: "Favorite Foods list when there are none yet"))
                        .font(LoopDesign.Typeface.body)
                        .foregroundStyle(P.inkMuted)
                }
                ForEach(viewModel.favoriteFoods) { food in
                    Button { open(food) } label: { row(food) }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button { foodToDelete = food } label: {
                                Label(NSLocalizedString("Delete", comment: "Swipe action to delete a Logbook entry"), systemImage: "trash")
                            }
                            .tint(P.statusCritical)
                        }
                }
                .onMove(perform: viewModel.onFoodReorder(from:to:))
                .onDelete { offsets in foodToDelete = offsets.first.map { viewModel.favoriteFoods[$0] } }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(P.surface)
            .environment(\.editMode, $editMode)
            .safeAreaInset(edge: .bottom) {
                ActionBar {
                    Button(action: viewModel.addFoodTapped) {
                        Text("Add a new favorite food", comment: "Button label to open new favorite food view")
                    }
                    .buttonStyle(.loopAction(.primary))
                }
            }
            .navigationTitle(NSLocalizedString("Favorite Foods", comment: "Title for Favorite Foods view"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !viewModel.favoriteFoods.isEmpty {
                    ToolbarItem(placement: .navigationBarLeading) { EditButton().environment(\.editMode, $editMode) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("Done", comment: "Button to close the Favorite Foods screen"), action: dismiss)
                }
            }
            .navigationDestination(isPresented: $viewModel.isDetailViewActive) {
                FoodDetailScreen(viewModel: viewModel, save: save)
            }
            .navigationDestination(isPresented: Binding(get: { viewModel.isEditViewActive && !viewModel.isDetailViewActive }, set: { viewModel.isEditViewActive = $0 })) {
                FoodEditScreen(originalFavoriteFood: viewModel.selectedFood, onSave: save)
            }
        }
        .sheet(isPresented: $viewModel.isAddViewActive) {
            FoodEditScreen(onSave: save)
        }
        .deleteFoodAlert($foodToDelete, delete: viewModel.onFoodDelete(_:))
        .onChange(of: viewModel.favoriteFoods.isEmpty) { _, isEmpty in
            if isEmpty { editMode = .inactive }
        }
    }

    private func save(_ food: NewFavoriteFood) {
        viewModel.onFoodSave(food)
        // The view model saves only when its list changes, but it compares foods by ID, so it can miss a changed amount.
        UserDefaults.standard.favoriteFoods = viewModel.favoriteFoods
    }

    private func open(_ food: StoredFavoriteFood) {
        viewModel.selectedFood = food
        if editMode.isEditing {
            viewModel.isEditViewActive = true
        } else {
            viewModel.isDetailViewActive = true
        }
    }

    private func row(_ food: StoredFavoriteFood) -> some View {
        let grams = food.carbsQuantity.doubleValue(for: .gram)
        let longest = viewModel.favoriteFoods.map(\.absorptionTime).max() ?? food.absorptionTime
        let largest = viewModel.favoriteFoods.map { $0.carbsQuantity.doubleValue(for: .gram) }.max() ?? grams
        return HStack(spacing: LoopDesign.Space.s3) {
            Text(food.foodType)
                .font(.title2)
                .lineLimit(1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(food.name)
                    .font(LoopDesign.Typeface.body)
                    .foregroundStyle(P.ink)
                Text(FoodText.amount(grams: grams, over: food.absorptionTime))
                    .font(LoopDesign.Typeface.footnote.monospacedDigit())
                    .foregroundStyle(P.ink)
            }
            Spacer(minLength: LoopDesign.Space.s2)
            if !typeSize.isAccessibilitySize {
                let curve = CarbsLeftCurve(height: grams / max(largest, 1), length: food.absorptionTime / max(longest, 1))
                curve.area.fill(P.carbs.opacity(0.22))
                    .overlay { curve.stroke(P.carbs, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)) }
                    .frame(width: 92, height: 34)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private enum FoodText {
    static func amount(grams: Double, over time: TimeInterval) -> String {
        String(format: NSLocalizedString("%1$@ over %2$@", comment: "A favourite food's carbs and how long they take to absorb. (1: amount, e.g. 45 g; 2: duration, e.g. 3h)"), LoopFormat.grams(grams), LoopFormat.duration(time))
    }
}

/// The bar at the foot of a screen that holds its main button.
private struct ActionBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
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

private extension View {
    func deleteFoodAlert(_ food: Binding<StoredFavoriteFood?>, delete: @escaping (StoredFavoriteFood) -> Void) -> some View {
        alert(food.wrappedValue.map { Text("Delete “\($0.name)”?") } ?? Text(verbatim: ""),
              isPresented: Binding(get: { food.wrappedValue != nil }, set: { if !$0 { food.wrappedValue = nil } }),
              presenting: food.wrappedValue) { chosen in
            Button(NSLocalizedString("Cancel", comment: "Button label for cancel"), role: .cancel) {}
            Button(NSLocalizedString("Delete", comment: "Swipe action to delete a Logbook entry"), role: .destructive) { delete(chosen) }
        } message: { _ in
            Text("Are you sure you want to delete this food?")
        }
    }
}

// MARK: - Detail

/// One favourite: what it fills in, and how it went last time.
private struct FoodDetailScreen: View {
    @ObservedObject var viewModel: FavoriteFoodsViewModel
    let save: (NewFavoriteFood) -> Void
    @State private var foodToDelete: StoredFavoriteFood?

    var body: some View {
        if let food = viewModel.selectedFood {
            ScrollView {
                VStack(spacing: LoopDesign.Space.s4) {
                    meal(food)
                    lastEaten(food)
                    VStack(spacing: LoopDesign.Space.s2) {
                        Button("Edit Food") { viewModel.isEditViewActive = true }
                            .buttonStyle(.loopAction(.quiet))
                        Button("Delete Food") { foodToDelete = food }
                            .buttonStyle(.loopAction(.destructive))
                    }
                }
                .padding(LoopDesign.Space.s4)
            }
            .background(P.surface)
            .navigationTitle(food.title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $viewModel.isEditViewActive) {
                FoodEditScreen(originalFavoriteFood: food, onSave: save)
            }
            .deleteFoodAlert($foodToDelete) { _ in viewModel.deleteSelectedFood() }
        }
    }

    private func meal(_ food: StoredFavoriteFood) -> some View {
        let grams = food.carbsQuantity.doubleValue(for: .gram)
        return LoopCard {
            HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s2) {
                Text(LoopFormat.grams(grams))
                    .font(LoopDesign.Typeface.statValue)
                    .foregroundStyle(P.ink)
                Text(String(format: NSLocalizedString("over %1$@", comment: "Beside a favourite food's carbs: how long they take to absorb. (1: duration, e.g. 3h)"), LoopFormat.duration(food.absorptionTime)))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
            }
            .accessibilityElement(children: .combine)
            TimelineView(.everyMinute) { context in
                CarbsLeftChart(grams: grams, absorptionTime: food.absorptionTime, eaten: context.date, now: context.date, header: 12, ground: P.surfaceRaised)
                    .frame(height: 190)
                    .padding(.horizontal, -LoopDesign.Space.s4)
            }
        }
    }

    @ViewBuilder
    private func lastEaten(_ food: StoredFavoriteFood) -> some View {
        if let date = viewModel.selectedFoodLastEaten {
            NavigationLink {
                FoodInsightsScreen(viewModel: FavoriteFoodInsightsViewModel(delegate: viewModel.insightsDelegate, food: food))
            } label: {
                LoopCard {
                    HStack(spacing: LoopDesign.Space.s3) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(NSLocalizedString("What it did to your glucose", comment: "Favourite food: link to how glucose, insulin and absorption went after eating it"))
                                .font(LoopDesign.Typeface.headline)
                                .foregroundStyle(P.ink)
                            Text(String(format: NSLocalizedString("Last eaten %1$@", comment: "Favourite food: when it was last logged. (1: how long ago, e.g. 2 days ago)"), viewModel.relativeDateFormatter.localizedString(for: date, relativeTo: Date())))
                                .font(LoopDesign.Typeface.subhead)
                                .foregroundStyle(P.inkMuted)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(P.inkMuted)
                            .accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(.plain)
        } else {
            Text(NSLocalizedString("After you log this food, you can see here what it did to your glucose.", comment: "Favourite food that hasn't been logged yet"))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, LoopDesign.Space.s4)
        }
    }
}

// MARK: - Add and edit

/// A favourite is a meal without a time, so this is Add carbs without Eaten, plus a name.
struct FoodEditScreen: View {
    private enum Field: Hashable {
        case name, amount, foodType
    }

    private static let times = LoopCoreConstants.defaultCarbAbsorptionTimes

    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: FavoriteFoodAddEditViewModel
    @FocusState private var focusedField: Field?
    @State private var showHelp = false
    /// The graph draws the food as if it were eaten as the page opened.
    @State private var opened = Date()

    private let isNewFood: Bool

    /// Adds a food, or edits `originalFavoriteFood`.
    init(originalFavoriteFood: StoredFavoriteFood? = nil, onSave: @escaping (NewFavoriteFood) -> Void) {
        _viewModel = StateObject(wrappedValue: FavoriteFoodAddEditViewModel(originalFavoriteFood: originalFavoriteFood, onSave: onSave))
        isNewFood = originalFavoriteFood == nil
    }

    /// Starts a new food from what's filled in on Add carbs.
    init(carbsQuantity: Double?, foodType: String, absorptionTime: TimeInterval, onSave: @escaping (NewFavoriteFood) -> Void) {
        _viewModel = StateObject(wrappedValue: FavoriteFoodAddEditViewModel(carbsQuantity: carbsQuantity, foodType: foodType, absorptionTime: absorptionTime, onSave: onSave))
        isNewFood = true
    }

    var body: some View {
        if isNewFood {
            NavigationStack {
                content
                    .navigationTitle(NSLocalizedString("New Favorite Food", comment: "Title of new favorite food screen"))
                    .toolbar { ToolbarItem(placement: .navigationBarLeading) { cancelButton } }
            }
        } else {
            // With changes to lose, Cancel takes the back button's place.
            content
                .navigationTitle(viewModel.originalFavoriteFood?.title ?? "")
                .navigationBarBackButtonHidden(viewModel.updatedFavoriteFood != nil)
                .toolbar {
                    if viewModel.updatedFavoriteFood != nil {
                        ToolbarItem(placement: .navigationBarLeading) { cancelButton }
                    }
                }
        }
    }

    private var cancelButton: some View {
        Button(NSLocalizedString("Cancel", comment: "Button label for cancel"), action: dismiss.callAsFunction)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                InputRows {
                    HStack {
                        Text("Name", comment: "Label for name row on add favorite food screen")
                            .font(LoopDesign.Typeface.body)
                        Spacer()
                        TextField(String(localized: "Apple", comment: "Default name on add favorite food screen"), text: $viewModel.name)
                            .multilineTextAlignment(.trailing)
                            .font(LoopDesign.Typeface.body)
                            .inputField(focus: $focusedField, equals: .name, next: .amount)
                            .accessibilityLabel(Text("Name", comment: "Label for name row on add favorite food screen"))
                    }
                    .padding(.vertical, LoopDesign.Space.s3)
                    Divider()
                    FoodTypeField(foodType: $viewModel.foodType, focus: $focusedField, field: .foodType)
                }
                meal
            }
            .padding(.horizontal, LoopDesign.Space.s4)
            .padding(.top, LoopDesign.Space.s2)
            .padding(.bottom, LoopDesign.Space.s6)
        }
        .scrollDismissesKeyboard(.immediately)
        .initialFocus($focusedField, equals: .name, when: isNewFood && viewModel.name.isEmpty)
        .inputForm(focus: $focusedField)
        .background(P.surface)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            ActionBar {
                Button(action: viewModel.save) { Text(saveTitle) }
                    .buttonStyle(.loopAction(.primary))
                    .disabled(viewModel.updatedFavoriteFood == nil)
                    .accessibilityIdentifier("button_Save")
            }
        }
        .onAppear {
            // As on Add carbs, a new food starts as the medium one, so it has an emoji.
            if isNewFood && viewModel.foodType.isEmpty { viewModel.foodType = MealSpeed.medium.emoji }
        }
        .alert(item: $viewModel.alert) { alert in
            switch alert {
            case .maxQuantityExceded:
                return LargeMealAlert.overMaximum(viewModel.maxCarbEntryQuantity, dismiss: viewModel.clearAlert)
            case .warningQuantityValidation:
                return LargeMealAlert.confirm(grams: viewModel.carbsQuantity ?? 0, editAmount: viewModel.clearAlert, accept: viewModel.clearAlertAndSave)
            }
        }
        .sheet(isPresented: $showHelp) { CarbHelpSheet.absorptionTime }
    }

    /// The button says what's missing until there's something to save.
    private var saveTitle: String {
        if viewModel.name.isEmpty { return NSLocalizedString("Enter a name", comment: "Save button of a favourite food while it has no name") }
        if (viewModel.carbsQuantity ?? 0) <= 0 { return NSLocalizedString("Enter an amount", comment: "Carb entry Continue button while no amount has been typed") }
        if viewModel.foodType.isEmpty { return NSLocalizedString("Enter a food type", comment: "Save button of a favourite food while it has no food type") }
        return NSLocalizedString("Save food", comment: "Button that saves a favourite food")
    }

    private var meal: some View {
        VStack(spacing: 0) {
            CarbsLeftChart(grams: viewModel.carbsQuantity ?? 0, absorptionTime: viewModel.absorptionTime, eaten: opened, now: opened,
                           range: viewModel.absorptionRimesRange, ground: P.surfaceRaised, setLength: set(absorptionTime:))
                .frame(height: 290)
                .overlay(alignment: .topLeading) {
                    CarbAmountField(grams: $viewModel.carbsQuantity, focus: $focusedField, field: .amount)
                        .padding(.horizontal, 20)
                        .padding(.top, LoopDesign.Space.s1)
                }
            Divider().padding(.horizontal, LoopDesign.Space.s4)
            HStack(spacing: 0) {
                Text(NSLocalizedString("Absorption Time", comment: "Accessibility label for the button that explains carb absorption time"))
                    .font(LoopDesign.Typeface.body)
                    .foregroundStyle(P.ink)
                Button { showHelp = true } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(P.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("Absorption Time", comment: "Accessibility label for the button that explains carb absorption time"))
                Spacer(minLength: LoopDesign.Space.s2)
                AbsorptionPicker(absorptionTime: Binding(get: { viewModel.absorptionTime }, set: set(absorptionTime:)), range: viewModel.absorptionRimesRange)
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .tint(P.accent)
            }
            .padding(.leading, LoopDesign.Space.s4)
            .padding(.trailing, LoopDesign.Space.s1)
            .frame(minHeight: 50)
        }
        .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func set(absorptionTime time: TimeInterval) {
        focusedField = nil
        viewModel.absorptionTime = time
        // A food type that only stands for a speed follows the time. One the person chose stays.
        if MealSpeed.isStandIn(viewModel.foodType) { viewModel.foodType = MealSpeed.nearest(to: time, in: Self.times).emoji }
    }
}

// MARK: - Insights

/// What glucose did after a meal, while the meal could still be moving it.
struct MealOutcome: Equatable {
    let before: GlucosePoint
    let highest: GlucosePoint

    /// Nil without a reading near the meal and another after it.
    init?(readings: [GlucosePoint], eaten: Date, absorptionTime: TimeInterval, nextMeal: Date?) {
        let near = readings.filter { abs($0.date.timeIntervalSince(eaten)) <= 15 * 60 }
        // Loop gives carbs half as long again as entered, and after the next meal the rise could be that one's.
        let end = min(eaten.addingTimeInterval(absorptionTime * CarbMath.defaultAbsorptionTimeOverrun), nextMeal ?? .distantFuture)
        guard let before = near.min(by: { abs($0.date.timeIntervalSince(eaten)) < abs($1.date.timeIntervalSince(eaten)) }),
              let highest = readings.filter({ $0.date > before.date && $0.date <= end }).max(by: { $0.mgdl < $1.mgdl }) else { return nil }
        self.before = before
        self.highest = highest
    }

    var rose: Bool { highest.mgdl > before.mgdl }
}

/// What happened each time this food was eaten: where glucose peaked, whether it absorbed at the speed saved with it,
/// and the insulin around it.
private struct FoodInsightsScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @StateObject private var viewModel: FavoriteFoodInsightsViewModel
    @State private var showHelp = false

    init(viewModel: @autoclosure @escaping () -> FavoriteFoodInsightsViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }

    var body: some View {
        ScrollView {
            if let entry = viewModel.carbEntry {
                VStack(alignment: .leading, spacing: LoopDesign.Space.s4) {
                    stepper(entry)
                    outcomeCard(entry)
                    if let absorption = absorption(of: entry) { absorptionCard(absorption) }
                }
                .padding(LoopDesign.Space.s4)
            }
        }
        .background(P.surface)
        .navigationTitle(viewModel.food.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showHelp) { CarbHelpSheet.carbEffects }
    }

    /// Left goes back in time, as on the day page. The view model lists the newest first.
    private func stepper(_ entry: StoredCarbEntry) -> some View {
        HStack {
            StepButton(systemName: "chevron.left", label: NSLocalizedString("Time before", comment: "VoiceOver label: shows the previous time a favourite food was eaten"),
                       enabled: viewModel.carbEntryIndex < viewModel.carbEntries.count - 1) { viewModel.carbEntryIndex += 1 }
            Spacer()
            VStack(spacing: 2) {
                Text("\(LoopFormat.weekdayDay(entry.startDate)), \(LoopFormat.time(entry.startDate))")
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(P.ink)
                Text(String(format: NSLocalizedString("%1$lld of %2$lld", comment: "Favourite food insights: which of the times it was eaten is shown. (1: number; 2: how many)"), viewModel.carbEntries.count - viewModel.carbEntryIndex, viewModel.carbEntries.count))
                    .font(LoopDesign.Typeface.footnote.monospacedDigit())
                    .foregroundStyle(P.inkMuted)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            Spacer()
            StepButton(systemName: "chevron.right", label: NSLocalizedString("Time after", comment: "VoiceOver label: shows the next time a favourite food was eaten"),
                       enabled: viewModel.carbEntryIndex > 0) { viewModel.carbEntryIndex -= 1 }
        }
    }

    // MARK: Glucose

    private var readings: [GlucosePoint] {
        viewModel.historicalGlucoseValues.map { GlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) }
    }

    private func outcomeCard(_ entry: StoredCarbEntry) -> some View {
        let nextMeal = viewModel.historicalCarbEntries.map(\.startDate).filter { $0 > entry.startDate.addingTimeInterval(60) }.min()
        let outcome = MealOutcome(readings: readings, eaten: entry.startDate, absorptionTime: entry.absorptionTime ?? CarbMath.defaultAbsorptionTime, nextMeal: nextMeal)
        return LoopCard {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline(outcome))
                    .font(LoopDesign.Typeface.title)
                    .foregroundStyle(P.ink)
                    .accessibilityAddTraits(.isHeader)
                if let outcome, outcome.rose {
                    Text(String(format: NSLocalizedString("From %1$@, %2$@ after eating", comment: "Favourite food insights, under the highest glucose after the meal. (1: glucose at the meal; 2: how long after eating it peaked, e.g. 1h 40m)"), unit.format(outcome.before.mgdl), LoopFormat.duration(outcome.highest.date.timeIntervalSince(entry.startDate))))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.inkMuted)
                }
            }
            MealTimelineChart(eaten: entry.startDate, history: history, iob: iob, highest: outcome.flatMap { $0.rose ? $0.highest : nil }, unit: unit)
        }
    }

    private func headline(_ outcome: MealOutcome?) -> String {
        guard let outcome else { return NSLocalizedString("No readings around this meal", comment: "Favourite food insights when there is no glucose to compare") }
        return outcome.rose
            ? String(format: NSLocalizedString("Rose to %1$@ %2$@", comment: "Favourite food insights: the highest glucose after the meal. (1: glucose; 2: glucose unit)"), unit.format(outcome.highest.mgdl), unit.unitName)
            : String(format: NSLocalizedString("Didn't rise above %1$@ %2$@", comment: "Favourite food insights: glucose stayed at or below where it was at the meal. (1: glucose at the meal; 2: glucose unit)"), unit.format(outcome.before.mgdl), unit.unitName)
    }

    private var iob: [TimedValue] {
        viewModel.historicalIOBValues.map { TimedValue(date: $0.startDate, value: $0.value) }.filter { viewModel.dateInterval.contains($0.date) }
    }

    private var history: DayHistory {
        var history = DayHistory(window: viewModel.dateInterval)
        history.glucose = readings
        history.carbs = viewModel.historicalCarbEntries.map {
            CarbEvent(id: "\($0.startDate.timeIntervalSince1970)-\($0.amount)", date: $0.startDate, grams: $0.amount, absorptionHours: nil, foodType: nil, createdByLoop: true)
        }
        for dose in viewModel.historicalDoses {
            switch dose.type {
            case .bolus:
                // The dose doesn't say whether Loop or the person gave it.
                history.boluses.append(BolusEvent(id: "\(dose.startDate.timeIntervalSince1970)", date: dose.startDate, units: dose.volume, automatic: false, manuallyEntered: false, automaticKnown: false))
            case .basal(let scheduledRate):
                guard dose.duration > 0 else { continue }
                history.basal.append(BasalSegment(start: dose.startDate, end: dose.endDate, rate: dose.volume / dose.duration * 3600, scheduledRate: scheduledRate, kind: .temp, automatic: true))
            }
        }
        return history.clipped(to: viewModel.dateInterval)
    }

    // MARK: Absorption

    private func absorption(of entry: StoredCarbEntry) -> MealAbsorption? {
        guard let status = viewModel.historicalCarbAbsorptionReview?.carbStatuses.first(where: { $0.entry.syncIdentifier == entry.syncIdentifier && $0.entry.startDate == entry.startDate }) else { return nil }
        return status.absorption.map { MealAbsorption(entry: status.entry, absorption: $0) }
    }

    private func absorptionCard(_ meal: MealAbsorption) -> some View {
        LoopCard {
            VStack(alignment: .leading, spacing: 2) {
                Text(meal.pace.words)
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(P.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(meal.summary)
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
            }
            Divider()
            CarbEffectsHeader { showHelp = true }
            if let review = viewModel.historicalCarbAbsorptionReview {
                CarbEffectsChart(effects: CarbEffects(velocities: review.effectsVelocities, carbEffects: review.carbEffects, in: viewModel.dateInterval),
                                 window: viewModel.dateInterval, unit: unit)
            }
        }
    }
}

/// Glucose over the insulin around one meal, in hours since eating, so each time a food was eaten reads on the same scale.
private struct MealTimelineChart: View {
    let eaten: Date
    let history: DayHistory
    let iob: [TimedValue]
    let highest: GlucosePoint?
    let unit: GlucoseUnitStyle

    @State private var selection: Date?

    // Stacked lanes on one axis: insulin 0–30, glucose 38–92, carbs at 99.
    private static let insulinTop = 30.0
    private static let basalTop = 10.0
    private static let glucoseLane = 38.0...92.0
    private static let carbLane = 99.0

    private func y(glucose mgdl: Double) -> Double {
        let domain = unit.dayDomain
        let share = (min(max(unit.value(mgdl), domain.lowerBound), domain.upperBound) - domain.lowerBound) / (domain.upperBound - domain.lowerBound)
        return Self.glucoseLane.lowerBound + share * (Self.glucoseLane.upperBound - Self.glucoseLane.lowerBound)
    }

    /// Doses and active insulin are both units, so they share a scale.
    private var mostUnits: Double { max(1, (history.boluses.map(\.units) + iob.map(\.value)).max() ?? 0) }
    private var mostBasal: Double { max(0.5, history.basal.map(\.rate).max() ?? 0) }
    private func y(units: Double) -> Double { max(0, units) / mostUnits * Self.insulinTop }
    private func y(basal rate: Double) -> Double { rate / mostBasal * Self.basalTop }

    private var hours: [Date] { stride(from: 0.0, through: 6, by: 2).map { eaten.addingTimeInterval($0 * 3600) }.filter { history.window.contains($0) } }

    private func hourLabel(_ date: Date) -> String {
        date == eaten
            ? NSLocalizedString("eaten", comment: "Favourite food chart, x-axis label marking when the food was eaten")
            : "+\(LoopFormat.duration(date.timeIntervalSince(eaten)))"
    }

    private static var bolusLabel: String { NSLocalizedString("Bolus", comment: "Chart legend: solid bars are manual boluses") }
    private static var iobLabel: String { NSLocalizedString("IOB", comment: "Abbreviation for insulin on board (active insulin)") }

    var body: some View {
        chart
        ChartLegend(items: [
            LegendItem(swatch: .solid(P.bolus), label: Self.bolusLabel),
            LegendItem(swatch: .basal, label: NSLocalizedString("Basal given", comment: "Chart legend: filled area is basal insulin actually delivered")),
            LegendItem(swatch: .outline(P.insulin), label: Self.iobLabel),
        ])
    }

    private var chart: some View {
        Chart {
            RuleMark(x: .value("Eaten", eaten))
                .foregroundStyle(P.carbs.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            ForEach(Array(history.basal.enumerated()), id: \.offset) { _, segment in
                RectangleMark(xStart: .value("Start", segment.start), xEnd: .value("End", segment.end), yStart: .value("Base", 0), yEnd: .value("Basal", y(basal: segment.rate)))
                    .foregroundStyle(P.basal)
                RuleMark(xStart: .value("Start", segment.start), xEnd: .value("End", segment.end), y: .value("Basal", y(basal: segment.rate)))
                    .foregroundStyle(P.basalOutline)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            ForEach(history.boluses) { bolus in
                RectangleMark(x: .value("Time", bolus.date), yStart: .value("Base", 0), yEnd: .value("Bolus", max(1.5, y(units: bolus.units))), width: .fixed(4))
                    .foregroundStyle(P.bolus)
            }
            ForEach(Array(iob.enumerated()), id: \.offset) { _, value in
                LineMark(x: .value("Time", value.date), y: .value("IOB", y(units: value.value)), series: .value("Series", "iob"))
                    .foregroundStyle(P.insulin)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            ForEach(Array(history.glucose.enumerated()), id: \.offset) { _, point in
                PointMark(x: .value("Time", point.date), y: .value("Glucose", y(glucose: point.mgdl)))
                    .symbolSize(14)
                    .foregroundStyle(P.glucose)
            }
            if let highest {
                PointMark(x: .value("Time", highest.date), y: .value("Highest", y(glucose: highest.mgdl)))
                    .symbolSize(70)
                    .foregroundStyle(P.glucose)
                    .annotation(position: .top, spacing: 2) {
                        Text(unit.format(highest.mgdl))
                            .font(.system(.footnote, design: .rounded).weight(.bold).monospacedDigit())
                            .foregroundStyle(P.ink)
                    }
            }
            ForEach(history.carbs) { carb in
                PointMark(x: .value("Time", carb.date), y: .value("Carbs", Self.carbLane))
                    .symbolSize(50)
                    .foregroundStyle(P.carbs.opacity(carb.date == eaten ? 1 : 0.5))
                    .annotation(position: .trailing, spacing: 2) {
                        // This meal's amount is always named; a neighbour's only when it's far enough off to read.
                        if carb.date == eaten || abs(carb.date.timeIntervalSince(eaten)) > 3600 {
                            Text(LoopFormat.grams(carb.grams))
                                .font(LoopDesign.Typeface.caption)
                                .foregroundStyle(P.ink)
                        }
                    }
            }
            if let selection {
                RuleMark(x: .value("Selected", selection)).foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: 230)
        .chartXScale(domain: history.window.start...history.window.end)
        .chartYScale(domain: 0...106)
        .chartXAxis {
            AxisMarks(values: hours) { value in
                AxisGridLine().foregroundStyle(P.grid)
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -24) {
                    if let date = value.as(Date.self) { Text(hourLabel(date)).frame(width: 48) }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: unit.dayTicks.map { y(glucose: unit.mgdl($0)) }) { value in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel {
                    if let mapped = value.as(Double.self), let tick = unit.dayTicks.first(where: { abs(y(glucose: unit.mgdl($0)) - mapped) < 0.01 }) {
                        Text(tick.formatted())
                    }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.inkMuted)
            }
        }
        .chartOverlay { proxy in
            ScrubOverlay(proxy: proxy, selection: $selection, clampTo: history.window)
        }
        .overlay(alignment: .top) {
            if let selection {
                ScrubCallout(rows: scrubRows(at: selection)).allowsHitTesting(false)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        // The headline over the chart says what it shows.
        .accessibilityHidden(true)
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        if let glucose = nearest(history.glucose.map { ($0.date, $0.mgdl) }, to: date, within: 10 * 60) {
            rows.append(.init(label: nil, value: "\(unit.format(glucose)) \(unit.unitName)", color: P.ink))
        }
        if let active = nearest(iob.map { ($0.date, $0.value) }, to: date, within: 10 * 60) {
            rows.append(.init(label: Self.iobLabel, value: LoopFormat.doseUnits(active), color: P.ink))
        }
        if let bolus = nearest(history.boluses.map { ($0.date, $0.units) }, to: date, within: 5 * 60) {
            rows.append(.init(label: Self.bolusLabel, value: LoopFormat.doseUnits(bolus), color: P.ink))
        }
        return rows
    }
}
