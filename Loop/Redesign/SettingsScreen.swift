//
//  SettingsScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopAlgorithm
import LoopCore
import LoopKit
import LoopKitUI

private typealias P = LoopDesign.Palette

extension SettingsView {

    /// The redesign's settings, grouped by what people come to do and led by what closed loop is doing now.
    ///
    /// Every destination, switch and confirmation is the one the classic list uses; only the layout is new.
    @ViewBuilder
    func redesignedSections(_ now: NowModel) -> some View {
        let expiration = FeatureFlags.profileExpirationSettingsViewEnabled ? AppExpiration.current : nil

        Section {
            VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
                closedLoopToggle {
                    HStack(spacing: LoopDesign.Space.s3) {
                        // The ring's line is drawn half outside its frame.
                        loopCircle
                            .padding(4)
                            .accessibilityHidden(true)
                        Text(NSLocalizedString("Closed loop", comment: "Loop mode: Loop adjusts insulin automatically"))
                            .font(.title3.weight(.semibold))
                    }
                }
                ClosedLoopNow(settings: viewModel, now: now)
            }
            .padding(.vertical, LoopDesign.Space.s1)
            if FeatureFlags.dosingStrategySelectionEnabled {
                NavigationLink(destination: DosingStrategySelectionView(automaticDosingStrategy: $viewModel.automaticDosingStrategy)) {
                    SettingsRow(symbol: "syringe.fill",
                                title: NSLocalizedString("Dosing Strategy", comment: "The title of the Dosing Strategy section in settings"),
                                value: viewModel.automaticDosingStrategy.title)
                }
            }
        } header: {
            investigationalCaution
        }

        if versionUpdateViewModel.softwareUpdateAvailable {
            Section {
                NavigationLink(destination: versionUpdateViewModel.softwareUpdateView) {
                    SettingsRow(symbol: "arrow.down.app.fill",
                                title: NSLocalizedString("Software Update", comment: "Software update button link text"),
                                notes: [SettingsNote(text: versionUpdateViewModel.footer(appName: appName), severity: updateSeverity)])
                }
            }
        }
        // The classic list says this at the very bottom. An app about to stop working belongs at the top.
        if let expiration, expiration.isNear {
            Section {
                SettingsNoteText(note: SettingsNote(text: expiration.message, severity: .critical), font: LoopDesign.Typeface.body)
                howToUpdateButton(expiration)
            } footer: {
                Text(expiration.footer ?? "")
            }
        }

        Section {
            DeviceRows(settings: viewModel, now: now, addPump: { pluginPicker = .pumpPicker }, addCGM: { pluginPicker = .cgmPicker })
        } header: {
            SectionHeader(label: NSLocalizedString("Devices", comment: ""))
        }

        Section {
            if viewModel.pumpManagerSettingsViewModel.isSetUp() {
                NavigationLink(destination: therapySettingsView) {
                    SettingsRow(symbol: "list.clipboard.fill", title: NSLocalizedString("Therapy Settings", comment: "Title text for button to Therapy Settings"))
                }
                .accessibilityIdentifier("button_TherapySettings")
            }
            PresetsRow(now: now) { sheet = .presets }
                .accessibilityIdentifier("button_Presets")
            if FeatureFlags.allowExperimentalFeatures {
                Button { sheet = .favoriteFoods } label: {
                    SettingsRow(symbol: "fork.knife", title: NSLocalizedString("Favorite Foods", comment: "Title of the favourite foods row in settings"), showsChevron: true)
                }
            }
        } header: {
            SectionHeader(label: NSLocalizedString("Treatment", comment: "Header of the settings that decide how insulin is given: therapy settings, presets and favourite foods"))
        }

        Section {
            AlertManagementRow(checker: viewModel.alertPermissionsChecker, muter: viewModel.alertMuter,
                               glucoseAlerts: viewModel.deviceManager?.glucoseAlertManager,
                               alertStore: viewModel.deviceManager?.alertManager?.alertStore)
            if let glucoseStore = viewModel.deviceManager?.glucoseStore {
                NavigationLink(destination: currentSetupView(glucoseStore: glucoseStore)) {
                    SettingsRow(symbol: "chart.line.uptrend.xyaxis",
                                title: NSLocalizedString("Current Setup", comment: "Current setup settings button text"),
                                notes: lastChangeNotes,
                                value: setupChange?.durationDescription)
                }
                .accessibilityIdentifier("settingsViewCurrentSetup")
                .task {
                    setupChange = try? await viewModel.setupHistory?().latest
                }
            }
        }

