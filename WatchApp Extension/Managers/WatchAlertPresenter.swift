//
//  WatchAlertPresenter.swift
//  WatchApp Extension
//
//  Shows a device manager's alerts as the watch's own notifications, one identifier per alert, and
//  takes the person's acknowledgement back to the manager, as `AlertManager` does on the phone.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopCore
import UserNotifications

enum WatchAlertPresenter {
    private static let requestPrefix = "watch.alert."

    /// Open does what tapping the notification does: the app opens, where the alert's next step is. Dismiss,
    /// which the system adds, does not open it. Not the phone's alert category, whose notifications also reach
    /// the watch and are answered on the phone.
    static let category = "watch.alert"

    static func requestIdentifier(for identifier: LoopKit.Alert.Identifier) -> String {
        "\(requestPrefix)\(identifier.value)"
    }

    static func isWatchAlert(_ requestIdentifier: String) -> Bool {
        requestIdentifier.hasPrefix(requestPrefix)
    }

    static func isWatchAlert(_ requestIdentifier: String, from managerIdentifier: String) -> Bool {
        requestIdentifier.hasPrefix(Self.requestIdentifier(for: .init(managerIdentifier: managerIdentifier, alertIdentifier: "")))
    }

    /// Uses `backgroundContent`; a `.repeating` trigger becomes a repeating notification. `category` is for an
    /// alert that offers more than Open.
    static func present(_ alert: LoopKit.Alert, category: String? = nil) {
        add(request(for: alert, category: category))
    }

    static func request(for alert: LoopKit.Alert, category: String? = nil) -> UNNotificationRequest {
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

        return UNNotificationRequest(identifier: requestIdentifier(for: alert.identifier), content: content, trigger: trigger)
    }

    /// Withdraws a pending or delivered alert when the condition clears.
    static func retract(_ identifier: LoopKit.Alert.Identifier) {
        remove([requestIdentifier(for: identifier)])
    }

    /// Withdraws every pending or delivered alert of one manager, whichever run of the app posted it.
    static func retractAll(from managerIdentifier: String) async {
        let center = UNUserNotificationCenter.current()
        let posted = await center.pendingNotificationRequests().map(\.identifier)
            + center.deliveredNotifications().map(\.request.identifier)
        remove(posted.filter { isWatchAlert($0, from: managerIdentifier) })
    }

    // MARK: - Acknowledgement

    static func notificationCategory() -> UNNotificationCategory {
        let open = UNNotificationAction(identifier: NotificationManager.Action.acknowledgeAlert.rawValue,
                                        title: NSLocalizedString("Open", comment: "The title of the notification action that opens the app on a device alert"),
                                        options: .foreground)
        return UNNotificationCategory(identifier: category, actions: [open], intentIdentifiers: [], options: .customDismissAction)
    }

    /// Open, a tap and a dismissal all acknowledge: unlike the phone, the app on screen does not ask again.
    static func acknowledges(_ actionIdentifier: String) -> Bool {
        actionIdentifier == NotificationManager.Action.acknowledgeAlert.rawValue
            || actionIdentifier == UNNotificationDefaultActionIdentifier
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
            retract(identifier)
        } catch {
            add(UNNotificationRequest(identifier: requestIdentifier(for: identifier), content: content, trigger: nil))
        }
    }

    // MARK: - Delivery

    private static func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request)
    }

    private static func remove(_ identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
