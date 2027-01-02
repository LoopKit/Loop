//
//  PresetsScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

/// Starting the right preset, or ending the one that is on.
///
/// The list is one chart: every row draws its insulin and target on the same two scales, over what is usual, so presets
/// can be compared without reading their labels. While a preset is on, how it is going comes first.
struct PresetsScreen: View {
    private enum Route: Hashable {
        case history
    }

    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var trainingCompletion = PresetsTrainingCompletion(allowDebugFeatures: FeatureFlags.allowDebugFeatures)
    @State private var activeSheet: ActiveSheet?
    @State private var isCreating = false
    @State private var isTrainingNeeded = false

    // The same settings as the classic screen's sort menu.
    @AppStorage("presetsSortAscending") private var sortAscending = true
    @AppStorage("presetsSortOrder") private var sortOption: PresetSortOption = .name

    let roundBasalRate: ((Double) -> Double)?
    let carbStore: CarbStore
    let doseStore: DoseStore
    let glucoseStore: GlucoseStore
    let trainingContent: [MediaContent]
    let automationHistory: () -> [AutomationHistoryEntry]

    private var unit: GlucoseUnitStyle { GlucoseUnitStyle(unit: displayGlucosePreference.unit) }

    private var presets: [SelectablePreset] {
        sortOption.sorted(
            temporaryPresetsManager.listedPresets.filter { $0.id != temporaryPresetsManager.activeOverride?.presetId },
            descending: !sortAscending,
            lastUsed: lastUsed
        )
    }

    /// Read each time, so a preset moves to the top of Last Used as soon as it has been used.
    private func lastUsed(_ id: String) -> Date? {
        temporaryPresetsManager.presetHistory.recentEvents.map(\.override).filter { $0.presetId == id }.map(\.startDate).max()
    }

    private func effect(of preset: SelectablePreset) -> PresetEffect {
        PresetEffect(preset.createOverride(), usualTarget: settingsManager.scheduledCorrectionRange, guardrail: settingsManager.correctionRangeGuardrailForPreset(preset))
    }

