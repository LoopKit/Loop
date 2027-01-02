//
//  NotificationsCriticalAlertPermissionsView.swift
//  LoopUI
//
//  Created by Rick Pasetto on 6/11/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import LoopKitUI
import SwiftUI

public struct NotificationsCriticalAlertPermissionsView: View {
    @Environment(\.dismissAction) private var dismiss
    @Environment(\.appName) private var appName

    private let backButtonText: String
    @ObservedObject private var checker: AlertPermissionsChecker

    // TODO: This screen is used in both the 'old Settings UI' and the 'new Settings UI'.  This is temporary.
    // In the old UI, it is a "top level" navigation view.  In the new UI, it is just part of the "flow".  This
    // enum tries to make this clear, for now.
    public enum PresentationMode {
        case topLevel, flow
    }
    private let mode: PresentationMode
    
    public init(backButtonText: String = "", mode: PresentationMode = .topLevel, checker: AlertPermissionsChecker) {
        self.backButtonText = backButtonText
        self.checker = checker
        self.mode = mode
    }
    
    public var body: some View {
        switch mode {
        case .flow: content()
        case .topLevel: navigationContent()
        }
    }
    
    private func navigationContent() -> some View {
        return NavigationView {
            content()
        }
    }
    
    private func content() -> some View {
        List {
            Section(footer: DescriptiveText(label: String(format: NSLocalizedString("""
                Notifications give you important %1$@ app information without requiring you to open the app.
                
                Keep these turned ON in your phone’s settings to ensure you receive %1$@ Notifications, Critical Alerts, and Time Sensitive Notifications.
                """, comment: "Alert Permissions descriptive text (1: app name)"), appName)))
            {
                if !LoopInterfacePreference.useRedesign {
                    manageNotifications
                }
                notificationsEnabledStatus
                if !checker.notificationCenterSettings.notificationsDisabled {
                    notificationDelivery
                }
                if FeatureFlags.criticalAlertsEnabled {
                    criticalAlertsStatus
                } else {
                    if CriticalAlertAlarmScheduler.alarmsAuthorized != nil {
                        alarmsStatus
                    }
                    criticalAlertsNotAvailable
                    requestCriticalAlertsLink
                }
                if !checker.notificationCenterSettings.notificationsDisabled {
                    timeSensitiveStatus
                }
            }
            if LoopInterfacePreference.useRedesign {
                Section {
                    Button(NSLocalizedString("Manage iOS Permissions", comment: "Manage Permissions in Settings button text"), action: AlertPermissionsChecker.gotoSettings)
                        .settingsAction(.primary) { $0 }
                }
            } else {
                // "Get help" has no page to open yet, so the redesign leaves it out.
                notificationAndCriticalAlertPermissionSupportSection
            }
        }
        .settingsPage()
        .insetGroupedListStyle()
        .navigationBarTitle(Text(NSLocalizedString("iOS Permissions", comment: "Notification & Critical Alert Permissions screen title")))
    }
}

extension NotificationsCriticalAlertPermissionsView {
        
