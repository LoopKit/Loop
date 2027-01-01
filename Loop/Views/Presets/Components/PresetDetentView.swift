//
//  PresetDetentView.swift
//  Loop
//
//  Created by Cameron Ingham on 12/11/24.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import LoopKit
import LoopKitUI
import SwiftUI
import LoopCore

/// What can be done with a preset now, and what doing it changes. The classic sheet and the redesign's both ask here,
/// so they can't come to different answers.
struct PresetControl {
    enum Operation {
        case start
        case end
    }

    enum StartBlocker {
        case anotherPresetIsOn
        /// Pre-meal only changes the target, which does nothing in open loop.
        case closedLoopIsOff
    }

    let preset: SelectablePreset
    let activeOverride: TemporaryScheduleOverride?
    let settings: StoredSettings

    var operation: Operation? {
        if activeOverride?.presetId == preset.id {
            return .end
        } else if case .custom(let temporaryPreset) = preset,
            !settings.overridePresets.contains(where: { $0.id == temporaryPreset.id })
        {
            // if a custom preset is not saved, it is single use and cannot start again
            return nil
        } else {
            return .start
        }
    }

    var startBlocker: StartBlocker? {
        if let activeOverride, activeOverride.presetId != preset.id {
            return .anotherPresetIsOn
        }
        if preset.isPreMeal && settings.dosingEnabled == false {
            return .closedLoopIsOff
        }
        return nil
    }

    var canChangeEndTime: Bool {
        operation == .end && preset.duration != .untilCarbsEntered
    }

    /// The basal rate, carb ratio and sensitivity Loop works with while the preset is on.
    static func impact(insulinNeedsScaleFactor: Double, therapySettings: TherapySettings, roundBasalRate: ((Double) -> Double)?) -> TherapySettings.InsulinMultiplierImpact {
        var settingsImpact = therapySettings.impact(for: insulinNeedsScaleFactor)
        guard let basalRate = settingsImpact.basalRate,
              let roundBasalRate
        else {
            return settingsImpact
        }

        settingsImpact.basalRate = LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: roundBasalRate(basalRate.doubleValue(for: .internationalUnitsPerHour)))
        return settingsImpact
    }

    /// For a preset that raises insulin so much that Loop also raises the target. (limit: with its unit, e.g. 6.1 mmol/L)
    static func highInsulinNeedsWarning(for operation: Operation?, appName: String, limit: String) -> String {
        switch operation {
        case .start:
            String(format: NSLocalizedString("%1$@ will set your correction range to %2$@ or higher when this preset is enabled.", comment: "The format string for the high insulin needs preset warning text on the preset detent screen when starting a preset. (1: app name)(2: glucose value with unit)"), appName, limit)
        case .end:
            String(format: NSLocalizedString("%1$@ has set your correction range to %2$@ or higher.", comment: "The format string for the high insulin needs preset warning text on the preset detent screen when stopping a preset. (1: app name)(2: glucose value with unit)"), appName, limit)
        default:
            ""
        }
    }
}