    var body: some View {
        NavigationStack {
            List {
                if let override = temporaryPresetsManager.activeOverride {
                    running(override)
                }
                list
                more
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(P.surface)
            .navigationTitle(Text("Presets", comment: "Presets screen title"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(NSLocalizedString("Done", comment: "Button that closes the Presets screen")) { dismiss() }
                        .bold()
                        .accessibilityIdentifier("button_done")
                }
            }
            .navigationDestination(for: Route.self) { _ in
                PresetHistoryScreen(temporaryPresetsManager: temporaryPresetsManager, glucoseStore: glucoseStore, carbStore: carbStore, doseStore: doseStore, automationHistory: automationHistory)
            }
        }
        .animation(.default, value: temporaryPresetsManager.activeOverride)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .presetDetent(let preset):
                PresetSheet(preset: preset, roundBasalRate: roundBasalRate, glucoseStore: glucoseStore) {
                    activeSheet = .editPreset(preset)
                }
            case .editPreset(let preset):
                EditPresetSheet(preset: preset, trainingCompletion: trainingCompletion, trainingContent: trainingContent)
            case .training:
                PresetsTrainingView(trainingCompletionConfiguration: .trainingCompletion(trainingCompletion), trainingContent: trainingContent)
            }
        }
        .sheet(isPresented: $isCreating) { CreatePresetSheet() }
        .alert(Text("Training Required for New Presets", comment: "Preset training needed alert title"), isPresented: $isTrainingNeeded) {
            Button(NSLocalizedString("Close", comment: "Preset training needed alert cancel button"), role: .cancel) {}
            Button(NSLocalizedString("Start Required Training", comment: "CPreset training needed alert start training button")) { activeSheet = .training() }
        } message: {
            Text("To create a new preset, you must complete the required training.", comment: "Preset training needed alert message")
        }
        .onChange(of: temporaryPresetsManager.showsActivityPresets, initial: true) { _, showsActivityPresets in
            trainingCompletion.exerciseRequired = showsActivityPresets
        }
    }

    // MARK: The preset that is on

    @ViewBuilder
    private func running(_ override: TemporaryScheduleOverride) -> some View {
        let preset = override.createPreset()
        let detail = RunningPreset(override: override, roundBasalRate: roundBasalRate, glucoseStore: glucoseStore)
            .padding(.vertical, LoopDesign.Space.s1)
        Section {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
                HStack(spacing: LoopDesign.Space.s3) {
                    PresetIcon(symbol: preset.icon)
                    Text(preset.name)
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                        .accessibilityAddTraits(.isHeader)
                }
                RunningPresetHeadline(override: override)
                if !typeSize.isAccessibilitySize { detail }
            }
            .padding(.vertical, LoopDesign.Space.s1)
        }
        .listSectionSpacing(LoopDesign.Space.s3)
        Section {
            RunningPresetActions(override: override, confirmsEnding: true)
                .id(override.syncIdentifier)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
        // At the largest sizes the chart would push the buttons off the screen.
        if typeSize.isAccessibilitySize {
            Section { detail }
        }
    }

    // MARK: The list

    private var list: some View {
        let rows = presets.map { (preset: $0, effect: effect(of: $0)) }
        let scale = PresetScale(rows.map(\.effect))
        return Section {
            ForEach(rows, id: \.preset.id) { row in
                Button { activeSheet = .presetDetent(row.preset) } label: {
                    PresetRow(preset: row.preset, effect: row.effect, scale: scale, unit: unit)
                }
                .accessibilityIdentifier("button_Preset\(row.preset.name)")
            }
            if rows.isEmpty && temporaryPresetsManager.activeOverride == nil {
                Text(NSLocalizedString("No presets yet. A preset changes your insulin and target for a while: for exercise, when you're ill or before a meal.", comment: "On the Presets screen when there are no presets"))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
            }
            Button {
                if trainingCompletion.isComplete { isCreating = true } else { isTrainingNeeded = true }
            } label: {
                moreRow(NSLocalizedString("Create new preset", comment: "Button on the Presets screen"), symbol: "plus",
                        detail: trainingCompletion.isComplete ? nil : NSLocalizedString("Needs the training first", comment: "Under the button that creates a preset, until the training is finished"))
            }
            .accessibilityIdentifier("button_CreateNewPreset")
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(NSLocalizedString("All presets", comment: "Heading over the list on the Presets screen"))
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                        .accessibilityIdentifier("text_AllPresets")
                    Spacer()
                    if rows.count > 1 { sortMenu }
                }
                if !rows.isEmpty {
                    ChartLegend(items: [
                        LegendItem(swatch: .solid(P.insulin), label: NSLocalizedString("Insulin", comment: "Key on the Presets screen: the orange bar is how much insulin a preset plans for")),
                        LegendItem(swatch: .solid(P.glucose), label: String(format: NSLocalizedString("Target, %1$@", comment: "Key on the Presets screen: the blue bar is what a preset aims for. (1: glucose unit)"), unit.unitName)),
                        LegendItem(swatch: .solid(PresetGrey.usual), label: NSLocalizedString("Your usual", comment: "Key on the Presets screen: the grey bars are the person's usual insulin and target")),
                    ])
                    .padding(.bottom, LoopDesign.Space.s2)
                }
            }
            .textCase(nil)
            .padding(.horizontal, -LoopDesign.Space.s1)
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker(NSLocalizedString("Sort By", comment: "Title of the sort options on the Presets screen"), selection: $sortOption) {
                ForEach(PresetSortOption.allCases, id: \.self) { Text($0.description) }
            }
            Picker(NSLocalizedString("Order", comment: "Title of the sort direction on the Presets screen"), selection: $sortAscending) {
                Text(sortOption == .name
                     ? NSLocalizedString("A to Z", comment: "Sort direction on the Presets screen")
                     : NSLocalizedString("Newest first", comment: "Sort direction on the Presets screen")).tag(true)
                Text(sortOption == .name
                     ? NSLocalizedString("Z to A", comment: "Sort direction on the Presets screen")
                     : NSLocalizedString("Oldest first", comment: "Sort direction on the Presets screen")).tag(false)
            }
        } label: {
            Label(sortOption.description, systemImage: "arrow.up.arrow.down")
                .font(LoopDesign.Typeface.footnote.weight(.semibold))
                .foregroundStyle(P.accentInk)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(NSLocalizedString("Sort By", comment: "Title of the sort options on the Presets screen"))
        .accessibilityValue(sortOption.description)
    }

    // MARK: Everything else

    private var more: some View {
        Section {
            NavigationLink(value: Route.history) {
                moreRow(NSLocalizedString("What happened last time", comment: "Row on the Presets screen that opens the performance history of presets"), symbol: "chart.xyaxis.line")
            }
            Button { activeSheet = .training() } label: {
                moreRow(trainingTitle, symbol: "book")
            }
            Toggle(isOn: Binding(
                get: { temporaryPresetsManager.showsActivityPresets },
                set: { newValue in withAnimation { temporaryPresetsManager.showsActivityPresets = newValue } }
            )) {
                moreRow(NSLocalizedString("Show activity presets", comment: "Title of the toggle that shows or hides the built-in activity presets"), symbol: "figure.run")
            }
            .accessibilityIdentifier("toggle_ShowActivityPresets")
        } footer: {
            Text(PresetsView.activityPresetsFooter)
        }
    }

    private var trainingTitle: String {
        if trainingCompletion.isComplete {
            return NSLocalizedString("Learning Hub", comment: "Row on the Presets screen that opens the finished training again")
        }
        return trainingCompletion.completedChapters[.customizingPresets] == true
            ? NSLocalizedString("Resume the training", comment: "Row on the Presets screen that opens the training part way through")
            : NSLocalizedString("Start the training", comment: "Row on the Presets screen that opens the training")
    }

    private func moreRow(_ title: String, symbol: String, detail: String? = nil) -> some View {
        HStack(spacing: LoopDesign.Space.s3) {
            PresetIcon(symbol: .systemImage(symbol))
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(LoopDesign.Typeface.body)
                    .foregroundStyle(P.ink)
                if let detail {
                    Text(detail)
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
            }
        }
        .frame(minHeight: 32)
    }
}

