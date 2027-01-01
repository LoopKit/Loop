//
//  LiveActivityBottomRowManagerView.swift
//  Loop
//
//  Created by Bastiaan Verhaar on 06/07/2024.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import LoopKitUI
import LoopCore
import SwiftUI

struct LiveActivityBottomRowManagerView: View {
    @Environment(\.presentationMode) var presentationMode: Binding<PresentationMode>
    
    // The maximum items in the bottom row
    private let maxSize = 4
    
    @State var configuration: [BottomRowConfiguration]
    @State private var previousConfiguration: [BottomRowConfiguration]
    @State private var isDirty = false
    
    init() {
        configuration = (UserDefaults.standard.liveActivity ?? LiveActivitySettings()).bottomRowConfiguration
        previousConfiguration = (UserDefaults.standard.liveActivity ?? LiveActivitySettings()).bottomRowConfiguration
    }
    
    var body: some View {
        List {
            Section {
                ForEach($configuration, id: \.self) { item in
                    HStack {
                        if LoopInterfacePreference.useRedesign {
                            removeButton(item.wrappedValue)
                        } else {
                            deleteButton
                                .onTapGesture {
                                    onDelete(item.wrappedValue)
                                    isDirty = configuration != previousConfiguration
                                }
                        }
                        Text(item.wrappedValue.description())
                        Spacer()
                        editBars
                    }
                }
                .onMove(perform: onReorder)
                .deleteDisabled(true)
            } header: {
                if !LoopInterfacePreference.useRedesign { instructions }
            } footer: {
                if LoopInterfacePreference.useRedesign { instructions }
            }
            
            Section {
                Button(action: onSave) {
                    Text(NSLocalizedString("Save", comment: ""))
                }
                .disabled(!isDirty)
                .settingsAction(.primary) { $0.buttonStyle(ActionButtonStyle()).listRowInsets(EdgeInsets()) }
            }
        }
        .onAppear {
            configuration = (UserDefaults.standard.liveActivity ?? LiveActivitySettings()).bottomRowConfiguration
            previousConfiguration = (UserDefaults.standard.liveActivity ?? LiveActivitySettings()).bottomRowConfiguration
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    ForEach(BottomRowConfiguration.all, id: \.self) { item in
                        Button(item.description()) {
                            onAdd(item)
                        }
                    }
                } label: {
                    Label(NSLocalizedString("Add Item", comment: "Label for the menu to add a Lock Screen / CarPlay display item"), systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .disabled(configuration.count >= maxSize)
            }
        }
        .insetGroupedListStyle()
        .settingsPage()
        .navigationBarTitle(Text(NSLocalizedString("Configure Display", comment: "Title for the view to configure the lock screen display")))
    }
    
    private var instructions: some View {
        Text("Display up to 4 items. Display label is in parentheses.", comment: "Indicates the maximum number of items that can be displayed and how the label for each item is shortened.")
    }
    
    private func removeButton(_ item: BottomRowConfiguration) -> some View {
        Button {
            onDelete(item)
            isDirty = configuration != previousConfiguration
        } label: {
            Image(systemName: "minus.circle.fill")
                .font(.title3)
                .foregroundStyle(LoopDesign.Palette.statusCritical)
                .frame(minWidth: 32, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(String(format: NSLocalizedString("Remove %1$@", comment: "VoiceOver label for the button that takes an item off the Live Activity's row. (1: item, e.g. Active Insulin (IOB))"), item.description()))
    }
    
    @ViewBuilder
    private var deleteButton: some View {
        ZStack {
            Color.red
                .clipShape(RoundedRectangle(cornerRadius: 12.5))
                .frame(width: 20, height: 20)
            
            Image(systemName: "minus")
                .foregroundColor(.white)
        }
        .contentShape(Rectangle())
    }
    
    @ViewBuilder
    private var editBars: some View {
        Image(systemName: "line.3.horizontal")
            .foregroundColor(Color(UIColor.tertiaryLabel))
            .font(.title2)
    }
    
    private func onAdd(_ item: BottomRowConfiguration) {
        guard configuration.count < maxSize else { return }
        configuration.append(item)
        isDirty = configuration != previousConfiguration
    }

    private func onSave() {
        var settings = UserDefaults.standard.liveActivity ?? LiveActivitySettings()
        settings.bottomRowConfiguration = configuration
        
        UserDefaults.standard.liveActivity = settings
        NotificationCenter.default.post(name: .LiveActivitySettingsChanged, object: settings)
        
        self.presentationMode.wrappedValue.dismiss()
    }
    
    func onReorder(from: IndexSet, to: Int) {
        withAnimation {
            configuration.move(fromOffsets: from, toOffset: to)
            isDirty = configuration != previousConfiguration
        }
    }
    
    func onDelete(_ item: BottomRowConfiguration) {
        withAnimation {
            _ = configuration.remove(item)
        }
    }
}

#Preview {
    LiveActivityBottomRowManagerView()
}
