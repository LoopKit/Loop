//
//  SettingsView.swift
//  LoopUI
//
//  Created by Rick Pasetto on 6/24/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import HealthKit
import LoopKit
import LoopKitUI
import MockKit
import SwiftUI
import LoopUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    @Environment(\.dismissAction) private var dismiss
    @Environment(\.appName) var appName
    @Environment(\.guidanceColors) private var guidanceColors
    @Environment(\.carbTintColor) private var carbTintColor
    @Environment(\.glucoseTintColor) private var glucoseTintColor
    @Environment(\.insulinTintColor) private var insulinTintColor
    @Environment(\.isInvestigationalDevice) private var isInvestigationalDevice

    @State var viewModel: SettingsViewModel
    @ObservedObject var versionUpdateViewModel: VersionUpdateViewModel

    enum Destination {
        enum Alert: String, Identifiable {
            var id: String {
                rawValue
            }
            
            case deleteCGMData
            case deletePumpData
            case deleteAllTestingData
        }
        
        enum PluginPicker: String, Identifiable {
            var id: String {
                rawValue
            }
            
            case cgmPicker
            case pumpPicker
            case servicePicker
        }
        
        enum Sheet: String, Identifiable {
            var id: String {
                rawValue
            }
            
            case favoriteFoods
            case presets
            case trends
            case logbook
        }
    }
    
    @State var pluginPicker: Destination.PluginPicker?
    @State var alert: Destination.Alert?
    @State var sheet: Destination.Sheet?
    @State private var pluginSelection: (() -> Void)?
    @State var setupChange: SetupChange?
    /// Counts returns to this list, so rows that read a plain preference (Live Activity, experiments) read it again.
    @State private var visits = 0
    
    var localizedAppNameAndVersion: String

    /// The Now screen's model while the redesign is on, which says what Loop and the devices are doing. Without it the
    /// list keeps its classic layout.
    private let now: NowModel?

    init(viewModel: SettingsViewModel, localizedAppNameAndVersion: String, now: NowModel? = nil) {
        self.now = now
        self.viewModel = viewModel
        self.versionUpdateViewModel = viewModel.versionUpdateViewModel
        self.localizedAppNameAndVersion = localizedAppNameAndVersion
    }
    
    public var body: some View {
        NavigationView {
            List {
                if let now {
                    let _ = visits
                    redesignedSections(now)
                } else {
                    classicSections
                }
            }
            .settingsSpacing()
            .onAppear {
                guard let now else { return }
                visits += 1
                now.refresh()
            }
            .insetGroupedListStyle()
            .navigationBarTitle(Text(NSLocalizedString("Settings", comment: "Settings screen title")))
            .navigationBarItems(trailing: dismissButton)
            .fullScreenCover(item: $pluginPicker, onDismiss: {
                pluginSelection?()
                pluginSelection = nil
            }) { picker in
                pluginPickerView(for: picker)
            }
            .alert(item: $alert) { alert in
                switch alert {
                case .deleteCGMData:
                    return makeDeleteAlert(for: self.viewModel.cgmManagerSettingsViewModel)
                case .deletePumpData:
                    return makeDeleteAlert(for: self.viewModel.pumpManagerSettingsViewModel)
                case .deleteAllTestingData:
                    return SwiftUI.Alert(title: Text("Delete All Testing Data"),
                                         message: Text("Are you sure you want to delete all your testing Data?\n(This action is not reversible)"),
                                         primaryButton: .cancel(),
                                         secondaryButton: .destructive(Text("Delete"), action: viewModel.deleteAllTestingData))
                }
            }
            .sheet(item: $sheet) { sheet in
                Group {
                    switch sheet {
                    case .presets:
                        if let carbStore = viewModel.deviceManager?.carbStore, let doseStore = viewModel.deviceManager?.doseStore, let glucoseStore = viewModel.deviceManager?.glucoseStore {
                            PresetsView(
                                roundBasalRate: viewModel.deliveryDelegate?.roundBasalRate,
                                carbStore: carbStore,
                                doseStore: doseStore,
                                glucoseStore: glucoseStore,
                                trainingContent: viewModel.availableSupports.flatMap({ $0.trainingMedia(for: .presets) }),
                                automationHistory: { viewModel.delegate?.automationHistory ?? [] }
                            )
                        }
                    case .favoriteFoods:
                        if LoopInterfacePreference.useRedesign {
                            FoodsScreen(insightsDelegate: viewModel.favoriteFoodInsightsDelegate)
                        } else {
                            FavoriteFoodsView(insightsDelegate: viewModel.favoriteFoodInsightsDelegate)
                        }
                    case .trends:
                        if let historyProvider = viewModel.historyProvider {
                            // Trends brings its own navigation stack, so it is a sheet rather than a push. Done closes only Trends.
                            TrendsView(provider: historyProvider, done: { self.sheet = nil })
                        }
                    case .logbook:
                        if let historyProvider = viewModel.historyProvider, let deviceManager = viewModel.deviceManager {
                            LogbookView(provider: historyProvider, deviceManager: deviceManager, done: { self.sheet = nil })
                        }
                    }
                }
                .environmentObject(displayGlucosePreference)
                .environment(\.dismissAction, self.dismiss)
                .environment(\.appName, self.appName)
                .environment(\.chartColorPalette, .primary)
                .environment(\.carbTintColor, self.carbTintColor)
                .environment(\.glucoseTintColor, self.glucoseTintColor)
                .environment(\.guidanceColors, self.guidanceColors)
                .environment(\.insulinTintColor, self.insulinTintColor)
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var classicSections: some View {
        Group {
            loopSection
            if versionUpdateViewModel.softwareUpdateAvailable {
                softwareUpdateSection
            }
            if FeatureFlags.dosingStrategySelectionEnabled {
                dosingStrategySection
            }
            alertManagementSection
            statisticsSection
            interfaceSection
            if viewModel.pumpManagerSettingsViewModel.isSetUp() {
                therapySection
            }
            presetsSection
            deviceSettingsSection
            healthAccessSection
            if FeatureFlags.allowExperimentalFeatures {
                favoriteFoodsSection
            }
            if showsDeleteTestingData {
                deleteDataSection
            }
        }
        Group {
            if viewModel.servicesViewModel.showServices {
                servicesSection
            }

            // Catch-all for menu items without a dedicated section (e.g. .custom).
            // .configuration items render in the configuration section and
            // .support items in the Support section, so exclude both to avoid
            // showing them twice.
            ForEach(pluginMenuItems.filter({ $0.section != .support && $0.section != .configuration })) { item in
                item.view
            }

            supportSection

            if FeatureFlags.profileExpirationSettingsViewEnabled {
                appExpirationSection
            }
        }
    }

    private func menuItemsForSection(name: String) -> some View {
        Section(header: SectionHeader(label: name)) {
            ForEach(pluginMenuItems.filter {$0.section.customLocalizedTitle == name}) { item in
                item.view
            }
        }
    }

    private var closedLoopToggleState: Binding<Bool> {
        Binding(
            get: { self.viewModel.closedLoopPreference },
            set: { self.viewModel.closedLoopPreference = $0 }
        )
    }
}

struct PluginMenuItem<Content: View>: Identifiable {
    var id: String {
        return pluginIdentifier + String(describing: offset)
    }

    let section: SettingsMenuSection
    let view: Content
    let pluginIdentifier: String
    let offset: Int
}

extension SettingsView {
        
    private var dismissButton: some View {
        Button(action: dismiss) {
            Text("Done").bold()
        }.accessibilityIdentifier("button_done")
    }
    
    var investigationalCaution: some View {
        Group {
            if isInvestigationalDevice {
                Text(Image(systemName: "exclamationmark.triangle.fill"))
                    .foregroundColor(guidanceColors.warning) +
                Text(" ") +
                Text("CAUTION - Investigational device. Limited by Federal (or United States) law to investigational use.")
            }
        }
        .font(.footnote)
        .textCase(nil)
        .foregroundColor(.primary)
        .padding(.bottom, 6)
    }

    var loopCircle: some View {
        LoopCircleView(
            closedLoop: viewModel.automaticDosingEnabled,
            freshness: viewModel.loopStatusCircleFreshness,
            deviceIssue: viewModel.deviceIssue
        )
    }

    /// The closed loop switch: it asks before turning automation off, and is locked until setup is complete.
    func closedLoopToggle<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        ConfirmationToggle(
            isOn: closedLoopToggleState,
            confirmOn: false,
            alertTitle: NSLocalizedString("Are you sure you want to turn automation OFF?", comment: "Closed loop alert title"),
            alertBody: NSLocalizedString("Your pump and CGM will continue operating but the app will not make automatic adjustments. You will receive your scheduled basal rate(s).", comment: "Closed loop alert message"),
            confirmAction: .init(label: { Text("Yes, turn OFF") }),
            label: label
        )
        .accessibilityIdentifier("settingsViewClosedLoopToggle")
        .disabled(!viewModel.isOnboardingComplete)
    }

    private var loopSection: some View {
        Section(
            header: investigationalCaution
        ) {
            closedLoopToggle {
                HStack(spacing: 12) {
                    loopCircle
                    .frame(width: 36, height: 36)
                    .padding(12)
                    
                    VStack(alignment: .leading) {
                        Text("Closed Loop", comment: "The title text for the looping enabled switch cell")
                        DescriptiveText(label: NSLocalizedString("Insulin Automation", comment: "Closed loop settings button descriptive text"))
                        if !viewModel.isOnboardingComplete {
                            DescriptiveText(label: NSLocalizedString("Closed Loop requires Setup to be Complete", comment: "The description text for the looping enabled switch cell when onboarding is not complete"))
                        } else if let closedLoopDescriptiveText = viewModel.closedLoopDescriptiveText {
                            DescriptiveText(label: closedLoopDescriptiveText)
                        }
                    }
                }
            }
            .padding(.vertical)
        }
    }
    
    private var softwareUpdateSection: some View {
        Section(footer: Text(viewModel.versionUpdateViewModel.footer(appName: appName))) {
            NavigationLink(destination: viewModel.versionUpdateViewModel.softwareUpdateView) {
                HStack {
                    Text(NSLocalizedString("Software Update", comment: "Software update button link text"))
                    Spacer()
                    viewModel.versionUpdateViewModel.icon
                }
            }
        }
    }

    private var dosingStrategySection: some View {
        Section(header: SectionHeader(label: NSLocalizedString("Dosing Strategy", comment: "The title of the Dosing Strategy section in settings"))) {
            
            NavigationLink(destination: DosingStrategySelectionView(automaticDosingStrategy: $viewModel.automaticDosingStrategy))
            {
                HStack {
                    Text(viewModel.automaticDosingStrategy.title)
                }
            }
        }
    }
    
    @ViewBuilder
    private var alertWarning: some View {
        if viewModel.alertPermissionsChecker.showWarning || viewModel.alertPermissionsChecker.notificationCenterSettings.scheduledDeliveryEnabled {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.critical)
                .accessibilityIdentifier("settingsViewAlertManagementAlertWarning")
        } else if viewModel.alertMuter.configuration.shouldMute {
            Image(systemName: "speaker.slash.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundColor(guidanceColors.critical)
                .padding(5)
        }
    }

    private var alertManagementSection: some View {
        Section {
            NavigationLink(destination: AlertManagementView(checker: viewModel.alertPermissionsChecker, alertMuter: viewModel.alertMuter, glucoseAlertManager: viewModel.deviceManager?.glucoseAlertManager, alertStore: viewModel.deviceManager?.alertManager?.alertStore)) {
                LargeButton(
                    action: {},
                    includeArrow: false,
                    imageView: Image(systemName: "bell.fill")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30),
                    secondaryImageView: alertWarning,
                    label: NSLocalizedString("Alert Management", comment: "Alert Permissions button text"),
                    descriptiveText: NSLocalizedString("iOS Permissions and Mute All App Sounds", comment: "Alert Permissions descriptive text")
                )
                .accessibilityIdentifier("settingsViewAlertManagement")
            }
            NavigationLink(destination: LiveActivityManagementView()) {
                LargeButton(
                    action: {},
                    includeArrow: false,
                    imageView: Image(systemName: "rectangle.on.rectangle")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30),
                    label: NSLocalizedString("Live Activity", comment: "Live Activity settings button text"),
                    descriptiveText: NSLocalizedString("Lock Screen, Dynamic Island, and CarPlay display", comment: "Live Activity settings descriptive text")
                )
                .accessibilityIdentifier("settingsViewLiveActivity")
            }
            NavigationLink(destination: DisplaySettingsView()) {
                LargeButton(
                    action: {},
                    includeArrow: false,
                    imageView: Image(systemName: "chart.line.uptrend.xyaxis")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30),
                    label: NSLocalizedString("Display", comment: "Display settings button text"),
                    descriptiveText: NSLocalizedString("Chart scale, time window and now line", comment: "Display settings descriptive text")
                )
            }
        }
    }

    @ViewBuilder
    private var statisticsSection: some View {
        if let glucoseStore = viewModel.deviceManager?.glucoseStore {
            Section {
                // The new interface's Trends and Logbook tabs cover these.
                if viewModel.historyProvider != nil && !LoopInterfacePreference.useRedesign {
                    LargeButton(
                        action: { sheet = .trends },
                        // Opens a sheet, but sits among navigation rows, so it shows their chevron.
                        arrowLikeNavigationLink: true,
                        imageView: Image(systemName: "chart.bar.doc.horizontal")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 30),
                        label: NSLocalizedString("Trends", comment: "Trends settings button text"),
                        descriptiveText: NSLocalizedString("Time in range, daily pattern, insulin per day and Loop status", comment: "Trends settings descriptive text")
                    )
                    .accessibilityIdentifier("settingsViewTrends")
                    LargeButton(
                        action: { sheet = .logbook },
                        arrowLikeNavigationLink: true,
                        imageView: Image(systemName: "list.bullet.rectangle")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 30),
                        label: NSLocalizedString("Logbook", comment: "Logbook settings button text"),
                        descriptiveText: NSLocalizedString("Boluses, basal changes, carbs and pump events from the last 7 days", comment: "Logbook settings descriptive text")
                    )
                    .accessibilityIdentifier("settingsViewLogbook")
                }
                NavigationLink(destination: currentSetupView(glucoseStore: glucoseStore)) {
                    LargeButton(
                        action: {},
                        includeArrow: false,
                        imageView: Image(systemName: "clock.arrow.circlepath")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 30),
                        label: NSLocalizedString("Current Setup", comment: "Current setup settings button text"),
                        descriptiveText: currentSetupDescriptiveText
                    )
                    .accessibilityIdentifier("settingsViewCurrentSetup")
                }
                .task {
                    setupChange = try? await viewModel.setupHistory?().latest
                }
            }
        }
    }

    func currentSetupView(glucoseStore: GlucoseStore) -> some View {
        CurrentSetupView(viewModel: CurrentSetupViewModel(
            selected: setupChange,
            loadHistory: { [viewModel] in try await viewModel.setupHistory?() ?? SetupHistory(settings: [], experiments: []) },
            glucoseStore: glucoseStore,
            insulinDeliveryHistory: viewModel.insulinDeliveryHistory,
            outcomesPackageBuilder: viewModel.outcomesPackageBuilder
        ))
    }

    private var currentSetupDescriptiveText: String {
        guard let setupChange else {
            return NSLocalizedString("How long your settings have been unchanged", comment: "Current setup settings descriptive text before the setup is known")
        }
        guard let changed = setupChange.shortDescription else {
            return setupChange.durationDescription
        }
        return String(format: NSLocalizedString("%1$@ · Last change: %2$@", comment: "Current setup settings descriptive text (1: time since the last change, 2: what changed)"), setupChange.durationDescription, changed)
    }

    private func healthKitSharingStatus(for type: HKObjectType) -> HKAuthorizationStatus {
        viewModel.deviceManager?.healthKitSharingStatus(for: type) ?? .notDetermined
    }

    var healthAccessDenied: Bool {
        healthKitSharingStatus(for: HealthKitSampleStore.glucoseType) == .sharingDenied
            || healthKitSharingStatus(for: HealthKitSampleStore.insulinQuantityType) == .sharingDenied
    }

    @ViewBuilder
    private var healthAccessWarning: some View {
        if healthAccessDenied {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.critical)
                .accessibilityIdentifier("settingsViewHealthAccessWarning")
        }
    }

    var healthAccessView: some View {
        HealthAccessView(
            glucoseSharingStatus: { healthKitSharingStatus(for: HealthKitSampleStore.glucoseType) },
            insulinSharingStatus: { healthKitSharingStatus(for: HealthKitSampleStore.insulinQuantityType) },
            carbSharingStatus: { healthKitSharingStatus(for: HealthKitSampleStore.carbType) },
            exerciseDataSharing: viewModel.exerciseDataSharing
        )
    }

    private var healthAccessSection: some View {
        Section {
            NavigationLink(destination: healthAccessView) {
                LargeButton(
                    action: {},
                    includeArrow: false,
                    imageView: Image(systemName: "heart.fill")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30),
                    secondaryImageView: healthAccessWarning,
                    label: NSLocalizedString("Apple Health", comment: "Apple Health settings button text"),
                    descriptiveText: NSLocalizedString("Glucose, Insulin, and Carb Data Access", comment: "Apple Health settings descriptive text")
                )
                .accessibilityIdentifier("settingsViewHealthAccess")
            }
        }
    }

    var therapySettingsView: some View {
        let settings = viewModel.therapySettings()
        return TherapySettingsView(
            mode: .settings,
            viewModel: TherapySettingsViewModel(
                therapySettings: settings,
                delegate: viewModel.therapySettingsViewModelDelegate
            )
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(
                    item: TherapySettingsTextFormatter(glucoseUnit: displayGlucosePreference.unit).string(from: settings),
                    subject: Text(TherapySettingsTextFormatter.title)
                ) {
                    Label {
                        Text("Share Therapy Settings", comment: "Accessibility label for the therapy settings share button")
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .environmentObject(displayGlucosePreference)
        .environment(\.dismissAction, self.dismiss)
        .environment(\.appName, self.appName)
        .environment(\.chartColorPalette, .primary)
        .environment(\.carbTintColor, self.carbTintColor)
        .environment(\.glucoseTintColor, self.glucoseTintColor)
        .environment(\.guidanceColors, self.guidanceColors)
        .environment(\.insulinTintColor, self.insulinTintColor)
    }

    @ViewBuilder
    private var interfaceSection: some View {
        Section(footer: Text(NSLocalizedString("The new interface adds Trends and Logbook tabs. Turn it off to go back to the classic status screen; Settings closes to switch.", comment: "Footer for the interface choice in settings"))) {
            Toggle(NSLocalizedString("New Interface", comment: "Title of the toggle for the redesigned interface"), isOn: Binding(
                get: { LoopInterfacePreference.useRedesign },
                set: { LoopInterfacePreference.useRedesign = $0 }
            ))
        }
        Section {
            NavigationLink(destination: AppearanceSettingsView()) {
                Text(NSLocalizedString("Appearance and App Icon", comment: "Title of the row that opens the appearance and app icon settings"))
            }
        }
    }

    private var therapySection: some View {
        Section {
            NavigationLink(destination: therapySettingsView) {
                LargeButton(action: {},
                            includeArrow: false,
                            imageView: Image("Therapy Icon"),
                            label: NSLocalizedString("Therapy Settings", comment: "Title text for button to Therapy Settings"),
                            descriptiveText: NSLocalizedString("Diabetes Treatment", comment: "Descriptive text for Therapy Settings"))
                .accessibilityIdentifier("button_TherapySettings")
            }

            ForEach(pluginMenuItems.filter {$0.section == .configuration}) { item in
                item.view
            }

            if FeatureFlags.allowAlgorithmExperiments {
                algorithmExperimentsSection
            }
        }
    }

    private var presetsSection: some View {
        Section {
            LargeButton(
                action: { sheet = .presets },
                includeArrow: true,
                imageView: Image("Presets Icon"),
                label: NSLocalizedString("Presets", comment: "Title text for button to Preset Settings"),
                descriptiveText: NSLocalizedString("Temporary Settings Adjustments", comment: "Descriptive text for Preset Settings")
            ).accessibilityIdentifier("button_Presets")
        }
    }

    var pluginMenuItems: [PluginMenuItem<some View>] {
        self.viewModel.availableSupports.flatMap { plugin in
            plugin.configurationMenuItems().enumerated().map { index, item in
                PluginMenuItem(section: item.section, view: item.view, pluginIdentifier: plugin.pluginIdentifier, offset: index)
            }
        }
    }

    private var deviceSettingsSection: some View {
        Section(header: SectionHeader(label: NSLocalizedString("Devices", comment: ""))) {
            pumpSection
                .accessibilityIdentifier("settingsViewInsulinPump")
            
            cgmSection
                .accessibilityIdentifier("settingsViewCGM")
        }
    }
    
    @ViewBuilder
    private var pumpSection: some View {
        if viewModel.pumpManagerSettingsViewModel.isSetUp() {
            LargeButton(action: self.viewModel.pumpManagerSettingsViewModel.didTap,
                        includeArrow: true,
                        imageView: deviceImage(uiImage: viewModel.pumpManagerSettingsViewModel.image()),
                        label: viewModel.pumpManagerSettingsViewModel.name(),
                        descriptiveText: NSLocalizedString("Insulin Pump", comment: "Descriptive text for Insulin Pump"))
        } else if viewModel.isOnboardingComplete {
            LargeButton(action: { pluginPicker = .pumpPicker },
                        includeArrow: false,
                        imageView: plusImage,
                        label: NSLocalizedString("Add Pump", comment: "Title text for button to add pump device"),
                        descriptiveText: NSLocalizedString("Tap here to set up a pump", comment: "Descriptive text for button to add pump device"))
        }
    }

    @ViewBuilder
    private var cgmSection: some View {
        if viewModel.cgmManagerSettingsViewModel.isSetUp() {
            LargeButton(action: self.viewModel.cgmManagerSettingsViewModel.didTap,
                        includeArrow: true,
                        imageView: deviceImage(uiImage: viewModel.cgmManagerSettingsViewModel.image()),
                        label: viewModel.cgmManagerSettingsViewModel.name(),
                        descriptiveText: NSLocalizedString("Continuous Glucose Monitor", comment: "Descriptive text for Continuous Glucose Monitor"))
        } else {
            LargeButton(action: { pluginPicker = .cgmPicker },
                        includeArrow: false,
                        imageView: plusImage,
                        label: NSLocalizedString("Add CGM", comment: "Title text for button to add CGM device"),
                        descriptiveText: NSLocalizedString("Tap here to set up a CGM", comment: "Descriptive text for button to add CGM device"))
        }
    }
    
    private var favoriteFoodsSection: some View {
        Section {
            LargeButton(action: { sheet = .favoriteFoods },
                        includeArrow: true,
                        imageView: Image("Favorite Foods Icon").renderingMode(.template).foregroundColor(carbTintColor),
                        label: NSLocalizedString("Favorite Foods", comment: "Title text for button to Favorite Foods"),
                        descriptiveText: NSLocalizedString("Simplify Carb Entry", comment: "Subheading for Favorite Foods in Settings"))
        }
    }
    
    @ViewBuilder
    private func pluginPickerView(for picker: Destination.PluginPicker) -> some View {
        switch picker {
        case .pumpPicker:
            PluginPickerView(
                pluginType: .pump,
                items: viewModel.pumpManagerSettingsViewModel.availableDevices.map { PluginPickerView.Item($0) },
                onSelect: { item in
                    if let device = viewModel.pumpManagerSettingsViewModel.availableDevices.first(where: { $0.identifier == item.id }) {
                        pluginSelection = { viewModel.pumpManagerSettingsViewModel.didTapAdd(device) }
                    }
                    pluginPicker = nil
                },
                onCancel: { pluginPicker = nil }
            )
        case .cgmPicker:
            PluginPickerView(
                pluginType: .cgm,
                items: viewModel.cgmManagerSettingsViewModel.availableDevices.map { PluginPickerView.Item($0) },
                onSelect: { item in
                    if let device = viewModel.cgmManagerSettingsViewModel.availableDevices.first(where: { $0.identifier == item.id }) {
                        pluginSelection = { viewModel.cgmManagerSettingsViewModel.didTapAdd(device) }
                    }
                    pluginPicker = nil
                },
                onCancel: { pluginPicker = nil }
            )
        case .servicePicker:
            PluginPickerView(
                pluginType: .service,
                items: viewModel.servicesViewModel.inactiveServices().map { PluginPickerView.Item($0) },
                onSelect: { item in
                    if let service = viewModel.servicesViewModel.inactiveServices().first(where: { $0.identifier == item.id }) {
                        pluginSelection = { viewModel.servicesViewModel.didTapAddService(service) }
                    }
                    pluginPicker = nil
                },
                onCancel: { pluginPicker = nil }
            )
        }
    }

    private var servicesSection: some View {
        Section(header: SectionHeader(label: NSLocalizedString("Services", comment: "The title of the services section in settings"))) {
            ForEach(viewModel.servicesViewModel.activeServices().indices, id: \.self) { index in
                LargeButton(action: { self.viewModel.servicesViewModel.didTapService(index) },
                            includeArrow: true,
                            imageView: self.serviceImage(uiImage: (self.viewModel.servicesViewModel.activeServices()[index] as? ServiceUI)?.image),
                            label: self.viewModel.servicesViewModel.activeServices()[index].localizedTitle,
                            descriptiveText: "")
            }
            if viewModel.servicesViewModel.inactiveServices().count > 0 {
                LargeButton(action: { pluginPicker = .servicePicker },
                            includeArrow: false,
                            imageView: plusImage,
                            label: NSLocalizedString("Add Service", comment: "The title of the add service button in settings"),
                            descriptiveText: NSLocalizedString("Tap here to set up a Service", comment: "The descriptive text of the add service button in settings"))
            }
        }
    }

    var showsDeleteTestingData: Bool {
        (viewModel.pumpManagerSettingsViewModel.isTestingDevice || viewModel.cgmManagerSettingsViewModel.isTestingDevice) && viewModel.showDeleteTestData
    }

    private var deleteDataSection: some View {
        Section {
            if viewModel.pumpManagerSettingsViewModel.isTestingDevice {
                Button(action: { alert = .deletePumpData }) {
                    HStack {
                        Spacer()
                        Text("Delete Testing Pump Data").accentColor(.destructive)
                        Spacer()
                    }
                }
            }
            if viewModel.cgmManagerSettingsViewModel.isTestingDevice {
                Button(action: { alert = .deleteCGMData }) {
                    HStack {
                        Spacer()
                        Text("Delete Testing CGM Data").accentColor(.destructive)
                        Spacer()
                    }
                }
            }
            if viewModel.cgmManagerSettingsViewModel.isTestingDevice,
               viewModel.pumpManagerSettingsViewModel.isTestingDevice
            {
                Button(action: { alert = .deleteAllTestingData }) {
                    HStack {
                        Spacer()
                        Text("Delete All Testing Data").accentColor(.destructive)
                        Spacer()
                    }
                }
            }
        }
    }
    
    private func makeDeleteAlert<T>(for model: DeviceViewModel<T>) -> SwiftUI.Alert {
        return SwiftUI.Alert(title: Text("Delete Testing Data"),
                             message: Text("Are you sure you want to delete all your \(model.name()) Data?\n(This action is not reversible)", comment: "Confirmation before you delete all your Simulated Test Devices data"),
                             primaryButton: .cancel(),
                             secondaryButton: .destructive(Text("Delete"), action: model.deleteTestingDataFunc()))
    }
    
    private var supportSection: some View {
        Section(header: SectionHeader(label: NSLocalizedString("Support", comment: "The title of the support section in settings"))) {
            ForEach(pluginMenuItems.filter( { $0.section == .support })) {
                $0.view
            }

            buildInfoRows
        }
    }

    @ViewBuilder
    var buildInfoRows: some View {
        supportInfoRow(NSLocalizedString("Version", comment: "Label for the app version row in the Support section"), value: Text(localizedAppNameAndVersion))

        if let branch = BuildDetails.default.workspaceGitBranch ?? BuildDetails.default.gitBranch {
            supportInfoRow(NSLocalizedString("Branch", comment: "Label for the git branch row in the Support section"), value: Text(branch))
        }

        if let revision = BuildDetails.default.workspaceGitRevision ?? BuildDetails.default.gitRevision {
            supportInfoRow(NSLocalizedString("Revision", comment: "Label for the git revision row in the Support section"), value: Text(revision))
        }

        if !BuildDetails.default.customizations.isEmpty {
            supportInfoRow(NSLocalizedString("Customizations", comment: "Label for the build customizations row in the Support section"), value: Text(BuildDetails.default.customizations.joined(separator: ", ")))
        }

        supportInfoRow(NSLocalizedString("Launched", comment: "Label for the app launch time row in the Support section"), value: Text(Self.launchDate.formatted(date: .abbreviated, time: .shortened)))

        supportInfoRow(NSLocalizedString("Running For", comment: "Label for the time since app launch row in the Support section"), value: Text(Self.launchDate, style: .relative))
    }

    private func supportInfoRow(_ label: String, value: Text) -> some View {
        HStack {
            Text(label)
            Spacer()
            value
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private static let launchDate: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else {
            return Date()
        }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()
    
    /// When this build stops working, for DIY builds: a TestFlight build after 90 days, or a provisioning profile.
    struct AppExpiration {
        let header: String
        let label: String
        /// The time left or, near the end, a full sentence that it will stop working.
        let message: String
        let footer: String?
        let isNear: Bool
        let updateURL: URL

        static var current: AppExpiration? {
            let isTestFlight = AppExpirationAlerter.isTestFlightBuild()
            let date = AppExpirationAlerter.calculateExpirationDate(isTestFlight: isTestFlight)
            let readableDate = date.map(SettingsView.dateFormatter.string(from:))
            let isNear = date.map(AppExpirationAlerter.isNearExpiration) ?? false
            let message = AppExpirationAlerter.createProfileExpirationSettingsMessage(expirationDate: date)

            if isTestFlight {
                return AppExpiration(
                    header: NSLocalizedString("TestFlight", comment: "Settings app TestFlight section"),
                    label: NSLocalizedString("TestFlight Expiration", comment: "Settings TestFlight expiration view"),
                    message: message,
                    footer: readableDate.map { NSLocalizedString("TestFlight expires ", comment: "Time that build expires") + $0 },
                    isNear: isNear,
                    updateURL: URL(string: "https://loopkit.github.io/loopdocs/gh-actions/gh-update/")!
                )
            } else if let readableDate {
                return AppExpiration(
                    header: NSLocalizedString("App Profile", comment: "Settings app profile section"),
                    label: NSLocalizedString("Profile Expiration", comment: "Settings App Profile expiration view"),
                    message: message,
                    footer: NSLocalizedString("Profile expires ", comment: "Time that profile expires") + readableDate,
                    isNear: isNear,
                    updateURL: URL(string: "https://loopkit.github.io/loopdocs/build/updating/")!
                )
            }
            return nil
        }
    }

    /*
     DIY loop specific component to show users the amount of time remaining on their build before a rebuild is necessary.
     */
    @ViewBuilder
    var appExpirationSection: some View {
        if let expiration = AppExpiration.current {
            Section {
                if expiration.isNear {
                    Text(expiration.message).foregroundColor(inRedesign(LoopDesign.Palette.statusCritical, classic: .red))
                } else {
                    HStack {
                        Text(expiration.label)
                        Spacer()
                        Text(expiration.message).foregroundColor(Color.secondary)
                    }
                }
                howToUpdateButton(expiration)
            } header: {
                SectionHeader(label: expiration.header)
            } footer: {
                if let footer = expiration.footer {
                    Text(footer)
                }
            }
        }
    }

    func howToUpdateButton(_ expiration: AppExpiration) -> some View {
        Button(action: {
            UIApplication.shared.open(expiration.updateURL)
        }) {
            Text(NSLocalizedString("How to update (LoopDocs)", comment: "The title text for how to update"))
        }
    }

    private static var dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .long
        dateFormatter.timeStyle = .short
        return dateFormatter // formats date like "February 4, 2023 at 2:35 PM"
    }()

    private var plusImage: some View {
        Image(systemName: "plus.circle")
            .resizable()
            .scaledToFit()
            .accentColor(Color(.systemGray))
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
    }
    
    @ViewBuilder
    private func deviceImage(uiImage: UIImage?) -> some View {
        if let uiImage = uiImage {
            Image(uiImage: uiImage)
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
        } else {
            Spacer()
        }
    }
    
    @ViewBuilder
    private func serviceImage(uiImage: UIImage?) -> some View {
        deviceImage(uiImage: uiImage)
    }
}  // end extension SettingsView

// MARK: - LargeButton

fileprivate struct LargeButton<Content: View, SecondaryContent: View>: View {
    
    let action: () -> Void
    var includeArrow: Bool
    var arrowLikeNavigationLink: Bool
    let imageView: Content
    let secondaryImageView: SecondaryContent
    let label: String
    let descriptiveText: String
    
    init(
        action: @escaping () -> Void,
        includeArrow: Bool = true,
        arrowLikeNavigationLink: Bool = false,
        imageView: Content,
        secondaryImageView: SecondaryContent = EmptyView(),
        label: String,
        descriptiveText: String
    ) {
        self.action = action
        self.includeArrow = includeArrow
        self.arrowLikeNavigationLink = arrowLikeNavigationLink
        self.imageView = imageView
        self.secondaryImageView = secondaryImageView
        self.label = label
        self.descriptiveText = descriptiveText
    }

    // TODO: The design doesn't show this, but do we need to consider different values here for different size classes?
    private let spacing: CGFloat = 15
    private let imageWidth: CGFloat = 60
    private let imageHeight: CGFloat = 60
    private let secondaryImageWidth: CGFloat = 30
    private let secondaryImageHeight: CGFloat = 30
    private let topBottomPadding: CGFloat = 10
    
    public var body: some View {
        Button(action: action) {
            HStack {
                HStack(spacing: spacing) {
                    imageView.frame(maxWidth: imageWidth, maxHeight: imageHeight)
                    VStack(alignment: .leading) {
                        Text(label)
                            .foregroundColor(.primary)
                        DescriptiveText(label: descriptiveText)
                    }
                }
                
                if !(secondaryImageView is EmptyView) || includeArrow {
                    Spacer()
                }
                
                if !(secondaryImageView is EmptyView) {
                    secondaryImageView.frame(width: secondaryImageWidth, height: secondaryImageHeight)
                }
                
                if includeArrow {
                    // TODO: Ick. I can't use a NavigationLink because we're not Navigating, but this seems worse somehow.
                    if arrowLikeNavigationLink {
                        Image(systemName: "chevron.forward")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                            .padding(.trailing, 1)
                    } else {
                        Image(systemName: "chevron.right").foregroundColor(.gray).font(.footnote)
                    }
                }
            }
            .padding(EdgeInsets(top: topBottomPadding, leading: 0, bottom: topBottomPadding, trailing: 0))
        }
    }
}

public struct SettingsView_Previews: PreviewProvider {
        
    public static var previews: some View {
        let displayGlucosePreference = DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter)
        let viewModel = SettingsViewModel.preview
        return Group {
            SettingsView(viewModel: viewModel, localizedAppNameAndVersion: "Loop Demo V1")
                .colorScheme(.light)
                .previewDevice(PreviewDevice(rawValue: "iPhone SE 2"))
                .previewDisplayName("SE light")
                .environmentObject(displayGlucosePreference)
            
            SettingsView(viewModel: viewModel, localizedAppNameAndVersion: "Loop Demo V1")
                .colorScheme(.dark)
                .previewDevice(PreviewDevice(rawValue: "iPhone 11 Pro Max"))
                .previewDisplayName("11 Pro dark")
                .environmentObject(displayGlucosePreference)
        }
    }
}

enum DisplayPreference {
    static let nowLine = "DisplayNowLine"
    static let fixedGlucoseScale = "DisplayFixedGlucoseScale"
    static let historyHours = "DisplayHistoryHours"
}

struct DisplaySettingsView: View {
    @AppStorage(DisplayPreference.nowLine) private var nowLine = false
    @AppStorage(DisplayPreference.fixedGlucoseScale) private var fixedGlucoseScale = false
    @AppStorage(DisplayPreference.historyHours) private var historyHours = 0
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference

    private var fixedScaleRange: String {
        let values = GlucoseChart.fixedScaleAxisValues(for: displayGlucosePreference.unit)
        let formatter = displayGlucosePreference.formatter.numberFormatter
        return "\(formatter.string(from: values.first! as NSNumber) ?? "")–\(formatter.string(from: values.last! as NSNumber) ?? "")"
    }

    var body: some View {
        List {
            Section(footer: Text("A vertical line marking the current time on each chart.")) {
                Toggle("Now Line", isOn: $nowLine)
            }
            Section(header: Text("Glucose Scale"), footer: Text("Fixed keeps the glucose chart at \(fixedScaleRange) \(displayGlucosePreference.unit.localizedShortUnitString) so every glance uses the same scale. Auto zooms to fit recent and forecast glucose.")) {
                Picker("Glucose Scale", selection: $fixedGlucoseScale) {
                    Text("Auto").tag(false)
                    Text("Fixed \(fixedScaleRange)").tag(true)
                }
                .pickerStyle(.segmented)
            }
            Section(header: Text("Time Window"), footer: Text("The full forecast covers your insulin action time.")) {
                Picker("Time Window", selection: $historyHours) {
                    timeWindowRow("Full Forecast", detail: "As much history as fits").tag(0)
                    timeWindowRow("3 Hours", detail: "3 h back, 3 h ahead").tag(3)
                    timeWindowRow("6 Hours", detail: "6 h back, full forecast").tag(6)
                    timeWindowRow("12 Hours", detail: "12 h back, full forecast").tag(12)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        .insetGroupedListStyle()
        .navigationTitle("Display")
    }

    private func timeWindowRow(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading) {
            Text(title)
            Text(detail).font(.footnote).foregroundColor(.secondary)
        }
    }
}