/// One preset in the list. Its bars share a scale with every other row.
private struct PresetRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    let preset: SelectablePreset
    let effect: PresetEffect
    let scale: PresetScale
    let unit: GlucoseUnitStyle

    var body: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: LoopDesign.Space.s2))
            layout {
                HStack(spacing: LoopDesign.Space.s3) {
                    PresetIcon(symbol: preset.icon)
                    Text(preset.name)
                        .font(LoopDesign.Typeface.headline)
                        .foregroundStyle(P.ink)
                        .multilineTextAlignment(.leading)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                HStack(spacing: LoopDesign.Space.s1) {
                    if preset.isScheduled {
                        Image(systemName: "alarm")
                    }
                    Text(length)
                }
                .font(LoopDesign.Typeface.footnote)
                .foregroundStyle(P.inkMuted)
            }
            PresetLanes(effect: effect, scale: scale, unit: unit)
        }
        .padding(.vertical, LoopDesign.Space.s1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([preset.name, effect.spoken(unit: unit), preset.duration.accessibilityLabel, preset.isScheduled ? NSLocalizedString("Scheduled reminder", comment: "VoiceOver: a preset has a reminder to start it") : nil]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private var length: String {
        if case .duration(let duration) = preset.duration { return LoopFormat.duration(duration) }
        return preset.duration.localizedTitle
    }
}