struct PresetDetentView: View {

    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.settingsManager) private var settingsManager
    @Environment(\.temporaryPresetsManager) private var temporaryPresetsManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appName) private var appName

    let preset: SelectablePreset
    let roundBasalRate: ((Double) -> Double)?
    let didTapEdit: () -> Void

    private var control: PresetControl {
        PresetControl(preset: preset, activeOverride: temporaryPresetsManager.activeOverride, settings: settingsManager.settings)
    }

    var operation: PresetControl.Operation? { control.operation }
    
    @ViewBuilder
    private var subtitle: some View {
        Group {
            switch operation {
            case .start:
                HStack {
                    if preset.isScheduled {
                        Text(Image(systemName: "alarm"))
                            .font(.footnote)
                            .foregroundColor(.carbs)
                            .accessibilityLabel(Text("Scheduled reminder"))
                    }
                    Text("Duration: \(preset.duration.localizedTitle)")
                }
            case .end:
                if let activeOverride = temporaryPresetsManager.activeOverride {
                    if activeOverride.presetId == preset.id {
                        switch activeOverride.duration {
                        case .finite:
                            let endTimeText = DateFormatter.localizedString(from: activeOverride.activeInterval.end, dateStyle: .none, timeStyle: .short)
                            Text(String(format: NSLocalizedString("on until %@", comment: "The format for the description of a custom preset end date"), endTimeText))
                                .accessibilityIdentifier("text_PresetActionSheetActiveOn")
                        case .indefinite:
                            EmptyView()
                        }
                    } else {
                        let startTimeText = DateFormatter.localizedString(from: activeOverride.startDate, dateStyle: .none, timeStyle: .short)
                        Text(String(format: NSLocalizedString("starting at %@", comment: "The format for the description of a custom preset start date"), startTimeText))
                    }
                }
            default:
                EmptyView()
            }
        }
        .font(.subheadline)
    }
    
    @ViewBuilder
    var actionArea: some View {
        VStack(spacing: 12) {
            switch operation {
            case .start:
                Button("Start Preset") {
                    temporaryPresetsManager.startPreset(preset)
                    dismiss()
                }
                .buttonStyle(ActionButtonStyle())
                .disabled(control.startBlocker != nil)
                .accessibilityIdentifier("button_startPreset")
            case .end:
                Button("End Preset") {
                    temporaryPresetsManager.clearOverride()
                    dismiss()
                }
                .buttonStyle(ActionButtonStyle(.destructive))
                .accessibilityIdentifier("button_endPreset")
                
                if control.canChangeEndTime {
                    NavigationLink("Adjust Preset Duration") {
                        EditPresetDurationView()
                    }
                    .buttonStyle(ActionButtonStyle(.tertiary))
                    .accessibilityIdentifier("button_adjustPresetDuration")
                }
            default:
                EmptyView()
            }
            
            Button("Close") {
                dismiss()
            }
            .tint(.accentColor)
            .fontWeight(.semibold)
            .accessibilityIdentifier("button_close")
        }
    }
    
    @State var sheetContentHeight: Double = 0

    var settingsImpact: TherapySettings.InsulinMultiplierImpact {
        PresetControl.impact(insulinNeedsScaleFactor: preset.insulinNeedsScaleFactor, therapySettings: settingsManager.therapySettings, roundBasalRate: roundBasalRate)
    }

    var highInsulinNeedsWarningText: String {
        PresetControl.highInsulinNeedsWarning(for: operation, appName: appName, limit: displayGlucosePreference.format(TemporaryScheduleOverride.highInsulinNeedsMitigationCorrectionRangeLimit))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                VStack(spacing: 16) {
                    VStack(spacing: 4) {
                        preset.title(font: .title2, iconSize: 20)
                        subtitle
                    }
                    
                    if operation == .start {
                        Button {
                            didTapEdit()
                        } label: {
                            Group {
                                Text(Image(systemName: "pencil")) + Text(" ") + Text("Edit Preset")
                            }
                            .font(.subheadline)
                        }
                        .tint(.accentColor)
                        .padding(.bottom, -8)
                        .accessibilityIdentifier("button_EditPreset")
                    }
                }
                
                Divider()
                
                PresetStatsView(
                    insulinMultiplier: preset.insulinNeedsScaleFactor,
                    correctionRange: preset.correctionRange,
                    guardrail: settingsManager.correctionRangeGuardrailForPreset(preset),
                    therapySettingsImpactDisplayState: operation == .end ? .show(settingsImpact) : .hide,
                    isScheduled: false,
                    isActive: temporaryPresetsManager.activePreset?.id == preset.id,
                    effectiveCorrectionRange: temporaryPresetsManager.effectiveCorrectionRange
                )
                .padding(.horizontal)

                if case let .activity(activityPreset) = preset, !activityPreset.isModifiedFromDefault {
                    Text("\(Image(systemName: "checkmark.seal.fill")) Recommended starting values")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 4)
                }

                if preset.veryHighInsulinNeeds {
                    WarningPanel {
                        Text(highInsulinNeedsWarningText)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                actionArea
            }
            .toolbar(.hidden)
            .padding(.top)
            .padding(16)
            .readContentHeight(to: $sheetContentHeight)
        }
        .sheetDetent(height: sheetContentHeight)
    }
}

extension SelectablePreset {
    func title(font: Font, iconSize: Double) -> some View {
        HStack(spacing: 6) {
            if let icon, !icon.isEmpty {
                PresetSymbolView(icon)
            }

            Text(name)
                .font(font)
                .fontWeight(.semibold)
        }
    }
}
