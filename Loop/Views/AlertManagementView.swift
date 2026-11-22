//
//  AlertManagementView.swift
//  Loop
//
//  Created by Nathaniel Hamming on 2022-09-09.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopCore
import LoopKit
import LoopKitUI
import HealthKit

struct AlertManagementView: View {
    @Environment(\.appName) private var appName
    @Environment(\.guidanceColors) private var guidanceColors

    @ObservedObject private var checker: AlertPermissionsChecker
    @ObservedObject private var alertMuter: AlertMuter
    private let glucoseAlertManager: GlucoseAlertManager?
    private let alertStore: AlertStore?

    enum Sheet: Hashable, Identifiable {
        case durationSelection
        case confirmation(resumeDate: Date)
        
        var id: Int {
            hashValue
        }
    }
    
    @State private var sheet: Sheet?
    @State private var durationSelection: TimeInterval?
    @State private var durationWasSelection: Bool = false

    private var formatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute]
        return formatter
    }()

    private var formattedSelectedDuration: Binding<String> {
        Binding(
            get: { formatter.string(from: alertMuter.configuration.duration)! },
            set: { newValue in
                guard let selectedDurationIndex = AlertMuter.allowedDurations.compactMap({ formatter.string(from: $0) }).firstIndex(of: newValue)
                else { return }
                DispatchQueue.main.async {
                    // avoid publishing during view update
                    alertMuter.configuration.startTime = Date()
                    alertMuter.configuration.duration = AlertMuter.allowedDurations[selectedDurationIndex]
                }
            }
        )
    }
    
    private var missedMealNotificationsEnabled: Binding<Bool> {
        Binding(
            get: { UserDefaults.standard.missedMealNotificationsEnabled },
            set: { enabled in
                UserDefaults.standard.missedMealNotificationsEnabled = enabled
            }
        )
    }

    public init(checker: AlertPermissionsChecker,
                alertMuter: AlertMuter = AlertMuter(),
                glucoseAlertManager: GlucoseAlertManager? = nil,
                alertStore: AlertStore? = nil) {
        self.checker = checker
        self.alertMuter = alertMuter
        self.glucoseAlertManager = glucoseAlertManager
        self.alertStore = alertStore
    }

    var body: some View {
        List {
            if LoopInterfacePreference.useRedesign {
                redesignedSections
            } else {
                alertPermissionsSection
                muteAlertsSection
                if let glucoseAlertManager {
                    glucoseAlertsSection(manager: glucoseAlertManager)
                }
                if FeatureFlags.missedMealNotifications {
                    missedMealAlertSection
                }
                if let alertStore {
                    historySection(alertStore: alertStore)
                }
                supportSection
            }
        }
        .settingsPage()
        .navigationTitle(NSLocalizedString("Alert Management", comment: "Title of alert management screen"))
    }

    /// While sounds are muted, that comes first. Otherwise the alerts do, and muting them waits below.
    @ViewBuilder
    private var redesignedSections: some View {
        if alertMuter.configuration.shouldMute {
            Section { muteAlertsSummary }
            Section { unmuteAlertsButton }
        }

        Section {
            if let glucoseAlertManager {
                NavigationLink(destination: GlucoseAlertSettingsView(manager: glucoseAlertManager, permissionsChecker: checker)) {
                    SettingsRow(symbol: "drop.fill", title: NSLocalizedString("Glucose Alerts", comment: "A link in the alert management screen that takes the user to the glucose alert settings view."),
                                notes: AlertState.glucoseNotes(glucoseAlertManager.activeConfiguration(), isFromCGM: !glucoseAlertManager.effectiveLoopAlertsEnabled))
                }
                .accessibilityIdentifier("alertManagementGlucoseAlerts")
            }
            NavigationLink(destination: NotificationsCriticalAlertPermissionsView(mode: .flow, checker: checker)) {
                SettingsRow(symbol: "iphone", title: NSLocalizedString("iOS Permissions", comment: "iOS Permissions button text"),
                            notes: AlertState.permissionNotes(checker.notificationCenterSettings),
                            warningIdentifier: "settingsViewAlertManagementAlertPermissionsAlertWarning")
            }
        }

        if FeatureFlags.missedMealNotifications {
            Section(footer: Text(missedMealDescription)) {
                SettingsToggle(symbol: "fork.knife", title: missedMealTitle, isOn: missedMealNotificationsEnabled)
            }
        }

        if !alertMuter.configuration.shouldMute {
            Section(footer: Text(muteAlertsDescription)) { muteAlertsButton }
        }

        Section {
            if let alertStore {
                NavigationLink(destination: AlertHistoryView(alertStore: alertStore)) {
                    SettingsRow(symbol: "clock.arrow.circlepath", title: NSLocalizedString("Alert History", comment: "Alert history navigation link label"))
                }
                .accessibilityIdentifier("alertManagementAlertHistory")
            }
            NavigationLink(destination: HowMuteAlertWorkView()) {
                SettingsRow(symbol: "questionmark", title: NSLocalizedString("Learn more about Alerts", comment: "Link to learn more about alerts"))
            }
        }
    }

    private func historySection(alertStore: AlertStore) -> some View {
        Section(header: Text("History").textCase(nil)) {
            NavigationLink(destination: AlertHistoryView(alertStore: alertStore)) {
                HStack {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.tint)
                    Text("Alert History", comment: "Alert history navigation link label")
                }
                .accessibilityIdentifier("alertManagementAlertHistory")
            }
        }
    }

    private func glucoseAlertsSection(manager: GlucoseAlertManager) -> some View {
        Section(header: Text("Glucose").textCase(nil)) {
            NavigationLink(destination: GlucoseAlertSettingsView(manager: manager, permissionsChecker: checker)) {
                HStack {
                    Image(systemName: "drop.fill")
                        .foregroundStyle(.tint)
                    Text("Glucose Alerts")
                }
                .accessibilityIdentifier("alertManagementGlucoseAlerts")
            }
        }
    }

    private var alertPermissionsSection: some View {
        Section(header: Text("iOS").textCase(nil)) {
            NavigationLink(destination:
                            NotificationsCriticalAlertPermissionsView(mode: .flow, checker: checker))
            {
                HStack {
                    Text(NSLocalizedString("iOS Permissions", comment: "iOS Permissions button text"))
                    if checker.showWarning ||
                        checker.notificationCenterSettings.scheduledDeliveryEnabled {
                        Spacer()
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.critical)
                            .accessibilityIdentifier("settingsViewAlertManagementAlertPermissionsAlertWarning")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var muteAlertsSection: some View {
        Section(
            header: Text(String(format: "%1$@", appName)),
            footer: !alertMuter.configuration.shouldMute ? Text(muteAlertsDescription) : nil
        ) {
            if !alertMuter.configuration.shouldMute {
                muteAlertsButton
            } else {
                unmuteAlertsButton
                    .listRowSeparator(.visible, edges: .bottom)
                muteAlertsSummary
            }
        }
    }
    
    private var muteAlertsDescription: String {
        String(format: NSLocalizedString("Temporarily silence all sounds from %1$@, including sounds for all critical alerts such as Urgent Low, Sensor Fail, Pump Expiration and others.", comment: ""), appName)
    }

    private var muteAlertsButton: some View {
        Button {
            if !alertMuter.configuration.shouldMute {
                sheet = .durationSelection
            }
        } label: {
            HStack(spacing: 12) {
                Spacer()
                Text(NSLocalizedString("Mute All App Sounds", comment: "Label for button to mute all app sounds"))
                    .fontWeight(.semibold)
                Spacer()
            }
            .padding(.vertical, inRedesign(0, classic: 8))
        }
        .settingsAction(.quiet) { $0 }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .durationSelection:
                DurationSheet(
                    allowedDurations: AlertMuter.allowedDurations,
                    duration: $durationSelection,
                    durationWasSelected: $durationWasSelection,
                    criticalAlertsEnabled: FeatureFlags.criticalAlertsEnabled
                )
            case .confirmation(let resumeDate):
                ConfirmationSheet(resumeDate: resumeDate)
            }
        }
        .onChange(of: durationWasSelection) {
            if durationWasSelection, let durationSelection, let durationSelectionString = formatter.string(from: durationSelection) {
                sheet = .confirmation(resumeDate: Date().addingTimeInterval(durationSelection))
                formattedSelectedDuration.wrappedValue = durationSelectionString
                self.durationSelection = nil
                self.durationWasSelection = false
            }
        }
    }
    
    private var unmuteAlertsButton: some View {
        Button(action: alertMuter.unmuteAlerts) {
            Group {
                Text(Image(systemName: "speaker.slash.fill"))
                    .foregroundColor(inRedesign(LoopDesign.Palette.onFill, classic: guidanceColors.critical))
                + Text("  ")
                + Text(NSLocalizedString("Tap to Unmute All App Sounds", comment: "Label for button to unmute all app sounds"))
                    .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
            .padding(inRedesign(0, classic: 8))
        }
        .settingsAction(.primary) { $0 }
    }
    
    private var muteAlertsSummary: some View {
        VStack(spacing: 12) {
            HStack {
                Text(NSLocalizedString("Muted until", comment: "Label for when mute alert will end"))
                    .font(inRedesign(.headline, classic: nil))
                Spacer()
                Text(alertMuter.formattedEndTime)
                    .font(inRedesign(LoopDesign.Typeface.statValueSmall, classic: nil))
                    .foregroundColor(inRedesign(LoopDesign.Palette.ink, classic: .secondary))
            }
            
            Text("All app sounds, including sounds for all critical alerts such as Urgent Low, Sensor Fail, Pump Expiration, and others will NOT sound.", comment: "Warning label that all alerts will not sound")
                .font(inRedesign(.subheadline, classic: .footnote))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .listRowBackground(inRedesign(LoopDesign.Palette.statusCritical.opacity(0.16), classic: nil))
    }

    private var missedMealTitle: String {
        NSLocalizedString("Missed Meal Notifications", comment: "Title for missed meal notifications toggle")
    }

    private var missedMealDescription: String {
        NSLocalizedString("When enabled, Loop can notify you when it detects a meal that wasn't logged.", comment: "Description of missed meal notifications.")
    }
    
    private var missedMealAlertSection: some View {
        Section(footer: DescriptiveText(label: missedMealDescription)) {
            Toggle(missedMealTitle, isOn: missedMealNotificationsEnabled)
        }
    }
    
    @ViewBuilder
    private var supportSection: some View {
        Section(
            header: SectionHeader(label: NSLocalizedString("Support", comment: "Section title for Support")).padding(.leading, -16).padding(.bottom, 4),
            footer: Text(String(format: "Frequently asked questions about alerts from iOS and %1$@.", appName))) {
                NavigationLink {
                    HowMuteAlertWorkView()
                } label: {
                    Text("Learn more about Alerts", comment: "Link to learn more about alerts")
                }

        }
    }
}

extension UserDefaults {
    private enum Key: String {
        case missedMealNotificationsEnabled = "com.loopkit.Loop.MissedMealNotificationsEnabled"
    }
    
    var missedMealNotificationsEnabled: Bool {
        get {
            return object(forKey: Key.missedMealNotificationsEnabled.rawValue) as? Bool ?? false
        }
        set {
            set(newValue, forKey: Key.missedMealNotificationsEnabled.rawValue)
        }
    }
}

struct AlertManagementView_Previews: PreviewProvider {
    static var previews: some View {
        AlertManagementView(checker: AlertPermissionsChecker(), alertMuter: AlertMuter())
    }
}