        Section {
            NavigationLink(destination: AppearanceSettingsView()) {
                SettingsRow(symbol: "circle.lefthalf.filled",
                            title: NSLocalizedString("Appearance and App Icon", comment: "Title of the row that opens the appearance and app icon settings"))
            }
            NavigationLink(destination: LiveActivityManagementView()) {
                SettingsRow(symbol: "platter.filled.bottom.iphone",
                            title: NSLocalizedString("Live Activity", comment: "Live Activity settings button text"),
                            value: onOff((UserDefaults.standard.liveActivity ?? LiveActivitySettings()).enabled))
            }
            .accessibilityIdentifier("settingsViewLiveActivity")
            SettingsToggle(symbol: "rectangle.stack.fill",
                           title: NSLocalizedString("New Interface", comment: "Title of the toggle for the redesigned interface"),
                           isOn: Binding(get: { LoopInterfacePreference.useRedesign }, set: { LoopInterfacePreference.useRedesign = $0 }))
        } header: {
            SectionHeader(label: NSLocalizedString("Appearance", comment: "Title of the light or dark appearance choice"))
        } footer: {
            Text(NSLocalizedString("The new interface adds Trends and Logbook tabs. Turn it off to go back to the classic status screen; Settings closes to switch.", comment: "Footer for the interface choice in settings"))
        }

        Section {
            NavigationLink(destination: healthAccessView) {
                SettingsRow(symbol: "heart.fill",
                            title: NSLocalizedString("Apple Health", comment: "Apple Health settings button text"),
                            notes: healthAccessDenied ? [SettingsNote(text: NSLocalizedString("Loop can't save your glucose or insulin", comment: "Under the Apple Health row in settings when saving glucose or insulin to Apple Health has been denied"), severity: .critical)] : [],
                            warningIdentifier: "settingsViewHealthAccessWarning")
            }
            .accessibilityIdentifier("settingsViewHealthAccess")
            if viewModel.servicesViewModel.showServices {
                ForEach(viewModel.servicesViewModel.activeServices().indices, id: \.self) { index in
                    Button { viewModel.servicesViewModel.didTapService(index) } label: {
                        SettingsRow(symbol: "icloud.fill", title: viewModel.servicesViewModel.activeServices()[index].localizedTitle, showsChevron: true)
                    }
                }
                if viewModel.servicesViewModel.inactiveServices().count > 0 {
                    Button { pluginPicker = .servicePicker } label: {
                        SettingsRow(symbol: "plus", title: NSLocalizedString("Add Service", comment: "The title of the add service button in settings"))
                    }
                }
            }
            if viewModel.pumpManagerSettingsViewModel.isSetUp() {
                pluginRows(symbol: "hand.raised.fill") { $0 == .configuration }
            }
        } header: {
            SectionHeader(label: NSLocalizedString("Data and services", comment: "Header of the settings for Apple Health, connected services and usage data"))
        }

        Section {
            if FeatureFlags.allowAlgorithmExperiments, viewModel.pumpManagerSettingsViewModel.isSetUp() {
                NavigationLink(destination: ExperimentsScreen(automaticDosingStrategy: viewModel.automaticDosingStrategy)) {
                    SettingsRow(symbol: "flask.fill",
                                title: NSLocalizedString("Algorithm Experiments", comment: "The title of the Algorithm Experiments section in settings"),
                                notes: experimentNotes)
                }
            }
            // Menu items a plugin puts in a section of its own.
            pluginRows(symbol: "puzzlepiece.extension.fill") { $0 != .support && $0 != .configuration }
            pluginRows(symbol: "lifepreserver.fill") { $0 == .support }
            NavigationLink(destination: VersionPage(buildInfo: buildInfoRows, expiration: expiration.map { _ in appExpirationSection })) {
                SettingsRow(symbol: "info.circle.fill",
                            title: NSLocalizedString("Version", comment: "Label for the app version row in the Support section"),
                            notes: [expiration?.footer].compactMap { $0 }.map { SettingsNote(text: $0) },
                            value: localizedAppNameAndVersion)
            }
        } header: {
            SectionHeader(label: NSLocalizedString("Support", comment: "The title of the support section in settings"))
        }

