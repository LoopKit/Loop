//
//  LiveActivityManagementView.swift
//  Loop
//
//  Created by Bastiaan Verhaar on 04/07/2024.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKitUI
import LoopCore
import HealthKit

struct LiveActivityManagementView: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @StateObject private var viewModel = LiveActivityManagementViewModel()
   
    var body: some View {
        if LoopInterfacePreference.useRedesign {
            redesignedBody
        } else {
            classicBody
        }
    }
    
    private var redesignedBody: some View {
        List {
            Section(header: Text(NSLocalizedString("Lock Screen, Dynamic Island and CarPlay", comment: "Header over the switch for Loop's Live Activity")).settingsHeader()) {
                enabledToggle
            }
            
            Section(header: Text(NSLocalizedString("What it shows", comment: "Header over the choices for what Loop's Live Activity shows")).settingsHeader()) {
                Picker(NSLocalizedString("Mode", comment: "Title for mode live activity toggle"), selection: $viewModel.mode) {
                    ForEach(LiveActivityMode.all, id: \.self) { mode in
                        Text(mode.name()).tag(mode)
                    }
                }
                displayOptions
                configureDisplayLink
            }
        }
        .insetGroupedListStyle()
        .settingsPage()
        .safeAreaInset(edge: .bottom) {
            Button(NSLocalizedString("Save", comment: ""), action: viewModel.save)
                .buttonStyle(.loopAction(.primary))
                .disabled(!viewModel.hasChanges)
                .padding(.horizontal, LoopDesign.Space.s4)
                .padding(.vertical, LoopDesign.Space.s2)
                .background(LoopDesign.Palette.surface)
        }
        .navigationTitle(NSLocalizedString("Live Activity", comment: "Live Activity settings button text"))
    }
    
    private var classicBody: some View {
        VStack {
            List {
                Section(header: Text("Lock Screen / Dynamic Island / CarPlay")) {
                    enabledToggle
                }

                Section(header: Text("Select Lock Screen Display Options")){
                    ExpandableSetting(
                        isEditing: $viewModel.isEditingMode,
                        leadingValueContent: {
                            Text(NSLocalizedString("Mode", comment: "Title for mode live activity toggle"))
                                .foregroundStyle(viewModel.isEditingMode ? .blue : .primary)
                        },
                        trailingValueContent: {
                            Text(viewModel.mode.name())
                                .foregroundStyle(viewModel.isEditingMode ? .blue : .primary)
                        },
                        expandedContent: {
                            Picker(selection: $viewModel.mode.animation(), label: EmptyView()) {
                                ForEach(LiveActivityMode.all, id: \.self) { mode in
                                    Text(mode.name()).tag(mode)
                                }
                            }
                            .pickerStyle(.wheel)
                            .labelsHidden()
                        }
                    )
                }
                
                Section(header: Text("Display Control Options")) {
                    displayOptions
                }
                
                Section(header: Text("Configure Lock Screen / Carplay Row")) {
                    configureDisplayLink
                }
            }
            .animation(.easeInOut, value: UUID())
            .insetGroupedListStyle()
            
            Spacer()
            Button(action: viewModel.save) {
                Text(NSLocalizedString("Save", comment: ""))
            }
            .buttonStyle(ActionButtonStyle())
            .disabled(!viewModel.hasChanges)
            .padding([.bottom, .horizontal])
        }
            .navigationBarTitle(Text(NSLocalizedString("Live activity", comment: "Live activity screen title")))
    }
    
    private var enabledToggle: some View {
        Toggle(NSLocalizedString("Enabled", comment: "Title for enable live activity toggle"), isOn: $viewModel.enabled)
    }
    
    @ViewBuilder
    private var displayOptions: some View {
        Toggle(NSLocalizedString("Display prediction in plot", comment: "Title for prediction line toggle"), isOn: $viewModel.addPredictiveLine)
            .transition(.move(edge: viewModel.mode == .large ? .top : .bottom))
        
        Toggle(NSLocalizedString("Display colors for glucose", comment: "Title for glucose coloring"), isOn: $viewModel.useLimits)
            .transition(.move(edge: viewModel.mode == .large ? .top : .bottom))
        
        if self.viewModel.useLimits {
            let isMmol = self.displayGlucosePreference.unit == .millimolesPerLiter
            TextInput(label: "Upper limit", value: isMmol ? $viewModel.upperLimitChartMmol : $viewModel.upperLimitChartMg)
                .transition(.move(edge: viewModel.useLimits ? .top : .bottom))
            TextInput(label: "Lower limit", value: isMmol ? $viewModel.lowerLimitChartMmol : $viewModel.lowerLimitChartMg)
                .transition(.move(edge: viewModel.useLimits ? .top : .bottom))
        }
    }
    
    private var configureDisplayLink: some View {
        NavigationLink(
            destination: LiveActivityBottomRowManagerView(),
            label: { Text(NSLocalizedString("Configure Display", comment: "")) }
        )
    }
    
    @ViewBuilder
    private func TextInput(label: String, value: Binding<Double>) -> some View {
        HStack {
            Text(NSLocalizedString(label, comment: "no comment"))
            Spacer()
            TextField("", value: value, format: .number)
                .multilineTextAlignment(.trailing)
            Text(self.displayGlucosePreference.unit.localizedShortUnitString)
        }
    }
}
