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

    /// Whether an alert's own actions become its buttons: only with Sport Mode, whose response handler
    /// passes them to the alert's manager. Without it they would be buttons that do nothing. Tests set it.
    static var showsOwnButtons = FeatureFlags.sportModeEnabled

    /// Uses `backgroundContent`; a `.repeating` trigger becomes a repeating notification. An alert with
    /// actions of its own gets them as its buttons, in place of Open, while `showsOwnButtons`.
    static func present(_ alert: LoopKit.Alert) {
        let actions = showsOwnButtons ? deviceActions(of: alert.backgroundContent) : []
        let category = actions.isEmpty ? nil : registerCategory(for: actions)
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

    // MARK: - The alert's own actions

    /// The alert's actions other than its acknowledgement: LoopKit's "acknowledge", and the plain OK an
    /// alert has when it names no actions.
    static func deviceActions(of content: LoopKit.Alert.Content) -> [LoopKit.Alert.UserAlertAction] {
        content.actions.filter {
            $0.identifier != "acknowledge" && $0.identifier != LoopKit.Alert.UserAlertAction.default.identifier
        }
    }

    private static let actionPrefix = "watch.alert.action."
    private static let actionCategoryPrefix = "watch.alert.actions:"

    /// One category per set of actions, named from them, so alerts with the same buttons share it.
    static func categoryIdentifier(for actions: [LoopKit.Alert.UserAlertAction]) -> String {
        actionCategoryPrefix + actions.map { "\($0.identifier)/\($0.label)/\($0.style.rawValue)" }.joined(separator: ",")
    }

    /// The alert's own buttons, first in the list and without Open: a tap on the notification opens the
    /// app as Open would. Each button opens the app: what it starts (an exchange with the pod) runs with
    /// the app in front.
    static func notificationCategory(for actions: [LoopKit.Alert.UserAlertAction]) -> UNNotificationCategory {
        let buttons = actions.map { action in
            UNNotificationAction(identifier: actionPrefix + action.identifier, title: action.label,
                                 options: action.style == .destructive ? [.foreground, .destructive] : .foreground)
        }
        return UNNotificationCategory(identifier: categoryIdentifier(for: actions),
                                      actions: buttons,
                                      intentIdentifiers: [], options: .customDismissAction)
    }

    /// An alert posted with buttons of its own is answered only by one of them: a tap or a dismissal
    /// leaves it, and a reminder of it, in place, so its buttons stay in reach.
    static func hasOwnButtons(_ content: UNNotificationContent) -> Bool {
        content.categoryIdentifier.hasPrefix(actionCategoryPrefix)
    }

    /// The alert action a notification button stands for; nil for Open, a tap and a dismissal.
    static func deviceActionIdentifier(for notificationAction: String) -> String? {
        notificationAction.hasPrefix(actionPrefix) ? String(notificationAction.dropFirst(actionPrefix.count)) : nil
    }

    /// Registers the system's categories; tests substitute a recorder.
    static var setCategories: (Set<UNNotificationCategory>) -> Void = {
        UNUserNotificationCenter.current().setNotificationCategories($0)
    }

    /// The action sets seen so far, kept across launches: a notification still on the watch after a
    /// relaunch keeps its buttons only while its category is registered.
    private static let savedActionSetsKey = "WatchAlertPresenter.actionSets"
    static var defaults: UserDefaults = .standard

    private static func savedActionSets() -> [[LoopKit.Alert.UserAlertAction]] {
        guard let data = defaults.data(forKey: savedActionSetsKey) else { return [] }
        return (try? JSONDecoder().decode([[LoopKit.Alert.UserAlertAction]].self, from: data)) ?? []
    }

    /// Every category the watch's alerts use: Open alone, and one per action set seen. Called at launch,
    /// and whenever an alert brings a new set; setting categories replaces them all.
    static func registerCategories() {
        setCategories(Set([notificationCategory()] + savedActionSets().map(notificationCategory(for:))))
    }

    /// The category for these actions, registered before the notification that uses it is posted.
    private static func registerCategory(for actions: [LoopKit.Alert.UserAlertAction]) -> String {
        var sets = savedActionSets()
        if !sets.contains(actions) {
            sets.append(actions)
            defaults.set(try? JSONEncoder().encode(sets), forKey: savedActionSetsKey)
        }
        registerCategories()
        return categoryIdentifier(for: actions)
    }

    // MARK: - Acknowledgement

    static func notificationCategory() -> UNNotificationCategory {
        let open = UNNotificationAction(identifier: NotificationManager.Action.acknowledgeAlert.rawValue,
                                        title: NSLocalizedString("Open", comment: "The title of the notification action that opens the app on a device alert"),
                                        options: .foreground)
        return UNNotificationCategory(identifier: category, actions: [open], intentIdentifiers: [], options: .customDismissAction)
    }

    /// Open, a tap and a dismissal all acknowledge an alert with no buttons of its own: unlike the phone,
    /// the app on screen does not ask again.
    static func acknowledges(_ actionIdentifier: String) -> Bool {
        actionIdentifier == NotificationManager.Action.acknowledgeAlert.rawValue
            || actionIdentifier == UNNotificationDefaultActionIdentifier
            || actionIdentifier == UNNotificationDismissActionIdentifier
    }

    /// What the watch does with a response to one of its alerts.
    enum Response: Equatable {
        /// The chosen button's action goes to the alert's manager; the alert is then acknowledged with it.
        case passToManager
        /// Nothing answers the alert: it and its reminder stay, so its buttons come back.
        case keep
        /// Acknowledged with the alert's manager.
        case acknowledge
        /// Acknowledged here and withdrawn: its manager is gone for good, and a repeating alert would
        /// otherwise go on sounding.
        case acknowledgeAndWithdraw
        /// Acknowledged here, nothing withdrawn: the watch's own glucose alerts.
        case acknowledgeHere
    }

    /// The one place the watch decides what a response does. An alert with buttons of its own is
    /// answered only by its manager. Its manager can be missing for a while during a loan (after a
    /// relaunch, until the pump manager is rebuilt), and that is not the same as gone: only with no
    /// loan running is a missing manager gone for good.
    static func response(choseOwnButton: Bool, hasOwnButtons: Bool, managerIsHere: Bool,
                         loanIsRunning: Bool, isGlucoseAlert: Bool) -> Response {
        if managerIsHere {
            if choseOwnButton { return .passToManager }
            return hasOwnButtons ? .keep : .acknowledge
        }
        if hasOwnButtons, loanIsRunning { return .keep }
        return isGlucoseAlert ? .acknowledgeHere : .acknowledgeAndWithdraw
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