        if showsDeleteTestingData {
            Section {
                if viewModel.pumpManagerSettingsViewModel.isTestingDevice {
                    deleteRow(NSLocalizedString("Delete Testing Pump Data", comment: "Button in settings that deletes the simulated pump's data")) { alert = .deletePumpData }
                }
                if viewModel.cgmManagerSettingsViewModel.isTestingDevice {
                    deleteRow(NSLocalizedString("Delete Testing CGM Data", comment: "Button in settings that deletes the simulated CGM's data")) { alert = .deleteCGMData }
                }
                if viewModel.pumpManagerSettingsViewModel.isTestingDevice, viewModel.cgmManagerSettingsViewModel.isTestingDevice {
                    deleteRow(NSLocalizedString("Delete All Testing Data", comment: "Button in settings that deletes all simulated data")) { alert = .deleteAllTestingData }
                }
            }
        }
    }

    private var updateSeverity: DeviceNotice.Severity {
        switch versionUpdateViewModel.versionUpdate {
        case .required: return .critical
        case .recommended: return .warning
        default: return .info
        }
    }

    private func pluginRows(symbol: String, in section: @escaping (SettingsMenuSection) -> Bool) -> some View {
        ForEach(pluginMenuItems.filter { section($0.section) }) { item in
            HStack(spacing: LoopDesign.Space.s3) {
                RowSymbol(systemName: symbol)
                item.view
            }
        }
    }

    private func deleteRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            SettingsRow(symbol: "trash.fill", title: title, titleColor: P.criticalInk)
        }
    }

    private var lastChangeNotes: [SettingsNote] {
        guard let change = setupChange?.shortDescription else { return [] }
        return [SettingsNote(text: String(format: NSLocalizedString("Last change: %1$@", comment: "Under the Current Setup row in settings. (1: what changed, e.g. Dosing Strategy)"), change))]
    }

    private var experimentNotes: [SettingsNote] {
        let on = ExperimentOption.allCases.filter { $0.isOn(with: viewModel.automaticDosingStrategy) }
        guard !on.isEmpty else { return [] }
        return [SettingsNote(text: String(format: NSLocalizedString("On: %1$@", comment: "Under the Algorithm Experiments row in settings, listing the experiments that are on. (1: list of names)"),
                                          ListFormatter.localizedString(byJoining: on.map(\.pageTitle))))]
    }
}

func onOff(_ isOn: Bool) -> String {
    isOn
        ? NSLocalizedString("On", comment: "State of a setting that is switched on")
        : NSLocalizedString("Off", comment: "State of a setting that is switched off")
}

// MARK: - Closed loop

/// What closed loop is doing right now, in words, with the basal rate and what Loop has given by itself today.
private struct ClosedLoopNow: View {
    let settings: SettingsViewModel
    @ObservedObject var now: NowModel