    @ViewBuilder
    private func onOff(_ val: Bool) -> some View {
        if val {
            Text("On", comment: "Notification Setting Status is On")
        } else {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(inRedesign(LoopDesign.Palette.statusCritical, classic: .critical))
                Text("Off", comment: "Notification Setting Status is Off")
            }
        }
    }
    
    private var manageNotifications: some View {
        Button( action: { AlertPermissionsChecker.gotoSettings() } ) {
            HStack {
                Text(NSLocalizedString("Manage iOS Permissions", comment: "Manage Permissions in Settings button text"))
                Spacer()
                Image(systemName: "chevron.right").foregroundColor(.gray).font(.footnote)
            }
        }
        .accentColor(.primary)
    }
    
    private var notificationsStatusIdentifier: String {
        !checker.notificationCenterSettings.notificationsDisabled ? "settingsViewAlertManagementAlertPermissionsNotificationsEnabled" : "settingsViewAlertManagementAlertPermissionsNotificationsDisabled"
    }
    
    private var notificationsEnabledStatus: some View {
        HStack {
            Text("Notifications", comment: "Notifications Status text")
            Spacer()
            onOff(!checker.notificationCenterSettings.notificationsDisabled)
                .accessibilityIdentifier(notificationsStatusIdentifier)
        }
    }
    
    private var criticalAlertsStatusIdentifier: String {
        !checker.notificationCenterSettings.criticalAlertsDisabled ? "settingsViewAlertManagementAlertPermissionsCriticalAlertsEnabled" : "settingsViewAlertManagementAlertPermissionsCriticalAlertsDisabled"
    }
        
    private var alarmsStatus: some View {
        HStack {
            Text("Alarms", comment: "Alarms permission status text")
            Spacer()
            onOff(!checker.notificationCenterSettings.alarmsDisabled)
                .accessibilityIdentifier(!checker.notificationCenterSettings.alarmsDisabled ? "settingsViewAlertManagementAlertPermissionsAlarmsEnabled" : "settingsViewAlertManagementAlertPermissionsAlarmsDisabled")
        }
    }

    /// Placeholder until the walkthrough lives on loopdocs; swap the URL, nothing else.
    private static let requestCriticalAlertsURL = URL(string: "https://loopkit.github.io/loopdocs/")!

    private var criticalAlertsNotAvailable: some View {
        HStack {
            Text("Critical Alerts", comment: "Critical Alerts Status text")
            Spacer()
            Text("Not Available", comment: "Critical Alerts status when the app was built without the entitlement")
                .foregroundColor(.secondary)
        }
    }

    private var requestCriticalAlertsLink: some View {
        Button(action: { UIApplication.shared.open(Self.requestCriticalAlertsURL) }) {
            HStack {
                Text(NSLocalizedString("How to request Critical Alerts", comment: "Button text linking to instructions for requesting the Critical Alerts entitlement from Apple"))
                Spacer()
                Image(systemName: "arrow.up.right.square").foregroundColor(.gray).font(.footnote)
            }
        }
    }

    private var criticalAlertsStatus: some View {
        HStack {
            Text("Critical Alerts", comment: "Critical Alerts Status text")
            Spacer()
            onOff(!checker.notificationCenterSettings.criticalAlertsDisabled)
                .accessibilityIdentifier(criticalAlertsStatusIdentifier)
        }
    }

    @available(iOS 15.0, *)
    private var timeSensitiveStatus: some View {
        HStack {
            Text("Time Sensitive Notifications", comment: "Time Sensitive Status text")
            Spacer()
            onOff(!checker.notificationCenterSettings.timeSensitiveDisabled)
        }
    }
    
    @available(iOS 15.0, *)
    private var notificationDelivery: some View {
        HStack {
            Text("Notification Delivery", comment: "Notification Delivery Status text")
            Spacer()
            if checker.notificationCenterSettings.scheduledDeliveryEnabled {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(inRedesign(LoopDesign.Palette.statusCritical, classic: .critical))
                Text("Scheduled", comment: "Scheduled Delivery status text")
            } else {
                Text("Immediate", comment: "Immediate Delivery status text")
            }
        }
    }

    private var notificationAndCriticalAlertPermissionSupportSection: some View {
        Section(header: SectionHeader(label: NSLocalizedString("Support", comment: "Section title for Support")).padding(.leading, -16).padding(.bottom, 4)) {
            // MARK: TO be reverted to NavigationLink once we have a page to link to
            HStack {
                Text(NSLocalizedString("Get help with iOS Permissions", comment: "Get help with iOS Permissions support button text"))
                
                Spacer()
                
                Image(systemName: "chevron.forward")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 12)
                    .foregroundStyle(.secondary)
            }
        }
    }
}


struct NotificationsCriticalAlertPermissionsView_Previews: PreviewProvider {
    static var previews: some View {
        return Group {
            NotificationsCriticalAlertPermissionsView(checker: AlertPermissionsChecker())
                .colorScheme(.light)
                .previewDevice(PreviewDevice(rawValue: "iPhone SE"))
                .previewDisplayName("SE light")
            NotificationsCriticalAlertPermissionsView(checker: AlertPermissionsChecker())
                .colorScheme(.dark)
                .previewDevice(PreviewDevice(rawValue: "iPhone XS Max"))
                .previewDisplayName("XS Max dark")
        }
    }
}
