//
//  WatchAlertPresenter.swift
//  WatchApp Extension
//
//  Shows a device manager's alerts as the watch's own notifications, one identifier per alert, and
//  takes the person's OK back to the manager, as `AlertManager` does on the phone.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopCore
import UserNotifications

enum WatchAlertPresenter {
    private static let requestPrefix = "watch.alert."

    /// OK, and a dismissal that also acknowledges. OK opens the app, where the alert's next step is; Dismiss
    /// does not. Not the phone's alert category, whose notifications also reach the watch and are answered
    /// on the phone.
    static let category = "watch.alert"

    static func requestIdentifier(for identifier: LoopKit.Alert.Identifier) -> String {
        "\(requestPrefix)\(identifier.value)"
    }

    static func isWatchAlert(_ requestIdentifier: String) -> Bool {
        requestIdentifier.hasPrefix(requestPrefix)
    }

    /// Uses `backgroundContent`; a `.repeating` trigger becomes a repeating notification. `category` is for an
    /// alert that offers more than OK.
    static func present(_ alert: LoopKit.Alert, category: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = alert.backgroundContent.title
        content.body = alert.backgroundContent.body
        content.threadIdentifier = alert.identifier.managerIdentifier
        content.categoryIdentifier = category ?? alert.categoryIdentifier ?? Self.category
        content.userInfo = [LoopNotificationUserInfoKey.managerIDForAlert.rawValue: alert.identifier.managerIdentifier,
                            LoopNotificationUserInfoKey.alertTypeID.rawValue: alert.identifier.alertIdentifier]
        content.sound = .default

        // The watch has the time-sensitive entitlement, not Critical Alerts: that is its highest level.
        switch alert.interruptionLevel {
        case .critical, .timeSensitive: content.interruptionLevel = .timeSensitive
        case .active: content.interruptionLevel = .active
        }

        let trigger: UNNotificationTrigger?
        switch alert.trigger {
        case .immediate:
            trigger = nil
        case .delayed(let interval):
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        case .repeating(let repeatInterval):
            // Repeating triggers under 60 s are silently dropped.
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(60, repeatInterval), repeats: true)
        }

        add(UNNotificationRequest(identifier: requestIdentifier(for: alert.identifier), content: content, trigger: trigger))
    }

    /// Withdraws a pending or delivered alert when the condition clears.
    static func retract(_ identifier: LoopKit.Alert.Identifier) {
        remove([requestIdentifier(for: identifier)])
    }

    // MARK: - Acknowledgement

    static func notificationCategory() -> UNNotificationCategory {
        let ok = UNNotificationAction(identifier: NotificationManager.Action.acknowledgeAlert.rawValue,
                                      title: NSLocalizedString("OK", comment: "The title of the notification action to acknowledge a device alert"),
                                      options: .foreground)
        return UNNotificationCategory(identifier: category, actions: [ok], intentIdentifiers: [], options: .customDismissAction)
    }

    /// OK and dismissal acknowledge, as on the phone; opening the alert does not.
    static func acknowledges(_ actionIdentifier: String) -> Bool {
        actionIdentifier == NotificationManager.Action.acknowledgeAlert.rawValue
            || actionIdentifier == UNNotificationDismissActionIdentifier
    }

    static func alertIdentifier(in userInfo: [AnyHashable: Any]) -> LoopKit.Alert.Identifier? {
        guard let manager = userInfo[LoopNotificationUserInfoKey.managerIDForAlert.rawValue] as? String,
              let alert = userInfo[LoopNotificationUserInfoKey.alertTypeID.rawValue] as? String else { return nil }
        return LoopKit.Alert.Identifier(managerIdentifier: manager, alertIdentifier: alert)
    }

    /// Through the alert's own manager; a failure puts it back.
    static func acknowledge(_ identifier: LoopKit.Alert.Identifier, with responder: AlertResponder,
                            content: UNNotificationContent) async {
        do {
            try await responder.acknowledgeAlert(alertIdentifier: identifier.alertIdentifier)
            SportLog.event("alert", "alert \(identifier.value) acknowledged on the watch")
            retract(identifier)
        } catch {
            SportLog.event("alert", "could not acknowledge alert \(identifier.value), so it stays: \(error)")
            add(UNNotificationRequest(identifier: requestIdentifier(for: identifier), content: content, trigger: nil))
        }
    }

    // MARK: - Delivery

    private static func add(_ request: UNNotificationRequest) {
        WristAlerts.scheduler.add(request)
    }

    private static func remove(_ identifiers: [String]) {
        WristAlerts.scheduler.removePendingRequests(withIdentifiers: identifiers)
        WristAlerts.scheduler.removeDeliveredRequests(withIdentifiers: identifiers)
    }
}