    var body: some View {
        // The sentence says how long ago Loop ran, so it has to keep up while the page is open.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
                ForEach(notes(at: context.date), id: \.text) { note in
                    SettingsNoteText(note: note, font: LoopDesign.Typeface.subhead, infoColor: P.ink)
                }
                if now.pump != nil {
                    AdaptiveRow {
                        tile(NSLocalizedString("Basal now", comment: "Tile in settings showing the basal rate being given now"),
                             value: now.basalRate.map(LoopFormat.rate) ?? "–", color: P.ink, detail: basalDetail)
                        automaticTile
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func notes(at date: Date) -> [SettingsNote] {
        ClosedLoopStatus.notes(isSetUp: settings.isOnboardingComplete, isOn: settings.closedLoopPreference,
                               unavailableReason: settings.closedLoopDescriptiveText, isSuspended: now.suspended,
                               lastRun: settings.lastLoopCompletion, now: date)
    }

    private var basalDetail: String? {
        if now.suspended {
            return NSLocalizedString("Suspended", comment: "Shown in the Basal tile on the Now screen when insulin delivery is suspended")
        }
        guard let rate = now.basalRate, let scheduled = now.scheduledBasalRate else { return nil }
        if abs(rate - scheduled) < 0.005 {
            return NSLocalizedString("Scheduled", comment: "Chart legend: dashed line is the scheduled basal rate")
        }
        return String(format: NSLocalizedString("%1$@ vs plan", comment: "Basal tile on the Now screen: how the current basal rate differs from the scheduled rate. (1: signed difference in U/h, e.g. +0.25)"), LoopFormat.signed(rate - scheduled))
    }

    /// The number follows the dosing strategy: boluses Loop gave, or how far its temp basals have moved from the plan.
    @ViewBuilder
    private var automaticTile: some View {
        switch settings.automaticDosingStrategy {
        case .automaticBolus:
            let boluses = now.today.boluses.filter(\.automatic)
            tile(NSLocalizedString("Given by Loop today", comment: "Tile in settings showing the automatic bolus insulin Loop has given since midnight"),
                 value: LoopFormat.totalUnits(boluses.reduce(0) { $0 + $1.units }), color: P.insulinInk,
                 detail: String.localizedStringWithFormat(NSLocalizedString("%lld doses", comment: "Logbook folded automatic boluses row: how many automatic boluses it holds. (1: number)"), boluses.count))
        case .tempBasalOnly:
            let net = now.today.basal.filter { $0.kind == .temp && $0.automatic }.reduce(0) { $0 + $1.netUnits }
            tile(NSLocalizedString("Basal adjusted today", comment: "Tile in settings showing how much more or less basal insulin Loop has given than scheduled since midnight"),
                 value: String(format: NSLocalizedString("%1$@ U", comment: "Format string for an amount of insulin in units. (1: amount)"), LoopFormat.signed(net, decimals: 1)), color: P.insulinInk,
                 detail: NSLocalizedString("vs plan", comment: "Logbook basal adjustments row: the insulin amount is the difference from the scheduled basal"))
        }
    }

    private func tile(_ label: String, value: String, color: Color, detail: String?) -> some View {
        ValueTile(label: label) {
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(LoopDesign.Typeface.statValueSmall)
                    .foregroundStyle(color)
                if let detail {
                    Text(detail)
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
            }
        }
    }
}

enum ClosedLoopStatus {
    /// What the closed loop card says under the switch. Setup comes first, then why Loop can't run, then how recently
    /// it did.
    static func notes(isSetUp: Bool, isOn: Bool, unavailableReason: String?, isSuspended: Bool, lastRun: Date?, now: Date) -> [SettingsNote] {
        guard isSetUp else {
            return [SettingsNote(text: NSLocalizedString("Closed Loop requires Setup to be Complete", comment: "The description text for the looping enabled switch cell when onboarding is not complete"), severity: .warning)]
        }
        guard isOn else {
            return [SettingsNote(text: NSLocalizedString("Loop isn't adjusting your insulin.", comment: "Under the closed loop switch in settings when it is off"))]
                + (unavailableReason.map { [SettingsNote(text: $0)] } ?? [])
        }
        if let unavailableReason {
            return [SettingsNote(text: unavailableReason, severity: .warning)]
        }
        if isSuspended {
            return [SettingsNote(text: NSLocalizedString("Insulin is suspended, so Loop can't adjust it.", comment: "Under the closed loop switch in settings while the pump is suspended"), severity: .warning)]
        }
        guard let lastRun else {
            return [SettingsNote(text: NSLocalizedString("Loop hasn't run yet.", comment: "Under the closed loop switch in settings when Loop has never completed a run"), severity: .warning)]
        }
        let ago = LoopFormat.ago(lastRun, now: now)
        if now.timeIntervalSince(lastRun) < 60 {
            return [SettingsNote(text: NSLocalizedString("Loop is adjusting your insulin. It ran just now.", comment: "Under the closed loop switch in settings when Loop ran less than a minute ago"))]
        }
        switch LoopCompletionFreshness(age: now.timeIntervalSince(lastRun)) {
        case .fresh:
            return [SettingsNote(text: String(format: NSLocalizedString("Loop is adjusting your insulin. It last ran %1$@ ago.", comment: "Under the closed loop switch in settings when Loop is running on time. (1: duration, e.g. 3m)"), ago))]
        case .aging:
            return [SettingsNote(text: String(format: NSLocalizedString("Loop last ran %1$@ ago, later than it should have.", comment: "Under the closed loop switch in settings when Loop has missed a run or two. (1: duration, e.g. 11m)"), ago), severity: .warning)]
        case .stale:
            return [SettingsNote(text: String(format: NSLocalizedString("Loop hasn't run for %1$@, so it isn't adjusting your insulin.", comment: "Under the closed loop switch in settings when Loop hasn't completed for over 15 minutes. (1: duration, e.g. 25m)"), ago), severity: .critical)]
        }
    }
}

// MARK: - Devices

private struct DeviceRows: View {
    let settings: SettingsViewModel
    @ObservedObject var now: NowModel
    let addPump: () -> Void
    let addCGM: () -> Void

    var body: some View {
        let pump = settings.pumpManagerSettingsViewModel, cgm = settings.cgmManagerSettingsViewModel
        if pump.isSetUp() {
            let status = settings.deviceManager?.pumpManagerStatus
            Button(action: pump.didTap) {
                SettingsRow(symbol: "ivfluid.bag.fill", title: pump.name(),
                            notes: DeviceState.pump(now.pump, reservoir: status?.reservoirLevel, battery: status?.pumpBatteryChargeRemaining),
                            showsChevron: true)
            }
            .accessibilityIdentifier("settingsViewInsulinPump")
        } else if settings.isOnboardingComplete {
            Button(action: addPump) {
                SettingsRow(symbol: "plus", title: NSLocalizedString("Add Pump", comment: "Title text for button to add pump device"))
            }
            .accessibilityIdentifier("settingsViewInsulinPump")
        }
        if cgm.isSetUp() {
            Button(action: cgm.didTap) {
                SettingsRow(symbol: "sensor.tag.radiowaves.forward.fill", title: cgm.name(),
                            notes: DeviceState.cgm(now.cgm, lastReading: now.reading?.date, now: now.now),
                            showsChevron: true)
            }
            .accessibilityIdentifier("settingsViewCGM")
        } else {
            Button(action: addCGM) {
                SettingsRow(symbol: "plus", title: NSLocalizedString("Add CGM", comment: "Title text for button to add CGM device"))
            }
            .accessibilityIdentifier("settingsViewCGM")
        }
    }
}

/// The state line under a device. The device's own message comes first, then that it is near the end of its life. The
/// plugins don't share an end date, so a row can't say how many days are left.
enum DeviceState {
    static func pump(_ device: NowModel.Device?, reservoir: ReservoirLevel?, battery: Double?) -> [SettingsNote] {
        let insulin = reservoir?.formatted(), charge = battery?.formatted(.percent.precision(.fractionLength(0)))
        let levels: String?
        switch (insulin, charge) {
        case let (insulin?, charge?):
            levels = String(format: NSLocalizedString("%1$@ left, battery %2$@", comment: "Under the pump's name in settings. (1: insulin left with its unit, e.g. 120 U; 2: battery level, e.g. 80%)"), insulin, charge)
        case let (insulin?, nil):
            levels = String(format: NSLocalizedString("%1$@ left", comment: "Under the pump's name in settings. (1: insulin left with its unit, e.g. 120 U)"), insulin)
        case let (nil, charge?):
            levels = String(format: NSLocalizedString("Battery %1$@", comment: "Under the pump's name in settings. (1: battery level, e.g. 80%)"), charge)
        case (nil, nil):
            levels = nil
        }
        return warnings(device) + (levels.map { [SettingsNote(text: $0)] } ?? [])
    }

    static func cgm(_ device: NowModel.Device?, lastReading: Date?, now: Date) -> [SettingsNote] {
        var notes = warnings(device)
        if let lastReading {
            notes.append(SettingsNote(text: now.timeIntervalSince(lastReading) < 60
                ? NSLocalizedString("Last reading just now", comment: "Under the CGM's name in settings when its latest reading is less than a minute old")
                : String(format: NSLocalizedString("Last reading %1$@ ago", comment: "Shown on the Now screen under No reading when the latest CGM reading is too old. (1: duration, e.g. 25m)"), LoopFormat.ago(lastReading, now: now))))
        }
        return notes
    }

    private static func warnings(_ device: NowModel.Device?) -> [SettingsNote] {
        guard let device else { return [] }
        if let message = device.message {
            return [SettingsNote(text: message, severity: DeviceNotice.Severity(device.state))]
        }
        guard device.endingSoon else { return [] }
        return [SettingsNote(text: NSLocalizedString("Ending soon", comment: "Under a pump or CGM in settings when its pod or sensor is near the end of its life"), severity: DeviceNotice.Severity(device.state))]
    }
}

// MARK: - Treatment and alerts

private struct PresetsRow: View {
    @ObservedObject var now: NowModel
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            SettingsRow(symbol: "slider.horizontal.3",
                        title: NSLocalizedString("Presets", comment: "Title text for button to Preset Settings"),
                        value: now.preMealOn ? NSLocalizedString("Pre-meal on", comment: "Presets button title on the Now screen while the pre-meal target is on") : now.overrideName,
                        showsChevron: true)
        }
    }
}

private struct AlertManagementRow: View {
    @ObservedObject var checker: AlertPermissionsChecker
    @ObservedObject var muter: AlertMuter
    let glucoseAlerts: GlucoseAlertManager?
    let alertStore: AlertStore?

