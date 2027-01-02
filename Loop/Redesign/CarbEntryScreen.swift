//
//  CarbEntryScreen.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKit
import LoopKitUI
import LoopCore

private typealias P = LoopDesign.Palette

/// Adding or editing carbs in the redesign. It drives the same CarbEntryViewModel as CarbEntryView, so validation,
/// favourite foods and the hand-off to the bolus screen are unchanged; only the layout is new.
///
/// The amount and the graph are one drawing: the grams typed are the top of the scale, and the curve runs them down to
/// nothing. Where it lands is a handle that sets how long they take. Below is always the one tool for what's being set:
/// the iPhone's number pad for the grams, or a panel of the same height, so nothing above it ever moves.
struct CarbEntryScreen: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dismissAction) private var dismiss
    @Environment(\.guidanceColors) private var guidanceColors
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ObservedObject var viewModel: CarbEntryViewModel
    /// Carbs on board from earlier meals, drawn beneath this one. Nil when editing: Loop's figure already has this meal in it.
    private let loadEarlierCarbs: (() async -> [TimedValue])?

    /// What's being set, and so what fills the bottom of the page.
    private enum Tool {
        case amount, absorption, time
    }

    @State private var tool: Tool = .amount
    /// The panel in place. It stays while the pad slides back over it.
    @State private var panel: Tool?
    /// Whether the amount has, or wants, the number pad. It gives it up for a panel, a sheet or the bolus screen.
    @State private var amountFocused = true
    @State private var space = KeyboardSpaceReader.Space()
    @State private var toolHeight = Self.lastPadHeight
    @State private var noticesHeight: CGFloat = 0
    @State private var rowsHeight: CGFloat = 92
    /// Minutes before now, when the time was chosen that way.
    @State private var minutesAgo: Int?
    @State private var now = Date()
    @State private var earlier = CarbsTimeline()
    /// How often a saved food has filled the amount in.
    @State private var fills = 0
    @State private var showHelp = false
    @State private var showSaveFood = false
    /// "Now" passed the latest time Loop takes, so the page changed the time. It asks before going on with that.
    @State private var timeNeedsCheck = false
    @State private var showTimeCheck = false

    private let isNewEntry: Bool

    /// The pad's height on this iPhone, so the page opens already leaving room for it.
    private static var lastPadHeight: CGFloat = 320
    private static let minutesChoices = [0, 15, 30, 60]
    private static let step: TimeInterval = 30 * 60

    init(viewModel: CarbEntryViewModel, loadEarlierCarbs: (() async -> [TimedValue])? = nil) {
        self.viewModel = viewModel
        isNewEntry = viewModel.originalCarbEntry == nil
        self.loadEarlierCarbs = loadEarlierCarbs
        _minutesAgo = State(initialValue: viewModel.originalCarbEntry == nil && abs(viewModel.time.timeIntervalSinceNow) < 60 ? 0 : nil)
    }

    var body: some View {
        if isNewEntry {
            NavigationStack {
                content
                    .navigationTitle(NSLocalizedString("Add carbs", comment: "Button on the Now screen that opens carb entry"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button(NSLocalizedString("Cancel", comment: "Button label for cancel"), action: dismiss)
                        }
                    }
            }
        } else {
            content
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            form
            continueBar
            toolArea
        }
        .ignoresSafeArea(edges: .bottom)
        .background {
            KeyboardSpaceReader(changed: keyboardChanged)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .background(P.surface)
        .inputForm(isInteractiveDismissDisabled: false)
        .supportedInterfaceOrientations(.portrait)
        .task {
            // "Now" and "30 min ago" keep up with the clock for as long as the page is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                keepTimeCurrent()
            }
        }
        .task(loadEarlier)
        // Loop posts this from its data queue; SwiftUI faults on publishers that emit off the main thread.
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated).receive(on: RunLoop.main)) { _ in Task { await loadEarlier() } }
        .onChange(of: viewModel.selectedFavoriteFoodIndex) { _, index in
            // An edited entry keeps the grams it has, so nothing was filled in.
            if isNewEntry, index >= 0 { fills += 1 }
        }
        .onAppear {
            // A link can bring more decimal places than the page shows or takes.
            if isNewEntry, let grams = viewModel.carbsQuantity { viewModel.carbsQuantity = CarbAmountText.entered(grams) }
            // As FoodTypeRow does: a new entry starts as the medium food, so the entry carries its emoji.
            if isNewEntry && !viewModel.usesCustomFoodType && viewModel.selectedDefaultAbsorptionTimeEmoji.isEmpty {
                viewModel.selectedDefaultAbsorptionTimeEmoji = MealSpeed.medium.emoji
            }
        }
        .task(id: viewModel.bolusViewModel == nil) {
            // Back from the bolus screen, the pad comes up again once the page has settled.
            guard viewModel.bolusViewModel == nil, !amountFocused, tool == .amount, !isCovered else { return }
            try? await Task.sleep(for: .milliseconds(400))
            // Another control may have been opened meanwhile.
            guard !Task.isCancelled, viewModel.bolusViewModel == nil, tool == .amount, !isCovered else { return }
            amountFocused = true
        }
        .task(id: amountFocused) {
            // With a hardware keyboard no pad comes, so the room kept for one closes up.
            guard amountFocused else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, tool == .amount, space.keyboard < 100 else { return }
            animated { toolHeight = space.inset }
        }
        .navigationDestination(isPresented: Binding(get: { viewModel.bolusViewModel != nil }, set: { if !$0 { viewModel.bolusViewModel = nil } })) {
            if let bolusViewModel = viewModel.bolusViewModel {
                BolusScreen(viewModel: bolusViewModel)
                    .environmentObject(displayGlucosePreference)
                    .environment(\.dismissAction, dismiss)
                    .environment(\.guidanceColors, guidanceColors)
            }
        }
        .alert(item: $viewModel.alert, content: alert(for:))
        .sheet(isPresented: $showHelp) {
            CarbHelpSheet.absorptionTime
        }
        .sheet(isPresented: $showSaveFood, onDismiss: useNumberPad) {
            FoodEditScreen(carbsQuantity: viewModel.carbsQuantity, foodType: viewModel.effectiveFoodType, absorptionTime: viewModel.absorptionTime) { food in
                showSaveFood = false
                viewModel.onFavoriteFoodSave(food)
            }
        }
        .sensoryFeedback(.selection, trigger: viewModel.absorptionTime)
    }

    private var isCovered: Bool { showHelp || showSaveFood || showTimeCheck || viewModel.alert != nil }

    private func animated(_ change: () -> Void) {
        if reduceMotion {
            change()
        } else {
            withAnimation(.snappy(duration: 0.3), change)
        }
    }

    private func loadEarlier() async {
        guard let loadEarlierCarbs else { return }
        earlier = CarbsTimeline(await loadEarlierCarbs())
    }

    // MARK: The page

    private var hasAmount: Bool { (viewModel.carbsQuantity ?? 0) > 0 }

    private var form: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    notices
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { noticesHeight = $0 }
                    // The graph takes the room the rest leaves, up to a point.
                    chart.frame(height: min(max(geometry.size.height - noticesHeight - rowsHeight, typeSize.isAccessibilitySize ? 250 : 180), 340))
                    VStack(spacing: 0) {
                        details
                        if showsSavedFoods { foods }
                    }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { rowsHeight = $0 }
                }
            }
            .scrollDismissesKeyboard(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var notices: some View {
        VStack(spacing: 0) {
            if !viewModel.warnings.isEmpty || (typeSize.isAccessibilitySize && viewModel.currentOverride != nil) {
                VStack(spacing: LoopDesign.Space.s2) {
                    // Elsewhere the preset is a line beside the amount.
                    if typeSize.isAccessibilitySize, let override = viewModel.currentOverride {
                        ActivePresetRow(override: override)
                    }
                    ForEach(Array(viewModel.warnings).sorted { $0.priority < $1.priority }) { warning in
                        warningView(warning)
                    }
                }
                .padding(.horizontal, LoopDesign.Space.s4)
                .padding(.bottom, LoopDesign.Space.s1)
            }
        }
    }

    private var chart: some View {
        CarbsLeftChart(grams: viewModel.carbsQuantity ?? 0, absorptionTime: viewModel.absorptionTime, eaten: viewModel.time, now: now, earlier: earlier,
                       range: viewModel.absorptionRimesRange, header: typeSize.isAccessibilitySize ? 84 : 70,
                       setLength: set(absorptionTime:), tapHandle: { use(.absorption) })
            .overlay(alignment: .top) {
                HStack(alignment: .top, spacing: LoopDesign.Space.s3) {
                    amount.fixedSize().layoutPriority(1)
                    Spacer(minLength: 0)
                    legend
                }
                .padding(.horizontal, 20)
            }
    }

    private var amount: some View {
        let size: CGFloat = typeSize.isAccessibilitySize ? 64 : 54
        return HStack(alignment: .lastTextBaseline, spacing: 2) {
            CarbAmountPadField(grams: $viewModel.carbsQuantity, isFocused: $amountFocused, fills: fills, font: CarbAmountText.font(size: size))
                .alignmentGuide(.lastTextBaseline) { $0.height + CarbAmountText.font(size: size).descender }
            Text(NSLocalizedString("g", comment: "Abbreviation for grams"))
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(P.inkMuted)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: useNumberPad)
        .onChange(of: amountFocused) { _, focused in
            // Tapping the number itself brings the pad straight up.
            if focused { tool = .amount }
        }
    }

    /// What's in force, and what the dashed slope is.
    private var legend: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if !typeSize.isAccessibilitySize, let override = viewModel.currentOverride {
                HStack(spacing: 5) {
                    Circle().fill(P.accent).frame(width: 6, height: 6)
                    Text("\(override.createPreset().name) \(ActivePresetRow.timing(of: override, now: now))")
                }
                .accessibilityElement(children: .combine)
            }
            let left = earlier.grams(at: now)
            if left >= 0.5 {
                HStack(spacing: 5) {
                    Path { path in
                        path.move(to: CGPoint(x: 1, y: 1))
                        path.addLine(to: CGPoint(x: 17, y: 1))
                    }
                    .stroke(P.carbsInk, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 3.2]))
                    .frame(width: 18, height: 2)
                    Text(earlierWords(left))
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.caption.weight(.medium).monospacedDigit())
        .foregroundStyle(P.inkMuted)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .frame(minHeight: 50, alignment: .bottomTrailing)
    }

    private func earlierWords(_ grams: Double) -> String {
        let amount = LoopFormat.grams(grams)
        if !hasAmount, let gone = earlier.gone(after: now) {
            return String(format: NSLocalizedString("%1$@ on board, gone by %2$@", comment: "On Add carbs before an amount is typed: carbs still on board from earlier meals (1: amount, e.g. 5 g; 2: the time they'll be absorbed)"), amount, LoopFormat.time(gone))
        }
        return String(format: NSLocalizedString("%1$@ already on board", comment: "On Add carbs: carbs still on board from earlier meals (1: amount, e.g. 5 g)"), amount)
    }

    /// When it was eaten, and over how long it's absorbed. Either opens its panel.
    private var details: some View {
        let eaten = MealWords.eaten(viewModel.time, minutesAgo: minutesAgo, now: now)
        return AdaptiveRow(spacing: LoopDesign.Space.s2) {
            detailButton(eaten.lead, eaten.value, tool: .time, identifier: "button_Eaten")
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            detailButton(NSLocalizedString("Over", comment: "On Add carbs, before how long the meal takes to absorb, as in: Over 3 hours"), MealWords.duration(viewModel.absorptionTime), tool: .absorption, identifier: "button_Absorption")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
    }

    private func detailButton(_ lead: String, _ value: String, tool: Tool, identifier: String) -> some View {
        let isOpen = self.tool == tool
        return Button {
            if isOpen { useNumberPad() } else { use(tool) }
        } label: {
            HStack(spacing: isOpen ? 1 : 5) {
                Text(lead).foregroundStyle(P.inkMuted)
                Text(value)
                    .fontWeight(.medium)
                    .foregroundStyle(P.accentInk)
                    .padding(.vertical, 4)
                    .padding(.horizontal, isOpen ? 8 : 0)
                    .background(P.accent.opacity(isOpen ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .font(LoopDesign.Typeface.subhead.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(NSLocalizedString("Changes it", comment: "VoiceOver hint for the absorption and time buttons on Add carbs"))
        .accessibilityIdentifier(identifier)
    }

    // MARK: Saved foods

    private var showsSavedFoods: Bool { isNewEntry && FeatureFlags.allowExperimentalFeatures }

    private var foods: some View {
        HStack(spacing: LoopDesign.Space.s2) {
            if viewModel.favoriteFoods.isEmpty {
                Text(NSLocalizedString("Star a meal to keep it here.", comment: "On Add carbs, in place of the saved foods while there are none"))
                    .font(LoopDesign.Typeface.footnote)
                    .foregroundStyle(P.inkMuted)
                    .padding(.leading, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: LoopDesign.Space.s2) {
                            ForEach(Array(viewModel.favoriteFoods.enumerated()), id: \.element.id) { index, food in
                                foodButton(food, index: index).id(food.id)
                            }
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, LoopDesign.Space.s6)
                    }
                    .mask {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: LoopDesign.Space.s6)
                        }
                    }
                    // A food just saved joins the end, which can be out of sight.
                    .onChange(of: viewModel.selectedFavoriteFood?.id) { _, chosen in
                        if let chosen { animated { proxy.scrollTo(chosen) } }
                    }
                }
            }
            saveButton
        }
        .frame(minHeight: 44)
        .padding(.trailing, 20)
        .padding(.bottom, LoopDesign.Space.s1)
    }

    private func foodButton(_ food: StoredFavoriteFood, index: Int) -> some View {
        let chosen = viewModel.selectedFavoriteFoodIndex == index
        return Button {
            viewModel.selectedFavoriteFoodIndex = chosen ? -1 : index
            // Letting a saved food go resets the meal to medium absorption, so its picture goes back too.
            if chosen { viewModel.selectedDefaultAbsorptionTimeEmoji = MealSpeed.medium.emoji }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(food.name)
                    .font(LoopDesign.Typeface.subhead.weight(.semibold))
                    .foregroundStyle(P.ink)
                Text(String(format: NSLocalizedString("%1$@ over %2$@", comment: "A favourite food's carbs and how long they take to absorb. (1: amount, e.g. 45 g; 2: duration, e.g. 3h)"),
                            LoopFormat.enteredGrams(food.carbsQuantity.doubleValue(for: .gram)), LoopFormat.duration(food.absorptionTime)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(chosen ? P.carbsInk : P.inkMuted)
            }
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .background(chosen ? P.carbs.opacity(0.26) : P.surfaceRaised, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var saveButton: some View {
        let isSaved = viewModel.selectedFavoriteFood != nil
        let canSave = hasAmount && !viewModel.saveFavoriteFoodButtonDisabled
        return Button {
            putPadAway()
            showSaveFood = true
        } label: {
            Image(systemName: isSaved ? "star.fill" : "star")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(canSave || isSaved ? P.accentInk : P.inkMuted.opacity(0.6))
                .frame(width: 44, height: 44)
                .background(P.surfaceRaised, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSave)
        .accessibilityLabel(NSLocalizedString("Save as favorite food", comment: "Button on the carb entry screen to save the entry as a favourite food"))
        .accessibilityIdentifier("button_SaveFood")
    }

    /// A saved food sets its own time and picture, so changing the time lets it go, but keeps the grams.
    private func set(absorptionTime: TimeInterval) {
        guard absorptionTime != viewModel.absorptionTime else { return }
        if let original = viewModel.originalCarbEntry, original.absorptionTime == absorptionTime {
            // Back to the time it was saved with, so its food comes back too, and nothing counts as changed.
            let quantity = viewModel.carbsQuantity
            let index = original.favoriteFoodID.flatMap { id in viewModel.favoriteFoods.firstIndex { $0.id == id } } ?? -1
            if index != viewModel.selectedFavoriteFoodIndex { viewModel.selectedFavoriteFoodIndex = index }
            viewModel.carbsQuantity = quantity
            viewModel.usesCustomFoodType = true
            viewModel.foodType = original.foodType ?? ""
            viewModel.absorptionTime = absorptionTime
            return
        }
        let food = viewModel.effectiveFoodType
        if viewModel.selectedFavoriteFood != nil {
            let quantity = viewModel.carbsQuantity
            viewModel.selectedFavoriteFoodIndex = -1
            viewModel.carbsQuantity = quantity
        }
        // A picture that only stands for a speed follows the time. One the person chose stays.
        let picture = MealSpeed.isStandIn(food) ? MealSpeed.nearest(to: absorptionTime, in: viewModel.defaultAbsorptionTimes).emoji : food
        if isNewEntry, MealSpeed.isStandIn(food) {
            viewModel.usesCustomFoodType = false
            viewModel.foodType = ""
            viewModel.selectedDefaultAbsorptionTimeEmoji = picture
        } else {
            // A saved entry always keeps its food as its own.
            viewModel.usesCustomFoodType = true
            viewModel.foodType = picture
        }
        viewModel.absorptionTime = absorptionTime
    }

    // MARK: Tools

    private func use(_ tool: Tool) {
        putPadAway()
        panel = tool
        animated {
            self.tool = tool
            toolHeight = Self.lastPadHeight
        }
    }

    private func useNumberPad() {
        // Already there. With a hardware keyboard, making room again would leave it empty.
        guard tool != .amount || !amountFocused else { return }
        animated {
            tool = .amount
            toolHeight = max(toolHeight, Self.lastPadHeight)
        }
        amountFocused = true
    }

    private func putPadAway() {
        amountFocused = false
        // At once, not on the next update: a field still holding the pad when the bolus screen is pushed gets it back from
        // UIKit during the pop, before the page can make room for it.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func keyboardChanged(_ space: KeyboardSpaceReader.Space) {
        self.space = space
        // A panel keeps the pad's height, and so does the page while a sheet or an alert has the pad.
        guard tool == .amount, space.keyboard > 100 else { return }
        Self.lastPadHeight = space.keyboard
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { toolHeight = space.keyboard }
    }

    private var toolArea: some View {
        ZStack(alignment: .top) {
            if let panel {
                Group {
                    if panel == .time { timePanel } else { absorptionPanel }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.bottom, space.inset)
                .background(P.surfaceRaised, in: UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous))
                .allowsHitTesting(tool != .amount)
                .accessibilityHidden(tool == .amount)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: max(toolHeight, space.inset), alignment: .top)
        .clipped()
        .task(id: tool) {
            // Gone once the pad covers it.
            guard tool == .amount, panel != nil else { return }
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { panel = nil }
        }
    }

    private func panelHeader<Detail: View>(_ title: String, @ViewBuilder detail: () -> Detail) -> some View {
        HStack(spacing: 0) {
            Text(title)
                .font(LoopDesign.Typeface.subhead.weight(.semibold))
                .foregroundStyle(P.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            detail()
            Spacer(minLength: LoopDesign.Space.s2)
            Button(action: useNumberPad) {
                Text(NSLocalizedString("Done", comment: "Button that closes a panel on Add carbs and brings back the number pad"))
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(P.accentInk)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("button_PanelDone")
        }
        .padding(.horizontal, 20)
        .padding(.top, LoopDesign.Space.s1)
    }

    private func panelChoice(_ title: String, _ detail: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(title)
                    .font(LoopDesign.Typeface.subhead.weight(.semibold))
                    .foregroundStyle(chosen ? P.accentInk : P.ink)
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(P.inkMuted)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, LoopDesign.Space.s1)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(chosen ? P.accent.opacity(0.18) : P.surfaceSunken, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay { if chosen { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(P.accent, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var absorptionPanel: some View {
        VStack(spacing: 0) {
            panelHeader(NSLocalizedString("How long it takes to absorb", comment: "Title of the panel on Add carbs that sets the absorption time")) {
                Button { showHelp = true } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(P.accentInk)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("Absorption Time", comment: "Accessibility label for the button that explains carb absorption time"))
            }
            HStack(spacing: LoopDesign.Space.s2) {
                ForEach(MealSpeed.allCases, id: \.self) { speed in
                    let time = speed.absorptionTime(in: viewModel.defaultAbsorptionTimes)
                    panelChoice(MealWords.duration(time), speed.title, chosen: viewModel.absorptionTime == time) { set(absorptionTime: time) }
                }
            }
            .padding(.horizontal, LoopDesign.Space.s4)
            wheel {
                AbsorptionPicker(absorptionTime: Binding(get: { viewModel.absorptionTime }, set: set(absorptionTime:)), range: viewModel.absorptionRimesRange)
                    .pickerStyle(.wheel)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var timeRange: ClosedRange<Date> {
        (viewModel.originalCarbEntry.map { min($0.startDate, viewModel.minimumDate) } ?? viewModel.minimumDate)...viewModel.maximumDate
    }

    private var timePanel: some View {
        VStack(spacing: 0) {
            panelHeader(NSLocalizedString("When it was eaten", comment: "Title of the time panel on Add carbs")) { EmptyView() }
            HStack(spacing: 6) {
                ForEach(Self.minutesChoices, id: \.self) { minutes in
                    let moment = now.addingTimeInterval(-Double(minutes) * 60)
                    let isAllowed = MealWords.isSameMinute(moment, time(minutesAgo: minutes, before: now))
                    panelChoice(MealWords.ago(minutes), LoopFormat.time(moment), chosen: minutesAgo == minutes) {
                        minutesAgo = minutes
                        timeNeedsCheck = false
                        keepTimeCurrent()
                    }
                    .disabled(!isAllowed)
                    .opacity(isAllowed ? 1 : 0.4)
                }
            }
            .padding(.horizontal, LoopDesign.Space.s4)
            // Hours and minutes are enough: the times on offer span less than a day.
            wheel {
                DatePicker(selection: Binding(get: { viewModel.time }, set: { time in
                    let moment = MealWords.moment(at: time, within: timeRange, keeping: viewModel.time)
                    // The wheel has no seconds. Back on the minute an entry was saved with, it's unchanged.
                    let original = viewModel.originalCarbEntry?.startDate
                    viewModel.time = original.flatMap { MealWords.isSameMinute($0, moment) ? $0 : nil } ?? moment
                    minutesAgo = nil
                    timeNeedsCheck = false
                }), displayedComponents: .hourAndMinute) {
                    Text(NSLocalizedString("Time", comment: "Carb entry row label: the exact time the food was eaten"))
                }
                .datePickerStyle(.wheel)
                .labelsHidden()
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// A wheel in the room the panel has left.
    private func wheel<Wheel: View>(@ViewBuilder _ wheel: () -> Wheel) -> some View {
        let wheel = wheel()
        return Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { wheel }
            .clipped()
            .contentShape(Rectangle())
            .padding(.horizontal, LoopDesign.Space.s4)
    }

    private func time(minutesAgo minutes: Int, before now: Date) -> Date {
        min(max(now.addingTimeInterval(-Double(minutes) * 60), viewModel.minimumDate), viewModel.maximumDate)
    }

    /// The latest time Loop takes is set when the page opens. Once "now" is past it, the page gives the time itself.
    private func keepTimeCurrent() {
        guard viewModel.bolusViewModel == nil else { return }
        now = Date()
        guard let minutesAgo else { return }
        viewModel.time = time(minutesAgo: minutesAgo, before: now)
        if !MealWords.isSameMinute(now.addingTimeInterval(-Double(minutesAgo) * 60), viewModel.time) {
            self.minutesAgo = nil
            timeNeedsCheck = true
        }
    }

    // MARK: Continue

    /// A saved food's own grams need no second look. Grams typed over them do, as any others would.
    private var needsLargeMealCheck: Bool {
        guard let food = viewModel.selectedFavoriteFood, let grams = viewModel.carbsQuantity, grams != food.carbsQuantity.doubleValue(for: .gram) else { return false }
        return grams > viewModel.warningCarbEntryQuantity.doubleValue(for: .gram) && grams <= viewModel.maxCarbEntryQuantity.doubleValue(for: .gram)
    }

    private func continueToBolus() {
        keepTimeCurrent()
        putPadAway()
        animated { tool = .amount }
        if timeNeedsCheck {
            showTimeCheck = true
        } else if needsLargeMealCheck {
            viewModel.alert = .warningQuantityValidation
        } else {
            viewModel.continueToBolus()
        }
    }

    private var continueBar: some View {
        Button(NSLocalizedString("Continue", comment: "Button label for continue"), action: continueToBolus)
            .buttonStyle(.loopAction(.primary))
            .disabled(viewModel.continueButtonDisabled)
            .accessibilityIdentifier("button_Continue")
            .padding(.horizontal, 20)
            .padding(.top, LoopDesign.Space.s2)
            .padding(.bottom, LoopDesign.Space.s3)
            .alert(NSLocalizedString("Check the time", comment: "Title of the alert when Add carbs has been open too long to record the meal as eaten now"), isPresented: $showTimeCheck) {
                Button(NSLocalizedString("Change time", comment: "Button that opens the time panel on Add carbs")) { use(.time) }
                // The time is on the page as well, so seeing it here is enough to go on with it.
                Button(NSLocalizedString("OK", comment: "Button that closes an alert on Add carbs"), role: .cancel) {
                    timeNeedsCheck = false
                    useNumberPad()
                }
            } message: {
                Text(String(format: NSLocalizedString("This page has been open for over an hour, so the latest time it can use is %1$@. For a later time, cancel and add the carbs again.", comment: "Alert when Add carbs has been open too long to record the meal as eaten now (1: time)"), LoopFormat.time(viewModel.time)))
            }
    }

    // MARK: Warnings

    private func warningView(_ warning: CarbEntryViewModel.Warning) -> some View {
        HStack(alignment: .top, spacing: LoopDesign.Space.s3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(P.criticalInk)
                .accessibilityHidden(true)
            Text(warningText(warning))
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, LoopDesign.Space.s3)
        .padding(.vertical, LoopDesign.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(P.statusCritical.opacity(0.16), in: RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: LoopDesign.Radius.lg, style: .continuous).strokeBorder(P.statusCritical.opacity(0.45), lineWidth: 1))
    }

    private func warningText(_ warning: CarbEntryViewModel.Warning) -> String {
        switch warning {
        case .entryIsMissedMeal:
            return NSLocalizedString("Loop has detected an missed meal and estimated its size. Edit the carb amount to match the amount of any carbs you may have eaten.", comment: "Warning displayed when user is adding a meal from an missed meal notification")
        case .glucoseRisingRapidly:
            return NSLocalizedString("Your glucose is rapidly rising. Check that any carbs you've eaten were logged. If you logged carbs, check that the time you entered lines up with when you started eating.", comment: "Warning to ensure the carb entry is accurate")
        }
    }

    /// The alert can have been up long enough for "now" to move.
    private func acceptLargeMeal() {
        keepTimeCurrent()
        if timeNeedsCheck {
            viewModel.clearAlert()
            Task { showTimeCheck = true }
        } else {
            viewModel.clearAlertAndContinueToBolus()
        }
    }

    private func editAmount() {
        viewModel.clearAlert()
        useNumberPad()
    }

    private func alert(for alert: CarbEntryViewModel.Alert) -> SwiftUI.Alert {
        switch alert {
        case .maxQuantityExceded:
            return LargeMealAlert.overMaximum(viewModel.maxCarbEntryQuantity, dismiss: editAmount)
        case .warningQuantityValidation:
            return LargeMealAlert.confirm(grams: viewModel.carbsQuantity ?? 0, editAmount: editAmount, accept: acceptLargeMeal)
        }
    }
}

// MARK: - Shared with favourite foods

/// The large-meal warnings, for carbs being logged and for a favourite being saved.
enum LargeMealAlert {
    private static var title: Text { Text("Large Meal Entered", comment: "Title of the warning shown when a large meal was entered") }

    static func overMaximum(_ maximum: LoopQuantity, dismiss: @escaping () -> Void) -> SwiftUI.Alert {
        let message = String(
            format: NSLocalizedString("The maximum allowed amount is %@ grams.", comment: "Alert body displayed for quantity greater than max (1: maximum quantity in grams)"),
            NumberFormatter.localizedString(from: NSNumber(value: maximum.doubleValue(for: .gram)), number: .none)
        )
        let okMessage = NSLocalizedString("com.loudnate.LoopKit.errorAlertActionTitle", value: "OK", comment: "The title of the action used to dismiss an error alert")
        return SwiftUI.Alert(title: title, message: Text(message), dismissButton: .cancel(Text(okMessage), action: dismiss))
    }

    static func confirm(grams: Double, editAmount: @escaping () -> Void, accept: @escaping () -> Void) -> SwiftUI.Alert {
        let message = String(
            format: NSLocalizedString("Did you intend to enter %1$@ grams as the amount of carbohydrates for this meal?", comment: "Alert body when entered carbohydrates is greater than threshold (1: entered quantity in grams)"),
            CarbAmountText.text(for: grams)
        )
        return SwiftUI.Alert(
            title: title,
            message: Text(message),
            primaryButton: .default(Text("No, edit amount", comment: "The title of the action used when rejecting the the amount of carbohydrates entered."), action: editAmount),
            secondaryButton: .cancel(Text("Yes", comment: "The title of the action used when confirming entered amount of carbohydrates."), action: accept)
        )
    }
}

/// The amount, typed on the iPhone's number pad. It reads as the meal's size: carbs green once there is one.
/// A hidden copy of the text sizes the field, so the unit sits right after the number.
struct CarbAmountField<Field: Hashable>: View {
    @Binding var grams: Double?
    let focus: FocusState<Field?>.Binding
    let field: Field
    @State private var text: String

    private static var font: UIFont { CarbAmountText.font(size: 54) }

    init(grams: Binding<Double?>, focus: FocusState<Field?>.Binding, field: Field) {
        _grams = grams
        self.focus = focus
        self.field = field
        _text = State(initialValue: CarbAmountText.text(for: grams.wrappedValue))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s1) {
            Text(text.isEmpty ? "0" : text)
                .font(Font(Self.font))
                .padding(.trailing, 4)
                .hidden()
                .overlay(alignment: .leading) {
                    LengthLimitedTextField("0", text: $text, maxLength: 5)
                        .textFieldStyle(.plain)
                        .font(Font(Self.font))
                        .foregroundStyle(P.carbsInk)
                        .keyboardType(.decimalPad)
                        .inputField(focus: focus, equals: field)
                        .frame(minWidth: 40)
                        .accessibilityLabel(NSLocalizedString("Amount Consumed", comment: "Label for carb quantity entry row on carb entry screen"))
                        .accessibilityIdentifier("textField_CarbsAmount")
                }
            Text(NSLocalizedString("g", comment: "Abbreviation for grams"))
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(P.inkMuted)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .onChange(of: text) { _, text in
            // One decimal place at most, as Loop's carb entry allows.
            let separator = CarbAmountText.separator
            let parts = text.components(separatedBy: separator)
            if parts.count > 2 || (parts.count == 2 && parts[1].count > 1) {
                self.text = parts[0] + separator + String((parts.dropFirst().joined()).prefix(1))
                return
            }
            grams = CarbAmountText.grams(in: text)
        }
        .onChange(of: grams) { _, grams in
            // A favourite fills the amount in. What's typed already shows its own amount ("3." is 3), so only a
            // change from elsewhere rewrites it.
            guard CarbAmountText.grams(in: text) != grams else { return }
            text = CarbAmountText.text(for: grams)
        }
    }
}

/// A raised card of input rows.
struct InputRows<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, LoopDesign.Space.s4)
            .background(P.surfaceRaised, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
}
struct FoodTypeField<Field: Hashable>: View {
    @Binding var foodType: String
    let focus: FocusState<Field?>.Binding
    let field: Field

    var body: some View {
        HStack {
            Text(NSLocalizedString("Food Type", comment: "Label for the food type row on the carb entry screen"))
                .font(LoopDesign.Typeface.body)
            Spacer()
            TextField("🍽️", text: $foodType)
                .multilineTextAlignment(.trailing)
                .font(.title3)
                .inputField(focus: focus, equals: field)
                .frame(maxWidth: 120)
                .accessibilityLabel(NSLocalizedString("Food Type", comment: "Label for the food type row on the carb entry screen"))
        }
        .padding(.vertical, 10)
    }
}

/// Every absorption time Loop allows, in half hours. A saved one that falls between them stays on offer.
struct AbsorptionPicker: View {
    @Binding var absorptionTime: TimeInterval
    let range: ClosedRange<TimeInterval>

    private var choices: [TimeInterval] {
        let choices = Array(stride(from: range.lowerBound, through: range.upperBound, by: 30 * 60))
        return choices.contains(absorptionTime) ? choices : (choices + [absorptionTime]).sorted()
    }

    var body: some View {
        Picker(NSLocalizedString("Absorption Time", comment: "Accessibility label for the button that explains carb absorption time"), selection: $absorptionTime) {
            ForEach(choices, id: \.self) { Text(MealWords.duration($0)).tag($0) }
        }
    }
}

// MARK: - Editing a saved entry

extension StoredCarbEntry {
    /// Whether the entry is recent enough to edit. After that it can only be deleted: editing leads to a bolus screen
    /// with a recommendation beside the meal's time but not its day, so yesterday's lunch would read as today's.
    func isInEntryWindow(at now: Date = Date()) -> Bool {
        startDate >= now.addingTimeInterval(LoopConstants.maxCarbEntryPastTime)
    }
}

/// Add carbs for an entry already saved, as a sheet. It owns the draft, so the list behind can refresh while it or its
/// bolus screen is open, and closes if Loop stops allowing edits.
struct CarbEntryEditor: View {
    @StateObject private var viewModel: CarbEntryViewModel
    private let provider: LoopHistoryProvider
    private let dismiss: () -> Void

    init(entry: StoredCarbEntry, provider: LoopHistoryProvider, dismiss: @escaping () -> Void) {
        _viewModel = StateObject(wrappedValue: provider.carbEntryViewModel(editing: entry))
        self.provider = provider
        self.dismiss = dismiss
    }

    var body: some View {
        NavigationStack {
            CarbEntryScreen(viewModel: viewModel)
                .environment(\.dismissAction, dismiss)
                .navigationTitle(NSLocalizedString("Edit Carb Entry", comment: "Title of the screen for editing a carb entry from the Logbook"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(NSLocalizedString("Cancel", comment: "Button label for cancel"), action: dismiss)
                    }
                }
        }
        .onAppear(perform: closeIfNotAllowed)
        // Loop posts this from its data queue; SwiftUI faults on publishers that emit off the main thread.
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated).receive(on: RunLoop.main)) { _ in closeIfNotAllowed() }
    }

    private func closeIfNotAllowed() {
        if !provider.allowsCarbEditing { dismiss() }
    }
}

// MARK: - Help

/// A short explanation of one idea, in a sheet that leaves the screen behind in view.
struct CarbHelpSheet: View {
    let title: String
    let text: Text
    /// Loop's three usual speeds as curves, under the explanation of absorption time.
    var showsSpeeds = false

    @Environment(\.dismiss) private var dismiss

    static var absorptionTime: CarbHelpSheet {
        CarbHelpSheet(title: NSLocalizedString("Absorption Time", comment: "Accessibility label for the button that explains carb absorption time"),
                      text: Text("Choose a longer absorption time for larger meals, or those containing fats and proteins. This is only guidance to the algorithm and need not be exact.", comment: "Carb entry section footer text explaining absorption time"),
                      showsSpeeds: true)
    }

    static var carbEffects: CarbHelpSheet {
        CarbHelpSheet(title: NSLocalizedString("Glucose Change Chart", comment: "Title of the help sheet explaining the chart of glucose change from carbs"),
                      text: Text("Observed changes in glucose, subtracting changes modeled from insulin delivery, can be used to estimate carbohydrate absorption.", comment: "Section explaining carb effects chart"))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LoopDesign.Space.s6) {
                    text
                        .font(LoopDesign.Typeface.body)
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsSpeeds { speeds }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(LoopDesign.Space.s4)
            }
            .background(P.surface)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("Close", comment: "Button to close a help sheet"), action: dismiss.callAsFunction)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var speeds: some View {
        let times = LoopCoreConstants.defaultCarbAbsorptionTimes
        return LoopCard {
            ForEach(MealSpeed.allCases, id: \.self) { speed in
                let time = speed.absorptionTime(in: times)
                let curve = CarbsLeftCurve(height: 1, length: time / times.slow)
                HStack(spacing: LoopDesign.Space.s3) {
                    Text("\(speed.title), \(MealWords.duration(time))")
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    curve.area
                        .fill(P.carbs.opacity(0.3))
                        .overlay { curve.stroke(P.carbs, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)) }
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
