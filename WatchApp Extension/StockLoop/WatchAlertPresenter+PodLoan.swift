//
//  WatchAlertPresenter+PodLoan.swift
//  WatchApp Extension
//
//  While the watch holds the pod it is the only device that hears the pump.
//

import Foundation
import LoopKit
import LoopCore
import UserNotifications

extension WatchAlertPresenter {
    /// A failed pump's alert: the usual Open, plus Deactivate Pod, which opens the app on its confirmation.
    static let failedDeviceCategory = "sportmode.failedDevice"
    static let deactivateAction = "sportmode.deactivateFailedDevice"

    static func failedDeviceNotificationCategory() -> UNNotificationCategory {
        let deactivate = UNNotificationAction(identifier: deactivateAction,
                                              title: NSLocalizedString("Deactivate Pod", comment: "Watch notification action on a faulted pod's alarm: opens the app to confirm deactivating it"),
                                              options: [.foreground, .destructive])
        return UNNotificationCategory(identifier: failedDeviceCategory, actions: notificationCategory().actions + [deactivate],
                                      intentIdentifiers: [], options: .customDismissAction)
    }

    /// What the wrist may not present with, logged at loan start: during a loan it is the only alarm.
    static func logAuthorization(_ context: String) {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            var off: [String] = []
            if s.authorizationStatus == .denied || s.authorizationStatus == .notDetermined { off.append("notifications") }
            if s.alertSetting == .disabled { off.append("alerts") }
            if s.soundSetting == .disabled { off.append("sound") }
            if s.timeSensitiveSetting == .disabled { off.append("time-sensitive") }
            guard !off.isEmpty else { return }
            SportLog.event("alert", "off on the watch at \(context): \(off.joined(separator: ", "))")
        }
    }
}