    var body: some View {
        NavigationLink(destination: AlertManagementView(checker: checker, alertMuter: muter, glucoseAlertManager: glucoseAlerts, alertStore: alertStore)) {
            SettingsRow(symbol: "bell.fill",
                        title: NSLocalizedString("Alert Management", comment: "Alert Permissions button text"),
                        notes: AlertState.notes(mutedUntil: muter.configuration.shouldMute ? muter.formattedEndTime : nil,
                                                permissions: checker.notificationCenterSettings)
                            + (glucoseAlerts.map { AlertState.glucoseNotes($0.activeConfiguration(), isFromCGM: !$0.effectiveLoopAlertsEnabled) } ?? []),
                        warningIdentifier: "settingsViewAlertManagementAlertWarning")
        }
        .accessibilityIdentifier("settingsViewAlertManagement")
    }
}

/// Everything that stops an alert reaching someone, in words.
enum AlertState {
    static func notes(mutedUntil: String?, permissions: NotificationCenterSettingsFlags) -> [SettingsNote] {
        var notes: [SettingsNote] = []
        if let mutedUntil {
            notes.append(SettingsNote(text: String(format: NSLocalizedString("All app sounds are muted until %1$@", comment: "Under the Alert Management row in settings while sounds are muted. (1: time of day)"), mutedUntil),
                                      severity: .critical, symbol: "speaker.slash.fill"))
        }
        return notes + permissionNotes(permissions)
    }

