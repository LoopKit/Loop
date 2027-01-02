//
//  LiveActivityManagementViewModel.swift
//  Loop
//
//  Created by Bastiaan Verhaar on 12/09/2024.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopCore

class LiveActivityManagementViewModel : ObservableObject {
    @Published var enabled: Bool
    @Published var mode: LiveActivityMode
    @Published var isEditingMode: Bool = false
    @Published var addPredictiveLine: Bool
    @Published var useLimits: Bool
    @Published var upperLimitChartMmol: Double
    @Published var lowerLimitChartMmol: Double
    @Published var upperLimitChartMg: Double
    @Published var lowerLimitChartMg: Double
    
    /// What the controls were last loaded from or saved as.
    @Published private var saved: LiveActivitySettings
    private let defaults: UserDefaults
    
    init(defaults: UserDefaults = .standard) {
        let liveActivitySettings = defaults.liveActivity ?? LiveActivitySettings()
        self.defaults = defaults
        self.saved = liveActivitySettings
        
        self.enabled = liveActivitySettings.enabled
        self.mode = liveActivitySettings.mode
        self.addPredictiveLine = liveActivitySettings.addPredictiveLine
        self.useLimits = liveActivitySettings.useLimits
        self.upperLimitChartMmol = liveActivitySettings.upperLimitChartMmol
        self.lowerLimitChartMmol = liveActivitySettings.lowerLimitChartMmol
        self.upperLimitChartMg = liveActivitySettings.upperLimitChartMg
        self.lowerLimitChartMg = liveActivitySettings.lowerLimitChartMg
    }
    
    /// Whether any control differs from what is saved. It compares them all at once, so putting one back doesn't hide
    /// a change to another. `LiveActivitySettings` leaves `enabled` out of `==`, so that is compared here.
    var hasChanges: Bool {
        let edited = applied(to: saved)
        return edited != saved || edited.enabled != saved.enabled
    }
    
    func save() {
        // Read them again first: the row under the plot has its own page and may have been saved since this one opened.
        let settings = applied(to: defaults.liveActivity ?? LiveActivitySettings())
        defaults.liveActivity = settings
        saved = settings
        NotificationCenter.default.post(name: .LiveActivitySettingsChanged, object: settings)
    }
    
    private func applied(to settings: LiveActivitySettings) -> LiveActivitySettings {
        var settings = settings
        settings.enabled = enabled
        settings.mode = mode
        settings.addPredictiveLine = addPredictiveLine
        settings.useLimits = useLimits
        settings.upperLimitChartMmol = upperLimitChartMmol
        settings.lowerLimitChartMmol = lowerLimitChartMmol
        settings.upperLimitChartMg = upperLimitChartMg
        settings.lowerLimitChartMg = lowerLimitChartMg
        return settings
    }
}