    static func permissionNotes(_ permissions: NotificationCenterSettingsFlags) -> [SettingsNote] {
        var texts: [String] = []
        if permissions.notificationsDisabled {
            texts.append(NSLocalizedString("Notifications are off", comment: "Under an alerts row in settings when iOS doesn't allow Loop's notifications"))
        }
        if permissions.criticalAlertsDisabled {
            texts.append(NSLocalizedString("Critical Alerts are off", comment: "Under an alerts row in settings when iOS doesn't allow Loop's Critical Alerts"))
        }
        if permissions.alarmsDisabled {
            texts.append(NSLocalizedString("Alarms are off", comment: "Under an alerts row in settings when iOS doesn't allow Loop to set alarms"))
        }
        if permissions.timeSensitiveDisabled {
            texts.append(NSLocalizedString("Time Sensitive Notifications are off", comment: "Under an alerts row in settings when iOS doesn't allow Loop's Time Sensitive Notifications"))
        }
        if permissions.scheduledDeliveryEnabled {
            texts.append(NSLocalizedString("Notifications wait for a scheduled summary", comment: "Under an alerts row in settings when iOS holds Loop's notifications back for a scheduled summary"))
        }
        return texts.map { SettingsNote(text: $0, severity: .critical) }
    }

    static func glucoseNotes(_ configuration: GlucoseAlertConfiguration, isFromCGM: Bool) -> [SettingsNote] {
        guard !isFromCGM else {
            return [SettingsNote(text: NSLocalizedString("Your CGM gives the glucose alerts", comment: "Under an alerts row in settings when the CGM's own glucose alerts are used instead of Loop's"))]
        }
        let off: [GlucoseAlarmKind] = [
            configuration.urgentLowEnabled ? nil : .urgentLow,
            configuration.lowEnabled ? nil : .low,
            configuration.predictedLowEnabled ? nil : .predictedLow,
            configuration.highEnabled ? nil : .high,
        ].compactMap { $0 }
        guard !off.isEmpty else { return [] }
        return [SettingsNote(text: String(format: NSLocalizedString("Glucose alerts off: %1$@", comment: "Under an alerts row in settings, listing the glucose alerts that are switched off. (1: list, e.g. Low and High)"),
                                          ListFormatter.localizedString(byJoining: off.map(\.displayName))),
                             severity: off.contains(.urgentLow) ? .warning : .info)]
    }
}

// MARK: - Version

/// Settings → Version: which build this is and when it stops working.
private struct VersionPage<BuildInfo: View, Expiration: View>: View {
    let buildInfo: BuildInfo
    let expiration: Expiration?

    var body: some View {
        List {
            Section { buildInfo }
            expiration
        }
        .insetGroupedListStyle()
        .settingsPage()
        .navigationTitle(NSLocalizedString("Version", comment: "Label for the app version row in the Support section"))
    }
}
