//
//  StatusTableViewController.swift
//  Naterade
//
//  Created by Nathan Racklyeft on 9/6/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved.
//

import UIKit
import SwiftUI
import Intents
import LoopCore
import LoopKit
import LoopKitUI
import LoopTestingKit
import LoopUI
import SwiftCharts
import os.log
import Combine
import WidgetKit

private extension RefreshContext {
    static let all: Set<RefreshContext> = [.status, .glucose, .insulin, .carbs, .targets]
}

@MainActor
final class StatusTableViewController: LoopChartsTableViewController {

    private let log = OSLog(category: "StatusTableViewController")

    lazy var carbFormatter: QuantityFormatter = QuantityFormatter(for: .gram)
    
    lazy var insulinFormatter: QuantityFormatter = {
        let formatter = QuantityFormatter(for: .internationalUnit)
        formatter.numberFormatter.maximumFractionDigits = 2
        return formatter
    }()

    var onboardingManager: OnboardingManager!

    var testingScenariosManager: TestingScenariosManager!

    var alertPermissionsChecker: AlertPermissionsChecker!

    var settingsManager: SettingsManager!

    var temporaryPresetsManager: TemporaryPresetsManager!

    var loopManager: LoopDataManager!

    var alertMuter: AlertMuter!

    var supportManager: SupportManager!

    var diagnosticReportGenerator: DiagnosticReportGenerator!

    var analyticsServicesManager: AnalyticsServicesManager?

    var servicesManager: ServicesManager!

    var simulatedData: SimulatedData!

    var carbStore: CarbStore!

    var doseStore: DoseStore!

    var criticalEventLogExportManager: CriticalEventLogExportManager!
    
    var statusTableViewModel: StatusTableViewModel!
    
    lazy private var cancellables = Set<AnyCancellable>()
    
    var statusBarBackgroundView: UIView?

    override func viewDidLoad() {

        super.viewDidLoad()
      
        statusTableViewModel.settingsViewModel.delegate = self
        statusTableViewModel.settingsViewModel.servicesViewModel.delegate = self
        statusTableViewModel.settingsViewModel.pumpManagerSettingsViewModel.didTap = { [weak self] in
            self?.onPumpTapped()
        }
        statusTableViewModel.settingsViewModel.pumpManagerSettingsViewModel.didTapAdd = { [weak self] in
            self?.addPumpManager(withIdentifier: $0.identifier)
        }
        statusTableViewModel.settingsViewModel.cgmManagerSettingsViewModel.didTap = { [weak self] in
            self?.onCGMTapped()
        }
        statusTableViewModel.settingsViewModel.cgmManagerSettingsViewModel.didTapAdd = { [weak self] in
            self?.addCGMManager(withIdentifier: $0.identifier)
        }

        tableView.register(BolusProgressTableViewCell.nib(), forCellReuseIdentifier: BolusProgressTableViewCell.className)
        tableView.register(InsulinSuspendedTableViewCell.nib(), forCellReuseIdentifier: InsulinSuspendedTableViewCell.className)
        tableView.register(RecentGlucoseTableViewCell.nib(), forCellReuseIdentifier: RecentGlucoseTableViewCell.className)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.nowHostingCellIdentifier)

        applyDisplayPreferences()

        registerPumpManager()
        registerCGMManager()

        let notificationCenter = NotificationCenter.default

        notificationObservers += [
            notificationCenter.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.displayPreferencesSnapshot != self.currentDisplayPreferences else { return }
                    self.applyDisplayPreferences()
                    self.refreshContext = RefreshContext.all
                    self.tableView.reloadSections(IndexSet(integer: Section.charts.rawValue), with: .none)
                    Task { await self.reloadData() }
                }
            },
            notificationCenter.addObserver(forName: .LoopDataUpdated, object: nil, queue: nil) { note in
                let rawContext = note.userInfo?[LoopDataManager.LoopUpdateContextKey] as! LoopUpdateContext.RawValue
                let context = LoopUpdateContext(rawValue: rawContext)
                Task { @MainActor [weak self] in
                    switch context {
                    case .none, .insulin?:
                        self?.refreshContext.formUnion([.status, .insulin])
                    case .preferences?:
                        self?.refreshContext.formUnion([.status, .targets])
                    case .carbs?:
                        self?.refreshContext.update(with: .carbs)
                    case .glucose?:
                        self?.refreshContext.formUnion([.glucose, .carbs])
                    case .forecast?:
                        self?.refreshContext.update(with: .glucose)
                    }

                    self?.hudView?.loopCompletionHUD.loopInProgress = false
                    await self?.reloadData(animated: true)
                }

                WidgetCenter.shared.reloadAllTimelines()
            },
            notificationCenter.addObserver(forName: .LoopRunning, object: nil, queue: nil) { _ in
                Task { @MainActor [weak self] in
                    self?.hudView?.loopCompletionHUD.loopInProgress = true
                }
            },
            notificationCenter.addObserver(forName: .LoopCycleCompleted, object: nil, queue: nil) { _ in
                Task { @MainActor [weak self] in
                    self?.hudView?.loopCompletionHUD.loopInProgress = false
                }
            },
            notificationCenter.addObserver(forName: .PumpManagerChanged, object: deviceManager, queue: nil) { (notification: Notification) in
                Task { @MainActor [weak self] in
                    self?.registerPumpManager()
                    self?.configurePumpManagerHUDViews()
                    await self?.reloadData()
                }
            },
            notificationCenter.addObserver(forName: .CGMManagerChanged, object: deviceManager, queue: nil) { (notification: Notification) in
                Task { @MainActor [weak self] in
                    self?.registerCGMManager()
                    self?.configureCGMManagerHUDViews()
                    await self?.reloadData()
                }
            },
            notificationCenter.addObserver(forName: .PumpEventsAdded, object: deviceManager, queue: nil) { (notification: Notification) in
                Task { @MainActor [weak self] in
                    self?.refreshContext.update(with: .insulin)
                    await self?.reloadData(animated: true)
                }
            },
        ]

        withObservationTracking(of: self.settingsManager.dosingEnabled) { [weak self] enabled in
            self?.automaticDosingStatusChanged(enabled)
        }

        alertMuter.$configuration
            .removeDuplicates()
            .dropFirst()
            .sink { _ in
                Task { @MainActor in
                    self.refreshContext.update(with: .status)
                    await self.reloadData(animated: true)
                }
            }
            .store(in: &cancellables)

        // A CGM's session starting or ending changes its status highlight
        // without a glucose reading to refresh the HUD.
        deviceManager.$cgmHasValidSensorSession
            .removeDuplicates()
            .dropFirst()
            .sink { _ in
                Task { @MainActor in
                    self.refreshContext.update(with: .status)
                    await self.reloadData(animated: true)
                }
            }
            .store(in: &cancellables)
        
        loopManager.$lastLoopCompleted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] lastLoopCompleted in
                self?.hudView?.loopCompletionHUD.lastLoopCompleted = lastLoopCompleted
            }
            .store(in: &cancellables)
        
        loopManager.$publishedMostRecentGlucoseDataDate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mostRecentGlucoseDataDate in
                self?.hudView?.loopCompletionHUD.mostRecentGlucoseDataDate = mostRecentGlucoseDataDate
            }
            .store(in: &cancellables)
        
        loopManager.$publishedMostRecentPumpDataDate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mostRecentPumpDataDate in
                self?.hudView?.loopCompletionHUD.mostRecentPumpDataDate = mostRecentPumpDataDate
            }
            .store(in: &cancellables)

        if usesRedesign {
            // The check finishes after the screen appears, so a change would otherwise wait for the next reload.
            alertPermissionsChecker.$notificationCenterSettings
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.showAlarmsOnNow() }
                .store(in: &cancellables)
        }

        if let gestureRecognizer = charts.gestureRecognizer {
            tableView.addGestureRecognizer(gestureRecognizer)
        }

        tableView.estimatedRowHeight = 74

        // Estimate an initial value
        landscapeMode = ActionTabBarMetrics.isCompactHeight

        addScenarioStepGestureRecognizers()

        setupPresetsStatusBar()

        if usesRedesign {
            tableView.backgroundColor = .systemGroupedBackground
            tableView.separatorStyle = .none
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()

        if !visible {
            refreshContext.formUnion(RefreshContext.all)
        }
    }

    private var appearedOnce = false
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        navigationController?.setNavigationBarHidden(true, animated: animated)
        navigationController?.setToolbarHidden(true, animated: animated)
        
        alertPermissionsChecker.checkNow()

        updateBolusProgress()

        onboardingManager.$isComplete
            .merge(with: onboardingManager.$isSuspended)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.statusTableViewModel.settingsViewModel.isOnboardingComplete = self.onboardingManager.isComplete
                    self.refreshContext.update(with: .status)
                    await self.reloadData(animated: true)
                }
            }
            .store(in: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {

        super.viewDidAppear(animated)

        if !appearedOnce {
            appearedOnce = true
            Task { @MainActor in
                self.log.debug("[reloadData] after HealthKit authorization")
                await self.reloadData()
            }
        }

        onscreen = true

        analyticsServicesManager?.didDisplayStatusScreen()

        deviceManager.checkDeliveryUncertaintyState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        onscreen = false

        if presentedViewController == nil {
            navigationController?.setNavigationBarHidden(false, animated: animated)
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateTopContentInset()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        refreshContext.update(with: .size(size))

        maybeOpenDebugMenu()

        super.viewWillTransition(to: size, with: coordinator)
    }

    // MARK: - State

    // This reflects whether the application is active 
    override var active: Bool {
        didSet {
            hudView?.loopCompletionHUD.assertTimer(active)
            updateHUDActive()
        }
    }

    // This is similar to the visible property, but is set later, on viewDidAppear, to be
    // suitable for animations that should be seen in their entirety.
    var onscreen: Bool = false {
        didSet {
            updateHUDActive()
            loopManager.startGlucoseValueStalenessTimerIfNeeded()
        }
    }
    
    private var bolusState: PumpManagerStatus.BolusState = .noBolus {
        didSet {
            if oldValue != bolusState {
                switch bolusState {
                case .inProgress(let doseNew):
                    if case .inProgress(let doseOld) = oldValue, doseNew.isSameDelivery(as: doseOld) {
                        break
                    }
                    // A different bolus is being delivered. This includes starting one straight out of
                    // .canceling: the reporter still tracks the bolus that was just stopped, and reusing
                    // it reports that bolus's delivered units against the new bolus's programmed units.
                    observeBolus(doseNew)
                    if let cancellation, !cancellation.dose.isSameDelivery(as: doseNew) {
                        self.cancellation = nil
                    }
                    // A bolus that starts while the previous one's "canceled" row is still showing must
                    // take the row over, or there is nothing to tap to stop it.
                    canceledDose = nil
                    // Seed any visible cell, which otherwise keeps the previous bolus's values until the
                    // first progress callback — and gets none at all while the app is in the background.
                    if let progressCell = tableView.cellForRow(at: IndexPath(row: StatusRow.status.rawValue, section: Section.status.rawValue)) as? BolusProgressTableViewCell {
                        progressCell.configuration = .bolusing(delivered: 0, ofTotalVolume: doseNew.programmedUnits)
                        // A tap acts on the mode, so it has to be about the bolus the row now names.
                        statusRowMode = .bolusing(dose: doseNew)
                    }
                    // At large text the Bolus button is a screen down, so bring the card with Stop on it into view.
                    if usesRedesign, doseNew.automatic != true {
                        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: true)
                    }
                case .canceling where cancellation == nil:
                    followCancelFromElsewhere()
                default:
                    break
                }
                if usesRedesign {
                    // Now follows the pump at once; the reload then attaches to the bolus's progress.
                    statusRowMode = determineStatusRowMode()
                    refreshContext.update(with: .status)
                    Task { await reloadData(animated: true) }
                }
            }
        }
    }
    
    private func setupPresetsStatusBar() {
        // The redesign has one ground from edge to edge, which the table view draws itself.
        guard !usesRedesign else { return }
        let backgroundContainerView = UIView()
        backgroundContainerView.backgroundColor = .systemBackground
        let statusBarBackgroundView = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 0))
        statusBarBackgroundView.autoresizingMask = .flexibleWidth
        self.statusBarBackgroundView = statusBarBackgroundView
        backgroundContainerView.addSubview(statusBarBackgroundView)
        tableView.backgroundView = backgroundContainerView
        
        updateStatusBar()
    }

    /// The bolus whose progress is on screen.
    private var bolusObservation: BolusObservation?
    /// Nil as well when its estimate has run out while the pump is still giving the bolus: how much has gone in isn't known.
    private var bolusProgressReporter: DoseProgressReporter? {
        guard let bolusObservation else { return nil }
        return bolusObservation.reporter.progress.isComplete && isPumpGiving(bolusObservation.dose) ? nil : bolusObservation.reporter
    }

    /// The attempt to stop a bolus that the pump hasn't answered yet. Until it does, late updates about that bolus
    /// mustn't bring Stop back.
    private var cancellation: BolusCancellation?
    /// How long to wait for the answer before going by what the pump reports again.
    private static let cancelAnswerTimeout: TimeInterval = 30

    private func observeBolus(_ dose: DoseEntry?) {
        if let bolusObservation {
            bolusObservation.reporter.removeObserver(bolusObservation)
        }
        bolusObservation = dose.flatMap { dose in
            deviceManager.pumpManager?.createBolusProgressReporter(reportingOn: DispatchQueue.main).map { reporter in
                BolusObservation(dose: dose, reporter: reporter) { [weak self] in self?.bolusDidProgress($0) }
            }
        }
        checkBolusCompletion()
    }

    /// A reporter that is already complete never calls.
    private func checkBolusCompletion() {
        if let bolusObservation, bolusObservation.reporter.progress.isComplete {
            bolusDidProgress(bolusObservation)
        }
    }

    private func bolusDidProgress(_ observation: BolusObservation) {
        // A bolus that has ended can still report after the next one has begun.
        guard observation === bolusObservation, !observation.hasCompleted else { return }
        updateBolusProgress()
        guard observation.reporter.progress.isComplete else { return }

        observation.hasCompleted = true
        Task {
            try? await Task.sleep(nanoseconds: NSEC_PER_SEC / 2)
            // Progress is mostly worked out from the time, and a slow pump can fall behind it. Stop has to stay until the
            // pump itself no longer reports this bolus.
            while observation === bolusObservation, isPumpGiving(observation.dose) {
                updateBolusProgress()
                try? await Task.sleep(nanoseconds: 2 * NSEC_PER_SEC)
            }
            // Only the bolus this was watching: by now another can have begun, and its card and Stop have to stay.
            if observation === bolusObservation {
                observeBolus(nil)
                if case .inProgress(let current) = bolusState, current.isSameDelivery(as: observation.dose) {
                    bolusState = .noBolus
                }
            }
            refreshContext.update(with: .insulin)
            await reloadData(animated: true)
        }
    }

    private func isPumpGiving(_ dose: DoseEntry) -> Bool {
        guard case .inProgress(let current)? = deviceManager.pumpManager?.status.bolusState else { return false }
        return current.isSameDelivery(as: dose)
    }

    // MARK: - Redesign

    /// Read once, so a table never mixes the two layouts; LoopAppManager rebuilds the screen when the preference changes.
    let usesRedesign = LoopInterfacePreference.useRedesign

    private static let nowHostingCellIdentifier = "NowHostingCell"

    private lazy var nowModel: NowModel = {
        let model = NowModel(deviceManager: deviceManager, loopDataManager: loopManager, settingsManager: settingsManager, temporaryPresetsManager: temporaryPresetsManager)
        model.isOnboardingComplete = { [weak self] in self?.onboardingManager.isComplete ?? false }
        return model
    }()

    private lazy var nowActions = NowActions(
        addCarbs: { [weak self] in self?.userTappedAddCarbs() },
        bolus: { [weak self] in self?.presentBolusScreen() },
        presets: { [weak self] in self?.presentPresets() },
        showPrediction: { [weak self] in self?.showPredictionFromNow() },
        showToday: { [weak self] in self?.showDay(Date()) },
        showInsulin: { [weak self] in self?.showInsulinDelivery(sender: self) },
        showCarbs: { [weak self] in self?.showCarbsFromNow() },
        pumpTapped: { [weak self] in self?.executeHUDTapAction(self?.deviceManager.didTapOnPumpStatus(), from: self?.view) },
        cgmTapped: { [weak self] in self?.executeHUDTapAction(self?.deviceManager.didTapOnCGMStatus(), from: self?.view) },
        loopStatusTapped: { [weak self] in self?.showLoopStatusFromNow() },
        statusTapped: { [weak self] in self?.tapClassicRow(in: .status) },
        stopBolus: { [weak self] in self?.stopBolus($0) },
        canceledBolusInfo: { [weak self] in self?.presentCanceledAutomaticBolusInfo() },
        presetTapped: { [weak self] in self?.showActivePreset() },
        alarmsTapped: { [weak self] in self?.tapClassicRow(in: .alertWarning) }
    )

    /// Now's cards act through the classic rows' own tap handling, so stopping a bolus, resuming insulin and
    /// unmuting work the same way in both interfaces.
    private func tapClassicRow(in section: Section) {
        tableView(tableView, didSelectRowAt: IndexPath(row: 0, section: section.rawValue))
    }

    /// Another bolus can have taken this one's place on screen since the button was drawn.
    private func stopBolus(_ dose: DoseEntry) {
        guard case .bolusing(let current) = statusRowMode, current.isSameDelivery(as: dose) else { return }
        cancelBolus(current)
    }

    private func showActivePreset() {
        // The sheet only ends a preset that is on. One that starts later is in the list.
        if temporaryPresetsManager.activePreset == nil {
            presentPresets()
        } else {
            tapClassicRow(in: .presets)
        }
    }

    private func showStatusOnNow() {
        let status: NowStatus?
        switch statusRowMode {
        case .hidden: status = nil
        case .enactingBolus: status = .bolus(.starting, nil)
        case .bolusing(let dose):
            status = .bolus(.running, BolusProgress(delivered: bolusProgressReporter?.progress.deliveredUnits, programmed: dose.programmedUnits, automatic: dose.automatic == true, dose: dose))
        case .cancelingBolus:
            // Insulin goes in until the pump stops, so the amount keeps counting.
            status = .bolus(.stopping, nowModel.status?.bolusProgress.map {
                BolusProgress(delivered: bolusProgressReporter?.progress.deliveredUnits ?? $0.delivered, programmed: $0.programmed, automatic: $0.automatic)
            })
        case .canceledBolus(let dose):
            status = .bolus(.stopped, BolusProgress(delivered: dose.deliveredUnits, programmed: dose.programmedUnits, automatic: dose.automatic == true))
        case .pumpSuspended(let resuming):
            var since: Date?
            if case .suspended(let date)? = basalDeliveryState { since = date }
            status = .suspended(since: since, resuming: resuming)
        case .onboardingSuspended: status = .setupIncomplete
        case .recommendManualGlucoseEntry: status = .noRecentGlucose
        }
        if nowModel.status != status { nowModel.status = status }
    }

    private func showAlarmsOnNow() {
        let alarms = NowAlarms(permissions: alertPermissionsChecker.notificationCenterSettings,
                               mutedUntil: alertMuter.configuration.shouldMute ? alertMuter.formattedEndTime : nil)
        if nowModel.alarms != alarms { nowModel.alarms = alarms }
    }

    private func updateBolusProgress() {
        if usesRedesign { showStatusOnNow() }
        if let cell = tableView.cellForRow(at: IndexPath(row: StatusRow.status.rawValue, section: Section.status.rawValue)) as? BolusProgressTableViewCell {
            if case let .bolusing(_, total) = cell.configuration {
                cell.configuration = .bolusing(delivered: bolusProgressReporter?.progress.deliveredUnits, ofTotalVolume: total)
            }
        }
    }

    private func updateHUDActive() {
        deviceManager.pumpManagerHUDProvider?.visible = active && onscreen
    }

    public var basalDeliveryState: PumpManagerStatus.BasalDeliveryState? = nil {
        didSet {
            if oldValue != basalDeliveryState {
                Task { @MainActor in
                    log.debug("New basalDeliveryState: %@", String(describing: basalDeliveryState))
                    hudView?.loopCompletionHUD.loopIconClosed = deviceManager.isAutomaticDosingActive
                    refreshContext.update(with: .status)
                    await reloadData(animated: true)
                }
            }
        }
    }

    // Charts only, for compact height (an iPhone in landscape). Should not be updated outside of reloadData().
    private var landscapeMode = false {
        didSet {
            setupPresetsStatusBar()
        }
    }

    private var reloading = false

    private var refreshContext = RefreshContext.all

    private var shouldShowPresets: Bool {
        presetsRowMode.hasRow && !usesRedesign
    }
    
    private var shouldShowHUD: Bool {
        return !landscapeMode && !usesRedesign
    }

    // With a vertical status bar there is no top safe area inset, so keep the first row clear of the display corners.
    private var cornerClearanceTopInset: CGFloat {
        guard #available(iOS 26.0, *), let window = view.window else { return 0 }
        return max(0, window.edgeInsets(for: .safeArea(cornerAdaptation: .vertical)).top - window.safeAreaInsets.top)
    }

    private func updateTopContentInset() {
        let top = shouldShowBannerWarning ? 0 : cornerClearanceTopInset
        guard tableView.contentInset.top != top else { return }
        let wasAtTop = tableView.contentOffset.y <= -tableView.adjustedContentInset.top
        tableView.contentInset.top = top
        if wasAtTop {
            tableView.contentOffset.y = -tableView.adjustedContentInset.top
        }
    }

    private var shouldShowStatus: Bool {
        return !landscapeMode && !usesRedesign && statusRowMode.hasRow
    }

    override func glucoseUnitDidChange() {
        log.debug("[reloadData] for HealthKit unit preference change")
        refreshContext = RefreshContext.all
    }
    
    private func registerCGMManager() {
        deviceManager.cgmManager?.removeStatusObserver(self)
        deviceManager.cgmManager?.addStatusObserver(self, queue: .main)
    }

    private func registerPumpManager() {
        basalDeliveryState = deviceManager.pumpManager?.status.basalDeliveryState
        bolusState = deviceManager.pumpManager?.status.bolusState ?? .noBolus
        deviceManager.pumpManager?.removeStatusObserver(self)
        deviceManager.pumpManager?.addStatusObserver(self, queue: .main)
    }
    
    private lazy var statusCharts = StatusChartsManager(colors: .primary, settings: .default, traitCollection: traitCollection)

    override func createChartsManager() -> ChartsManager {
        return statusCharts
    }
    
    private var deviceIssue: Bool {
        // includes when devices are in signal loss, even though that is recoverable
        deviceManager.cgmManager == nil || deviceManager.cgmManager?.isInoperable == true || deviceManager.cgmManager?.inSignalLoss == true || deviceManager.pumpManager == nil || deviceManager.pumpManager?.isInoperable == true || deviceManager.pumpManager?.inSignalLoss == true || deviceManager.hasBluetoothIssue
    }

    private var displayPreferencesSnapshot: [AnyHashable] = []

    private var currentDisplayPreferences: [AnyHashable] {
        let defaults = UserDefaults.standard
        return [
            defaults.bool(forKey: DisplayPreference.nowLine),
            defaults.bool(forKey: DisplayPreference.fixedGlucoseScale),
            defaults.integer(forKey: DisplayPreference.historyHours)
        ]
    }

    private func applyDisplayPreferences() {
        displayPreferencesSnapshot = currentDisplayPreferences
        let defaults = UserDefaults.standard
        ChartDisplayOptions.showsNowLine = defaults.bool(forKey: DisplayPreference.nowLine)
        statusCharts.glucose.usesFixedScale = defaults.bool(forKey: DisplayPreference.fixedGlucoseScale)
        if FeatureFlags.predictedGlucoseChartClampEnabled {
            statusCharts.glucose.glucoseDisplayRange = LoopConstants.glucoseChartDefaultDisplayBoundClamped
        } else {
            statusCharts.glucose.glucoseDisplayRange = LoopConstants.glucoseChartDefaultDisplayBound
        }
        StatusChartsManager.ChartIndex.allCases.forEach { statusCharts.invalidateChart(atIndex: $0.rawValue) }
    }

    private func updateChartDateRange() {
        // How far back should we show data? Use the screen size as a guide.
        let availableWidth = (refreshContext.newSize ?? tableView.bounds.size).width - charts.fixedHorizontalMargin

        var totalHours = floor(Double(availableWidth / LoopConstants.minimumChartWidthPerHour))
        let futureHours = ceil(doseStore.longestEffectDuration.hours)
        var historyHours = max(LoopConstants.statusChartMinimumHistoryDisplay.hours, totalHours - futureHours)
        let preferredHistoryHours = UserDefaults.standard.integer(forKey: DisplayPreference.historyHours)
        if preferredHistoryHours > 0 {
            let forecastHours = preferredHistoryHours <= 3 ? 3 : futureHours
            let widthScale = min(LoopConstants.statusChartMaximumWidthScale, max(1, availableWidth / LoopConstants.statusChartReferenceWidth))
            totalHours = (Double(preferredHistoryHours) + forecastHours) * Double(widthScale)
            historyHours = totalHours - forecastHours
        }
        charts.labelStepHours = max(1, Int(ceil(totalHours * Double(LoopConstants.chartMinimumWidthPerTimeLabel / availableWidth))))

        let date = Date(timeIntervalSinceNow: -TimeInterval(hours: historyHours))
        let chartStartDate = Calendar.current.nextDate(after: date, matching: DateComponents(minute: 0), matchingPolicy: .strict, direction: .backward) ?? date
        if charts.startDate != chartStartDate {
            refreshContext.formUnion(RefreshContext.all)
        }
        charts.startDate = chartStartDate
        charts.maxEndDate = chartStartDate.addingTimeInterval(.hours(totalHours))
        charts.updateEndDate(charts.maxEndDate)
    }
    
    override func reloadData(animated: Bool = false) async {
        dispatchPrecondition(condition: .onQueue(.main))

        guard view.window != nil else {
            return
        }
        
        // This should be kept up to date immediately
        hudView?.loopCompletionHUD.lastLoopCompleted = loopManager.lastLoopCompleted
        hudView?.loopCompletionHUD.deviceIssue = deviceIssue
        hudView?.loopCompletionHUD.mostRecentGlucoseDataDate = loopManager.mostRecentGlucoseDataDate
        hudView?.loopCompletionHUD.mostRecentPumpDataDate = loopManager.mostRecentPumpDataDate

        guard !reloading else {
            return
        }

        updateChartDateRange()

        if case .bolusing = statusRowMode, bolusProgressReporter?.progress.isComplete == true {
            refreshContext.update(with: .status)
        }

        if visible && active {
            bolusObservation.map { $0.reporter.addObserver($0) }
            checkBolusCompletion()
        } else {
            bolusObservation.map { $0.reporter.removeObserver($0) }
        }

        guard active && visible && !refreshContext.isEmpty else {
            updateBannerRow(animated: animated)
            redrawCharts()
            return
        }

        log.debug("Reloading data with context: %@", String(describing: refreshContext))

        let currentContext = refreshContext
        refreshContext = []
        reloading = true

        var glucoseSamples: [StoredGlucoseSample]?
        var predictedGlucoseValues: [GlucoseValue]?
        var iobValues: [InsulinValue]?
        var doseEntries: [DoseEntry]?
        var totalDelivery: Double?
        var cobValues: [CarbValue]?
        var carbsOnBoard: LoopQuantity?
        let startDate = charts.startDate
        let automaticDosingEnabled = settingsManager.dosingEnabled

        let state = await loopManager.algorithmDisplayState
        predictedGlucoseValues = state.output?.predictedGlucose.map(\.loopKit) ?? []

        /// Update the status HUDs immediately
        if let automatedTreatmentState = loopManager.automatedTreatmentState {
            self.hudView?.pumpStatusHUD.basalRateHUD.setAutomatedTreatmentState(automatedTreatmentState)
        }

        if currentContext.contains(.carbs) {
            cobValues = await loopManager.dynamicCarbsOnBoard(from: startDate)
        }

        // always check for cob
        carbsOnBoard = loopManager.activeCarbs?.quantity

        if currentContext.contains(.glucose) {
            do {
                glucoseSamples = try await loopManager.glucoseStore.getGlucoseSamples(start: startDate, end: nil)
            } catch {
                self.log.error("Failure getting glucose samples: %{public}@", String(describing: error))
                glucoseSamples = nil
            }
        }

        if currentContext.contains(.insulin) {
            doseEntries = try? await loopManager.doseStore.getNormalizedDoseEntries(start: startDate, end: nil)
            iobValues = loopManager.iobValues.filterDateRange(startDate, nil)
            totalDelivery = await loopManager.totalDeliveredToday()?.value
        }

        /// Update the chart data

        // Glucose
        if let glucoseSamples = glucoseSamples {
            self.statusCharts.setGlucoseValues(glucoseSamples)
        }
        if (automaticDosingEnabled || !FeatureFlags.simpleBolusCalculatorEnabled), let predictedGlucoseValues = predictedGlucoseValues {
            self.statusCharts.setPredictedGlucoseValues(predictedGlucoseValues)
        } else {
            self.statusCharts.setPredictedGlucoseValues([])
        }
        if !FeatureFlags.predictedGlucoseChartClampEnabled,
            let lastPoint = self.statusCharts.glucose.predictedGlucosePoints.last?.y
        {
            let valueAttributedString = NSMutableAttributedString(string: String(describing: lastPoint.copy), attributes: [.font: UIFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: ChartColorPalette.primary.glucoseTint])
            let spacer = NSAttributedString(string: "\u{00a0}")
            let unitAttributedString =  NSAttributedString(string: String(describing: lastPoint).replacingOccurrences(of: String(describing: lastPoint.copy), with: "").trimmingCharacters(in: .whitespacesAndNewlines), attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular), .foregroundColor: ChartColorPalette.primary.glucoseTint])
            
            valueAttributedString.append(spacer)
            valueAttributedString.append(unitAttributedString)
            
            self.eventualGlucoseDescription = valueAttributedString
        } else {
            // if the predicted glucose values are clamped, the eventually glucose description should not be displayed, since it may not align with what is being charted.
            self.eventualGlucoseDescription = nil
        }
        if currentContext.contains(.targets) {
            self.statusCharts.targetGlucoseSchedule = settingsManager.settings.glucoseTargetRangeSchedule
            self.statusCharts.preMealOverride = temporaryPresetsManager.preMealOverride
            self.statusCharts.scheduleOverride = temporaryPresetsManager.scheduleOverride
        }
        if self.statusCharts.scheduleOverride?.hasFinished() == true {
            self.statusCharts.scheduleOverride = nil
        }

        let charts = self.statusCharts

        // Active Insulin
        if let iobValues = iobValues {
            charts.setIOBValues(iobValues)
        }

        // Show the larger of the value either before or after the current date
        if let activeInsulin = loopManager.activeInsulin, let valueString = insulinFormatter.string(from: activeInsulin.quantity, includeUnit: false) {
            let valueAttributedString = NSMutableAttributedString(string: valueString, attributes: [.font: UIFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: ChartColorPalette.primary.insulinTint])
            let spacer = NSAttributedString(string: "\u{00a0}")
            let unitAttributedString = NSMutableAttributedString(string: insulinFormatter.localizedUnitStringWithPlurality(forQuantity: activeInsulin.quantity, avoidLineBreaking: true), attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular), .foregroundColor: ChartColorPalette.primary.insulinTint])
            
            valueAttributedString.append(spacer)
            valueAttributedString.append(unitAttributedString)
            
            self.currentIOBDescription = valueAttributedString
        } else {
            self.currentIOBDescription = nil
        }

        // Insulin Delivery
        if let doseEntries = doseEntries {
            charts.setDoseEntries(doseEntries)
        }
        if let totalDelivery = totalDelivery {
            self.totalDelivery = totalDelivery
        }

        // Active Carbohydrates
        if let cobValues = cobValues {
            charts.setCOBValues(cobValues)
        }
        if let index = charts.cob.cobPoints.closestIndex(priorTo: Date()) {
            let valueAttributedString = NSMutableAttributedString(string: String(describing: charts.cob.cobPoints[index].y.copy), attributes: [.font: UIFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: ChartColorPalette.primary.carbTint])
            let spacer = NSAttributedString(string: "\u{00a0}")
            let unitAttributedString =  NSAttributedString(string: String(describing: charts.cob.cobPoints[index].y).replacingOccurrences(of: String(describing: charts.cob.cobPoints[index].y.copy), with: "").trimmingCharacters(in: .whitespacesAndNewlines), attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular), .foregroundColor: ChartColorPalette.primary.carbTint])
            
            valueAttributedString.append(spacer)
            valueAttributedString.append(unitAttributedString)
            
            self.currentCOBDescription = valueAttributedString
        } else if let carbsOnBoard = carbsOnBoard, let valueString = carbFormatter.string(from: carbsOnBoard, includeUnit: false) {
            let valueAttributedString = NSMutableAttributedString(string: valueString, attributes: [.font: UIFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: ChartColorPalette.primary.carbTint])
            let spacer = NSAttributedString(string: "\u{00a0}")
            let unitAttributedString = NSAttributedString(string: carbFormatter.localizedUnitStringWithPlurality(forQuantity: carbsOnBoard, avoidLineBreaking: true), attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular), .foregroundColor: ChartColorPalette.primary.carbTint])
            
            valueAttributedString.append(spacer)
            valueAttributedString.append(unitAttributedString)
            
            self.currentCOBDescription = valueAttributedString
        } else {
            self.currentCOBDescription = nil
        }

        if let hudView = self.hudView {
            // CGM Status
            if let glucose = self.loopManager.latestGlucose {
                let unit = self.statusCharts.glucose.glucoseUnit
                hudView.cgmStatusHUD.setGlucoseQuantity(glucose.quantity.doubleValue(for: unit),
                                                        at: glucose.startDate,
                                                        unit: unit,
                                                        glucoseDisplay: self.deviceManager.glucoseDisplay(for: glucose),
                                                        wasUserEntered: glucose.wasUserEntered,
                                                        isDisplayOnly: glucose.isDisplayOnly,
                                                        isGlucoseValueStale: self.deviceManager.isGlucoseValueStale)
            }
            hudView.cgmStatusHUD.presentStatusHighlight(self.deviceManager.cgmStatusHighlight)
            hudView.cgmStatusHUD.presentStatusBadge(self.deviceManager.cgmStatusBadge)
            hudView.cgmStatusHUD.lifecycleProgress = self.deviceManager.cgmLifecycleProgress

            // Pump Status
            hudView.pumpStatusHUD.presentStatusHighlight(self.deviceManager.pumpStatusHighlight)
            hudView.pumpStatusHUD.presentStatusBadge(self.deviceManager.pumpStatusBadge)
            hudView.pumpStatusHUD.lifecycleProgress = self.deviceManager.pumpLifecycleProgress
        }

        // Show/hide the table view rows
        let statusRowMode = self.determineStatusRowMode()

        updateBannerAndHUDandStatusRows(statusRowMode: statusRowMode, newSize: currentContext.newSize, animated: animated)
        tableView.contentInset = UIEdgeInsets(top: shouldShowBannerWarning ? 0 : cornerClearanceTopInset, left: 0, bottom: usesRedesign ? 0 : ActionTabBarMetrics.tableContentInset, right: 0)
        
        redrawCharts()

        if usesRedesign {
            nowModel.refresh()
        }

        reloading = false
        let reloadNow = !self.refreshContext.isEmpty

        // Trigger a reload if new context exists.
        if reloadNow {
            log.debug("[reloadData] due to context change during previous reload")
            await reloadData()
        }
    }

    private enum Section: Int, CaseIterable {
        case presets
        case alertWarning
        case hud
        case nowHeader
        case status
        case charts
        case nowCharts
    }

    // MARK: - Chart Section Data

    private enum ChartRow: Int, CaseIterable {
        case glucose
        case iob
        case cob
    }

    // MARK: Glucose

    private var eventualGlucoseDescription: NSAttributedString?

    // MARK: IOB

    private var currentIOBDescription: NSAttributedString?

    // MARK: Dose

    private var totalDelivery: Double?

    // MARK: COB

    private var currentCOBDescription: NSAttributedString?

    // MARK: - Loop Status Section Data
    
    private enum PresetsRow: Int, CaseIterable {
        case presets = 0
    }

    private enum PresetsRowMode {
        case hidden
        case scheduleOverrideEnabled(TemporaryScheduleOverride)
        
        var hasRow: Bool {
            switch self {
            case .hidden:
                return false
            default:
                return true
            }
        }
    }
    
    private enum StatusRow: Int, CaseIterable {
        case status = 0
    }

    private enum StatusRowMode {
        case hidden
        case enactingBolus
        case bolusing(dose: DoseEntry)
        case cancelingBolus
        case canceledBolus(dose: DoseEntry)
        case pumpSuspended(resuming: Bool)
        case onboardingSuspended
        case recommendManualGlucoseEntry

        var hasRow: Bool {
            switch self {
            case .hidden:
                return false
            default:
                return true
            }
        }
    }

    // The redesign shows these in its header instead of in rows.
    private var presetsRowMode = PresetsRowMode.hidden {
        didSet {
            guard usesRedesign else { return }
            if case .scheduleOverrideEnabled(let override) = presetsRowMode {
                nowModel.preset = override
            } else {
                nowModel.preset = nil
            }
        }
    }
    private var statusRowMode = StatusRowMode.hidden {
        didSet { if usesRedesign { showStatusOnNow() } }
    }

    private var canceledDose: DoseEntry? = nil

    private static let canceledBolusDisplayDuration: TimeInterval = 10

    private static let canceledAutomaticBolusDisplayDuration: TimeInterval = 30
    
    private func determinePresetsRowMode() -> PresetsRowMode {
        if let preset = temporaryPresetsManager.scheduleOverride ?? temporaryPresetsManager.preMealOverride, !preset.hasFinished() {
            return .scheduleOverrideEnabled(preset)
        } else {
            return .hidden
        }
    }
    
    private func determineStatusRowMode() -> StatusRowMode {
        let statusRowMode: StatusRowMode

        if case .canceling = bolusState {
            statusRowMode = .cancelingBolus
        } else if let canceledDose {
            statusRowMode = .canceledBolus(dose: canceledDose)
        } else if case .suspended = basalDeliveryState {
            statusRowMode = .pumpSuspended(resuming: false)
        } else if case .resuming = basalDeliveryState {
            statusRowMode = .pumpSuspended(resuming: true)
        } else if case .inProgress(let dose) = bolusState, isPumpGiving(dose) || bolusProgressReporter?.progress.isComplete == false {
            // the isComplete check should be tested on DIY
            statusRowMode = .bolusing(dose: dose)
        } else if usesRedesign, case .initiating = bolusState {
            statusRowMode = .enactingBolus
        } else if !onboardingManager.isComplete, deviceManager.pumpManager?.isOnboarded == true {
            statusRowMode = .onboardingSuspended
        } else if onboardingManager.isComplete, deviceManager.isGlucoseValueStale {
            statusRowMode = .recommendManualGlucoseEntry
        } else {
            statusRowMode = .hidden
        }

        return statusRowMode
    }

    private var shouldShowBannerWarning: Bool {
        !usesRedesign && (alertPermissionsChecker.showWarning || alertMuter.configuration.shouldMute)
    }
    
    override func viewDidLayoutSubviews() {
        updateStatusBar()
    }

    private func updateBannerRow(animated: Bool) {
        guard !usesRedesign else {
            showAlarmsOnNow()
            updateTopContentInset()
            return
        }
        let warningWasVisible = tableView.numberOfRows(inSection: Section.alertWarning.rawValue) != 0
        if !shouldShowBannerWarning && warningWasVisible {
            tableView.deleteRows(at: [IndexPath(row: 0, section: Section.alertWarning.rawValue)], with: animated ? .fade : .none)
        } else if shouldShowBannerWarning && !warningWasVisible {
            tableView.insertRows(at: [IndexPath(row: 0, section: Section.alertWarning.rawValue)], with: animated ? .top : .none)
        } else {
            tableView.reloadRows(at: [IndexPath(row: 0, section: Section.alertWarning.rawValue)], with: .none)
        }
        updateTopContentInset()
    }
    
    private func updateStatusBar() {
        statusBarBackgroundView?.backgroundColor = landscapeMode ? .systemBackground : (shouldShowPresets ? .presets : .secondarySystemBackground)
        statusBarBackgroundView?.frame.size.height = abs(tableView.contentOffset.y) + (shouldShowPresets ? tableView(tableView, cellForRowAt: IndexPath(row: 0, section: 0)).contentView.frame.height + 8 : 0)
    }

    private func updateBannerAndHUDandStatusRows(statusRowMode: StatusRowMode, newSize: CGSize?, animated: Bool) {
        let presetsWasVisible = self.shouldShowPresets
        let hudWasVisible = self.shouldShowHUD
        let statusWasVisible = self.shouldShowStatus

        let oldStatusRowMode = self.statusRowMode

        self.presetsRowMode = determinePresetsRowMode()
        self.statusRowMode = statusRowMode

        if newSize != nil {
            landscapeMode = traitCollection.verticalSizeClass == .compact
        }

        let presetsIsVisible = self.shouldShowPresets
        let hudIsVisible = self.shouldShowHUD
        let statusIsVisible = self.shouldShowStatus
        
        hudView?.cgmStatusHUD?.isVisible = hudIsVisible
        hudView?.cgmStatusHUD.isGlucoseValueStale = deviceManager.isGlucoseValueStale

        tableView.beginUpdates()
        
        updateBannerRow(animated: animated)
        
        switch (presetsWasVisible, presetsIsVisible) {
        case (false, true):
            tableView.insertRows(at: [IndexPath(row: 0, section: Section.presets.rawValue)], with: animated ? .top : .none)
        case (true, false):
            tableView.deleteRows(at: [IndexPath(row: 0, section: Section.presets.rawValue)], with: animated ? .fade : .none)
        default:
            tableView.reloadRows(at: [IndexPath(row: 0, section: Section.presets.rawValue)], with: animated ? .automatic : .none)
        }
        
        switch (hudWasVisible, hudIsVisible) {
        case (false, true):
            tableView.insertRows(at: [IndexPath(row: 0, section: Section.hud.rawValue)], with: animated ? .top : .none)
        case (true, false):
            tableView.deleteRows(at: [IndexPath(row: 0, section: Section.hud.rawValue)], with: animated ? .fade : .none)
        default:
            break
        }

        let statusIndexPath = IndexPath(row: StatusRow.status.rawValue, section: Section.status.rawValue)

        switch (statusWasVisible, statusIsVisible) {
        case (true, true):
            switch (oldStatusRowMode, self.statusRowMode) {
            case (.pumpSuspended(resuming: let wasResuming), .pumpSuspended(resuming: let isResuming)):
                if isResuming != wasResuming {
                    tableView.reloadRows(at: [statusIndexPath], with: animated ? .fade : .none)
                }
            case (.enactingBolus, .enactingBolus):
                break
            case (.bolusing(let oldDose), .bolusing(let newDose)):
                if oldDose.syncIdentifier != newDose.syncIdentifier {
                    tableView.reloadRows(at: [statusIndexPath], with: animated ? .fade : .none)
                }
            case (.cancelingBolus, .bolusing):
                // this occurs when a cancel command fails
                tableView.reloadRows(at: [statusIndexPath], with: animated ? .fade : .none)
            case (.canceledBolus(let oldDose), .canceledBolus(let newDose)):
                if oldDose != newDose {
                    tableView.reloadRows(at: [statusIndexPath], with: animated ? .fade : .none)
                }
            // these updates cause flickering and/or confusion.
            case (.cancelingBolus, .cancelingBolus):
                break
            case (.canceledBolus(_), .cancelingBolus):
                break
            case (.canceledBolus(_), .bolusing(_)):
                break
            default:
                tableView.reloadRows(at: [statusIndexPath], with: animated ? .fade : .none)
            }
        case (false, true):
            tableView.insertRows(at: [statusIndexPath], with: animated ? .bottom : .none)
        case (true, false):
            tableView.deleteRows(at: [statusIndexPath], with: animated ? .top : .none)
        default:
            break
        }

        tableView.endUpdates()
    }

    private func redrawCharts() {
        tableView.beginUpdates()
        charts.prerender()
        for case let cell as ChartTableViewCell in tableView.visibleCells {
            cell.reloadChart()

            if let indexPath = tableView.indexPath(for: cell) {
                self.tableView(tableView, updateSubtitleFor: cell, at: indexPath)
                if Section(rawValue: indexPath.section)! == .charts {
                    // Only the Active Insulin (.iob) chart carries the "Last Bolus" footer. Clear it
                    // on every other chart row so a recycled cell can't drag a stale footer onto the
                    // Glucose/Carbs rows.
                    if ChartRow(rawValue: indexPath.row)! == .iob {
                        cell.setFooterView(content: iobFooterViewContent)
                    } else {
                        clearChartFooter(cell)
                    }
                }
            }
        }
        tableView.endUpdates()
    }

    // MARK: - Table view data source

    override func numberOfSections(in tableView: UITableView) -> Int {
        return Section.allCases.count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .presets:
            return shouldShowPresets ? PresetsRow.allCases.count : 0
        case .alertWarning:
            return shouldShowBannerWarning ? 1 : 0
        case .hud:
            return shouldShowHUD ? 1 : 0
        case .charts:
            return usesRedesign ? 0 : ChartRow.allCases.count
        case .status:
            return shouldShowStatus ? StatusRow.allCases.count : 0
        case .nowHeader, .nowCharts:
            return usesRedesign ? 1 : 0
        }
    }
    
    private class GradientView: UIView {
        override static var layerClass: AnyClass { CAGradientLayer.self }
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch Section(rawValue: indexPath.section)! {
        case .presets:
            let cell = UITableViewCell()
            
            switch presetsRowMode {
            case .hidden:
                break
            case .scheduleOverrideEnabled(let override):
                cell.contentConfiguration = UIHostingConfiguration  {
                    ActivePresetBanner(override: override)
                }
                .margins(.all, 0)
                
                cell.backgroundColor = .presets
                cell.selectionStyle = .none
            }
            
            return cell
        case .alertWarning:
            let cell = UITableViewCell()
            let alert = AlertPermissionsChecker.UnsafeNotificationPermissionAlert(permissions: alertPermissionsChecker.notificationCenterSettings)
            let fullBleedTopInset: CGFloat? = cornerClearanceTopInset > 0 ? cornerClearanceTopInset : nil

            cell.contentConfiguration = UIHostingConfiguration  {
                if alertPermissionsChecker.showWarning {
                    if let alert {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(Image(systemName: "exclamationmark.triangle.fill")) + Text(" ") + Text(alert.bannerTitle)
                                    .font(.headline.bold())
                                
                                Text(alert.bannerBody)
                                    .font(.subheadline)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            
                            Spacer()
                            
                            Text(Image(systemName: "chevron.right"))
                                .font(.headline)
                        }
                        .foregroundStyle(Color.white)
                        .modifier(WarningBannerStyle(fullBleedTopInset: fullBleedTopInset))
                    }
                } else {
                    HStack {
                        Text(Image(systemName: "speaker.slash.fill")).font(.title) + Text(" ")
                        
                        VStack(alignment: .leading) {
                            Text(NSLocalizedString("All App Sounds Muted", comment: "Warning text for when alerts are muted"))
                                .font(.headline.bold())
                            
                            Text(String(format: NSLocalizedString("Until %1$@", comment: "indication of when alerts will be unmuted (1: time when alerts unmute)"), alertMuter.formattedEndTime))
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        
                        Spacer()
                        
                        Text(Image(systemName: "stop.circle"))
                            .font(.title)
                    }
                    .foregroundStyle(Color.white)
                    .modifier(WarningBannerStyle(fullBleedTopInset: fullBleedTopInset))
                }
            }
            .margins(.all, 0)

            cell.backgroundColor = fullBleedTopInset == nil ? .secondarySystemBackground : .critical

            return cell
        case .hud:
            let cell = tableView.dequeueReusableCell(withIdentifier: HUDViewTableViewCell.className, for: indexPath) as! HUDViewTableViewCell
            hudView = cell.hudView
            cell.hudView.loopCompletionHUD.loopStatusColors = .loopStatus

            return cell
        case .nowHeader:
            return nowHostingCell(for: indexPath) { NowHeaderView(model: self.nowModel, actions: self.nowActions) }
        case .nowCharts:
            return nowHostingCell(for: indexPath) { NowChartsView(model: self.nowModel, actions: self.nowActions) }
        case .charts:
            let cell = tableView.dequeueReusableCell(withIdentifier: ChartTableViewCell.className, for: indexPath) as! ChartTableViewCell

            switch ChartRow(rawValue: indexPath.row)! {
            case .glucose:
                cell.setChartGenerator(generator: { [weak self] (frame) in
                    return self?.statusCharts.glucoseChart(withFrame: frame)?.view
                })
                cell.setTitleLabelText(label: NSLocalizedString("Glucose", comment: "The title of the glucose and prediction graph"))
                cell.setTitleTextColor(color: ChartColorPalette.primary.glucoseTint)
                cell.doesNavigate = settingsManager.dosingEnabled || !FeatureFlags.simpleBolusCalculatorEnabled
                clearChartFooter(cell)
            case .iob:
                cell.setSupplementalChartGenerator(generator: { [weak self] (frame) in
                    return self?.statusCharts.doseChart(withFrame: frame)?.view
                })
                
                cell.setChartGenerator(generator: { [weak self] (frame) in
                    return self?.statusCharts.iobChart(withFrame: frame, highlightLabelOffsetY: cell.supplementalChartContentView?.bounds.height ?? 0)?.view
                })
                cell.setTitleLabelText(label: NSLocalizedString("Active Insulin", comment: "The title of the Insulin On-Board graph"))
                cell.setTitleTextColor(color: ChartColorPalette.primary.insulinTint)
                cell.setFooterView(content: iobFooterViewContent)
            case .cob:
                cell.setChartGenerator(generator: { [weak self] (frame) in
                    return self?.statusCharts.cobChart(withFrame: frame)?.view
                })
                cell.setTitleLabelText(label: NSLocalizedString("Active Carbohydrates", comment: "The title of the Carbs On-Board graph"))
                cell.setTitleTextColor(color: ChartColorPalette.primary.carbTint)
                clearChartFooter(cell)
            }

            cell.setSubtitleTextColor(color: UIColor.secondaryLabel)

            self.tableView(tableView, updateSubtitleFor: cell, at: indexPath)

            let alpha: CGFloat = charts.gestureRecognizer?.state == .possible ? 1 : 0
            cell.setAlpha(alpha: alpha)

            return cell
        case .status:
            func getTitleSubtitleCell() -> TitleSubtitleTableViewCell {
                let cell = tableView.dequeueReusableCell(withIdentifier: TitleSubtitleTableViewCell.className, for: indexPath) as! TitleSubtitleTableViewCell
                cell.selectionStyle = .none
                cell.backgroundColor = .secondarySystemBackground
                cell.titleLabel.text = nil
                cell.titleLabel.textColor = .label
                cell.titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
                cell.subtitleLabel.text = nil
                cell.subtitleLabel.textColor = .secondaryLabel
                cell.subtitleLabel.font = .systemFont(ofSize: 15, weight: .bold)
                cell.accessoryView = nil
                return cell
            }

            switch StatusRow(rawValue: indexPath.row)! {
            case .status:
                switch statusRowMode {
                case .hidden:
                    let cell = getTitleSubtitleCell()
                    return cell
                case .enactingBolus:
                    let progressCell = tableView.dequeueReusableCell(withIdentifier: BolusProgressTableViewCell.className, for: indexPath) as! BolusProgressTableViewCell
                    progressCell.selectionStyle = .none
                    progressCell.configuration = .starting
                    return progressCell
                case .bolusing(let dose):
                    let progressCell = tableView.dequeueReusableCell(withIdentifier: BolusProgressTableViewCell.className, for: indexPath) as! BolusProgressTableViewCell
                    progressCell.selectionStyle = .none
                    progressCell.configuration = .bolusing(delivered: bolusProgressReporter?.progress.deliveredUnits, ofTotalVolume: dose.programmedUnits)
                    progressCell.tintColor = .insulinTintColor
                    return progressCell
                case .cancelingBolus:
                    let progressCell = tableView.dequeueReusableCell(withIdentifier: BolusProgressTableViewCell.className, for: indexPath) as! BolusProgressTableViewCell
                    progressCell.selectionStyle = .none
                    progressCell.configuration = .canceling
                    progressCell.activityIndicator.startAnimating()
                    return progressCell
                case .canceledBolus(let dose):
                    let progressCell = tableView.dequeueReusableCell(withIdentifier: BolusProgressTableViewCell.className, for: indexPath) as! BolusProgressTableViewCell
                    progressCell.selectionStyle = .none
                    progressCell.configuration = .canceled(delivered: dose.deliveredUnits ?? 0, ofTotalVolume: dose.programmedUnits, automatic: dose.automatic == true)
                    progressCell.onInfoTapped = { [weak self] in
                        self?.presentCanceledAutomaticBolusInfo()
                    }
                    return progressCell
                case .pumpSuspended(let resuming):
                    let cell = tableView.dequeueReusableCell(withIdentifier: InsulinSuspendedTableViewCell.className, for: indexPath) as! InsulinSuspendedTableViewCell
                    cell.selectionStyle = .default
                    if resuming {
                        cell.activityIndicator.startAnimating()
                        cell.activityIndicator.isHidden = false
                    } else {
                        cell.tapToResumeLabel.text = NSLocalizedString("Tap to Resume", comment: "The subtitle of the cell displaying an action to resume insulin delivery")
                        cell.tapToResumeLabel.accessibilityIdentifier = "text_InsulinTapToResume"
                        cell.activityIndicator.stopAnimating()
                        cell.activityIndicator.isHidden = true
                    }
                    return cell
                case .onboardingSuspended:
                    let cell = tableView.dequeueReusableCell(withIdentifier: IconTitleSubtitleTableViewCell.className, for: indexPath) as! IconTitleSubtitleTableViewCell
                    cell.selectionStyle = .default
                    cell.backgroundColor = .secondarySystemBackground
                    cell.iconImageView.image = UIImage(systemName: "exclamationmark.circle.fill")
                    cell.iconImageView.tintColor = .warning
                    cell.iconImageView.contentMode = .scaleAspectFit
                    cell.iconImageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28)
                    cell.titleLabel.text = NSLocalizedString("Setup Incomplete", comment: "The title of the cell indicating that onboarding is suspended")
                    cell.titleLabel.textColor = .label
                    cell.titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
                    cell.subtitleLabel.text = NSLocalizedString("Tap to Resume", comment: "The subtitle of the cell displaying an action to resume onboarding")
                    cell.subtitleLabel.textColor = .secondaryLabel
                    cell.subtitleLabel.font = .systemFont(ofSize: 15, weight: .bold)
                    cell.accessoryView = nil
                    return cell
                case .recommendManualGlucoseEntry:
                    let cell = tableView.dequeueReusableCell(withIdentifier: RecentGlucoseTableViewCell.className, for: indexPath) as! RecentGlucoseTableViewCell
                    cell.selectionStyle = .default
                    return cell
                }
            }
        }
    }
    
    private var iobFooterText: Text? {
        if let lastManualDose = loopManager.lastManualBolus,
           let formattedBolusValue = insulinFormatter.string(from: LoopQuantity(unit: .internationalUnit, doubleValue: lastManualDose.amount)) {

            let hoursDifference = Date().timeIntervalSince(lastManualDose.startDate) / 3600

            // Build a single Text view
            let footerText: Text
            let lastBolusLabel = Text("Last Bolus: ")
            let lastBolusValue = Text("\(formattedBolusValue) ").fontWeight(.semibold)
            let icon = Text(Image(systemName: "hourglass.bottomhalf.filled")).foregroundStyle(.secondary)
            let exactTime = Text("at \(lastManualDose.startDate.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary)
            let roundedTime = Text(" \(Int(hoursDifference.rounded())) hours ago").foregroundStyle(.secondary)

            switch hoursDifference {
            case ..<6:
                footerText = lastBolusLabel + lastBolusValue + exactTime
            case 6..<12:
                footerText = lastBolusLabel + lastBolusValue.foregroundStyle(.secondary) + icon + roundedTime
            default:
                footerText = lastBolusLabel + icon + roundedTime
            }

            return footerText
        } else {
            return nil
        }
    }

    @ViewBuilder
    private func iobFooterViewContent() -> some View {
        if let iobFooterText = iobFooterText {
            iobFooterText
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 36)
                .padding(.vertical)
                .accessibilityIdentifier("text_ActiveInsulinFooter")
        }
    }

    /// Clears any footer from a (possibly recycled) chart cell. Uses the hide branch of
    /// `setFooterView`, which keeps the hosting controller in place so the Active Insulin row
    /// can still re-populate its "Last Bolus" footer — while preventing that footer from
    /// leaking onto the Glucose/Carbs rows through cell reuse.
    private func clearChartFooter(_ cell: ChartTableViewCell) {
        cell.setFooterView(content: nil as (() -> EmptyView)?)
    }

    private func tableView(_ tableView: UITableView, updateSubtitleFor cell: ChartTableViewCell, at indexPath: IndexPath) {
        switch Section(rawValue: indexPath.section)! {
        case .charts:
            switch ChartRow(rawValue: indexPath.row)! {
            case .glucose:
                if let eventualGlucose = eventualGlucoseDescription {
                    let subtitle = NSMutableAttributedString(string: NSLocalizedString("Eventually", comment: ""), attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular), .foregroundColor: UIColor.secondaryLabel])
                    let spacer = NSAttributedString(string: "\u{00a0}")
                    
                    subtitle.append(spacer)
                    subtitle.append(eventualGlucose)
                    
                    cell.setSubtitleLabel(label: subtitle)
                    cell.setTitleLabelAccessibilityIdentifier("Glucose")
                } else {
                    cell.setSubtitleLabel(label: nil)
                    cell.setTitleLabelAccessibilityIdentifier("Glucose")
                }
                cell.doesNavigate = settingsManager.dosingEnabled || !FeatureFlags.simpleBolusCalculatorEnabled
            case .iob:
                if let currentIOB = currentIOBDescription {
                    cell.setSubtitleLabel(label: currentIOB)
                    cell.setTitleLabelAccessibilityIdentifier("ActiveInsulin_\(currentIOB.string)")
                } else {
                    cell.setSubtitleLabel(label: nil)
                }
            case .cob:
                if let currentCOB = currentCOBDescription {
                    cell.setSubtitleLabel(label: currentCOB)
                    cell.setTitleLabelAccessibilityIdentifier("ActiveCarbs_\(currentCOB.string)")
                } else {
                    cell.setSubtitleLabel(label: nil)
                }
            }
        case .presets, .hud, .status, .alertWarning, .nowHeader, .nowCharts:
            break
        }
    }

    // MARK: - UITableViewDelegate

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        switch Section(rawValue: indexPath.section)! {
        case .charts:
            // Compute the height of the HUD, defaulting to 70
            let hudHeight = ceil(hudView?.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height ?? 74)
            var availableSize = landscapeMode ? max(tableView.bounds.width, tableView.bounds.height) : tableView.bounds.height
            availableSize -= (tableView.safeAreaInsets.top + tableView.safeAreaInsets.bottom + tableView.contentInset.bottom + hudHeight)

            switch ChartRow(rawValue: indexPath.row)! {
            case .glucose:
                return max(106, 0.30 * availableSize)
            case .iob:
                return max(106, 0.45 * availableSize)
            case .cob:
                return max(106, 0.25 * availableSize)
            }
        case .alertWarning:
            return UITableView.automaticDimension
        case .presets, .hud, .status, .nowHeader, .nowCharts:
            return UITableView.automaticDimension
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        switch Section(rawValue: indexPath.section)! {
        case .presets:
            statusTableViewModel.pendingPreset = temporaryPresetsManager.activePreset
        case .alertWarning:
            if alertPermissionsChecker.showWarning {
                tableView.deselectRow(at: indexPath, animated: true)
                AlertPermissionsChecker.gotoSettings()
            } else {
                tableView.deselectRow(at: indexPath, animated: true)
                presentUnmuteAlertConfirmation()
            }
        case .hud, .nowHeader, .nowCharts:
            break
        case .status:
            switch StatusRow(rawValue: indexPath.row)! {
            case .status:
                tableView.deselectRow(at: indexPath, animated: true)

                switch statusRowMode {
                case .pumpSuspended(let resuming) where !resuming:
                    updateBannerAndHUDandStatusRows(statusRowMode: .pumpSuspended(resuming: true) , newSize: nil, animated: true)
                    deviceManager.pumpManager?.resumeDelivery() { (error) in
                        Task { @MainActor in
                            if let error = error {
                                let alert = UIAlertController(with: error, title: NSLocalizedString("Failed to Resume Insulin Delivery", comment: "The alert title for a resume error"))
                                self.present(alert, animated: true, completion: nil)
                                if case .suspended = self.basalDeliveryState {
                                    self.updateBannerAndHUDandStatusRows(statusRowMode: .pumpSuspended(resuming: false), newSize: nil, animated: true)
                                }
                            } else {
                                self.updateBannerAndHUDandStatusRows(statusRowMode: self.determineStatusRowMode(), newSize: nil, animated: true)
                                self.refreshContext.update(with: .insulin)
                                self.log.debug("[reloadData] after manually resuming suspend")
                                await self.reloadData()
                            }
                        }
                    }
                case .bolusing(let dose):
                    cancelBolus(dose)
                case .onboardingSuspended:
                    onboardingManager.resume()
                case .recommendManualGlucoseEntry:
                    presentBolusEntryView(enableManualGlucoseEntry: true)
                default:
                    break
                }
            }
        case .charts:
            switch ChartRow(rawValue: indexPath.row)! {
            case .glucose:
                if settingsManager.dosingEnabled || !FeatureFlags.simpleBolusCalculatorEnabled {
                    performSegue(withIdentifier: PredictionTableViewController.className, sender: indexPath)
                }
            case .iob:
                showInsulinDelivery(sender: indexPath)
            case .cob:
                performSegue(withIdentifier: CarbAbsorptionViewController.className, sender: indexPath)
            }
        }
    }

    private func presentManualDoseEntry() {
        let viewModel = ManualEntryDoseViewModel(delegate: loopManager)
        let hostingController: UIViewController
        if LoopInterfacePreference.useRedesign {
            hostingController = DismissibleHostingController(rootView: LogDoseScreen(viewModel: viewModel)
                .environmentObject(deviceManager.displayGlucosePreference), isModalInPresentation: false)
        } else {
            hostingController = DismissibleHostingController(rootView: ManualEntryDoseView(viewModel: viewModel), isModalInPresentation: false)
        }
        let navigationWrapper = UINavigationController(rootViewController: hostingController)
        hostingController.navigationItem.leftBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Cancel", comment: ""), style: .plain, target: navigationWrapper, action: #selector(dismissWithAnimation))
        present(navigationWrapper, animated: true)
    }

    private func presentUnmuteAlertConfirmation() {
        let title = NSLocalizedString("Unmute All App Sounds?", comment: "The alert title for unmute all app sounds confirmation")
        let body = NSLocalizedString("All app sounds, including sounds for all critical alerts, are currently muted.\n\nTap Unmute to resume app sounds for your alerts.", comment: "The alert body for unmute alert confirmation")
        let action = UIAlertAction(
            title: NSLocalizedString("Unmute", comment: "The title of the action used to unmute app sounds"),
            style: .default) { _ in
                self.alertMuter.unmuteAlerts()
            }
        let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
        alert.addAction(action)
        alert.addCancelAction { _ in }
        present(alert, animated: true, completion: nil)
    }

    /// Stops `dose`, and only `dose`.
    private func cancelBolus(_ dose: DoseEntry) {
        let attempt = BolusCancellation(dose: dose)
        cancellation = attempt
        bolusState = .canceling
        updateBannerAndHUDandStatusRows(statusRowMode: .cancelingBolus, newSize: nil, animated: true)
        Task {
            if !usesRedesign {
                // Keeps the classic row's "Canceling Bolus" up long enough to read.
                try? await Task.sleep(nanoseconds: NSEC_PER_SEC)
            }
            await sendCancel(attempt)
        }
    }

    private func sendCancel(_ attempt: BolusCancellation) async {
        // A pump can report a bolus that is only waiting its turn while this one is still going in.
        let deadline = Date().addingTimeInterval(Self.cancelAnswerTimeout)
        while cancellation?.id == attempt.id, case .initiating? = deviceManager.pumpManager?.status.bolusState, Date() < deadline {
            try? await Task.sleep(nanoseconds: NSEC_PER_SEC / 5)
        }
        // A pump stops whatever it is giving, and by now this bolus can have finished and another be on its way.
        guard cancellation?.id == attempt.id, let pumpManager = deviceManager.pumpManager, isPumpGiving(attempt.dose) else {
            await goByPump(after: attempt)
            return
        }

        let estimatedUnits = bolusProgressReporter?.progress.deliveredUnits
        if !usesRedesign {
            var estimate = attempt.dose
            estimate.deliveredUnits = estimatedUnits
            canceledDose = estimate
        }
        pumpManager.cancelBolus { result in
            DispatchQueue.main.async {
                self.pumpAnswered(attempt, estimatedUnits: estimatedUnits, result: result)
            }
        }
        try? await Task.sleep(nanoseconds: UInt64(Self.cancelAnswerTimeout * Double(NSEC_PER_SEC)))
        await goByPump(after: attempt)
    }

    /// Ends an attempt that wasn't answered, or failed, with what the pump reports. That brings Stop back if the bolus is
    /// still going in, and says so.
    private func goByPump(after attempt: BolusCancellation, error: Error? = nil) async {
        // Not every pump says when it has stopped trying, so this has to keep looking.
        while cancellation?.id == attempt.id, case .canceling? = deviceManager.pumpManager?.status.bolusState {
            try? await Task.sleep(nanoseconds: NSEC_PER_SEC / 2)
        }
        guard cancellation?.id == attempt.id else { return }
        cancellation = nil
        canceledDose = nil
        let reported = deviceManager.pumpManager?.status.bolusState ?? .noBolus
        bolusState = reported
        updateBannerAndHUDandStatusRows(statusRowMode: determineStatusRowMode(), newSize: nil, animated: true)
        if error == nil, reported == .initiating || isPumpGiving(attempt.dose) {
            presentErrorCancelingBolus(nil)
        }
    }

    /// Follows a stop that this screen didn't ask for, or that the screen before it did.
    private func followCancelFromElsewhere() {
        Task { [weak self] in
            while let self, self.cancellation == nil, self.bolusState == .canceling {
                if let reported = self.deviceManager.pumpManager?.status.bolusState, reported != .canceling {
                    self.bolusState = reported
                    self.updateBannerAndHUDandStatusRows(statusRowMode: self.determineStatusRowMode(), newSize: nil, animated: true)
                    return
                }
                try? await Task.sleep(nanoseconds: NSEC_PER_SEC)
            }
        }
    }

    private func pumpAnswered(_ attempt: BolusCancellation, estimatedUnits: Double?, result: PumpManagerResult<DoseEntry?>) {
        // An answer to an attempt that was given up on says nothing about a newer one, which has its own to come.
        guard cancellation == nil || cancellation?.id == attempt.id else { return }
        if case .failure(let error) = result {
            presentErrorCancelingBolus(error)
            Task { await goByPump(after: attempt, error: error) }
            return
        }
        cancellation = nil
        let reported = deviceManager.pumpManager?.status.bolusState ?? .noBolus
        var nextHasBegun = false
        if case .inProgress(let current) = reported { nextHasBegun = !current.isSameDelivery(as: attempt.dose) }

        switch result {
        case .success where nextHasBegun:
            // The bolus going in now matters more than the one that was stopped.
            canceledDose = nil
            bolusState = reported
            updateBannerAndHUDandStatusRows(statusRowMode: determineStatusRowMode(), newSize: nil, animated: true)
        case .success(let canceledDose):
            var doseToReport = canceledDose ?? attempt.dose
            if canceledDose?.deliveredUnits == nil {
                // Some insulin can go in between the estimate and the pump stopping, so Now doesn't pass it off as the amount.
                doseToReport.deliveredUnits = usesRedesign ? nil : estimatedUnits
            }
            observeBolus(nil)
            self.canceledDose = doseToReport
            updateBannerAndHUDandStatusRows(statusRowMode: .canceledBolus(dose: doseToReport), newSize: nil, animated: true)
            bolusState = .noBolus
            let display = doseToReport.automatic == true ? Self.canceledAutomaticBolusDisplayDuration : Self.canceledBolusDisplayDuration
            Task {
                try? await Task.sleep(nanoseconds: UInt64(display * Double(NSEC_PER_SEC)))
                // Another bolus can have been given and stopped by now, and its amount isn't this timer's to clear.
                guard self.canceledDose.map({ $0.isSameDelivery(as: attempt.dose) }) ?? true else { return }
                self.canceledDose = nil
                self.updateBannerAndHUDandStatusRows(statusRowMode: self.determineStatusRowMode(), newSize: nil, animated: true)
            }
        case .failure:
            break
        }
    }

    /// `error` is nil when the pump gave no answer.
    private func presentErrorCancelingBolus(_ error: Error?) {
        log.error("Error Canceling Bolus: %@", error?.localizedDescription ?? "no answer")
        let title = NSLocalizedString("Error Canceling Bolus", comment: "The alert title for an error while canceling a bolus")
        let body = NSLocalizedString("Unable to stop the bolus in progress. Move your iPhone closer to the pump and try again. Check your insulin delivery history for details, and monitor your glucose closely.", comment: "The alert body for an error while canceling a bolus")
        let action = UIAlertAction(
            title: NSLocalizedString("com.loudnate.LoopKit.errorAlertActionTitle", value: "OK", comment: "The title of the action used to dismiss an error alert"), style: .default)
        let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
        alert.addAction(action)
        present(alert, animated: true, completion: nil)
    }

    private func presentCanceledAutomaticBolusInfo() {
        let title = NSLocalizedString("Automatic Bolus Canceled", comment: "The alert title shown from the info button on a canceled automatic bolus")
        let body = NSLocalizedString("Loop delivers an automatic bolus when its forecast stays above your correction range. If this dose was not what you expected, an issue report captures the glucose, insulin and settings behind the decision, and is the fastest way for someone to tell you why it happened.\n\nCreate one soon — the data it needs ages out.", comment: "The alert body shown from the info button on a canceled automatic bolus")
        let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Create Issue Report", comment: "The title of the action that opens the issue report screen"),
            style: .default) { [weak self] _ in
                self?.presentIssueReport()
            })
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Not Now", comment: "The title of the action that dismisses the canceled automatic bolus info alert"),
            style: .cancel))
        present(alert, animated: true, completion: nil)
    }

    private func presentIssueReport() {
        if let reportProblemView = supportManager.availableSupports.lazy.compactMap({ $0.reportProblemView() }).first {
            present(DismissibleHostingController(rootView: reportProblemView, isModalInPresentation: false), animated: true)
            return
        }

        Task { @MainActor in
            let date = Date()
            let report = "Generated: \(date)\n\n" + (await diagnosticReportGenerator.generateDiagnosticReport())
            let name = "Loop Report \(ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withSpaceBetweenDateAndTime, .withInternetDateTime])).md"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name.replacingOccurrences(of: ":", with: "-"))
            guard (try? report.write(to: url, atomically: true, encoding: .utf8)) != nil else {
                return
            }
            let activityViewController = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            activityViewController.completionWithItemsHandler = { _, _, _, _ in
                try? FileManager.default.removeItem(at: url)
            }
            present(activityViewController, animated: true)
        }
    }

    // MARK: - Actions

    override func restoreUserActivityState(_ activity: NSUserActivity) {
        switch activity.activityType {
        case NSUserActivity.newCarbEntryActivityType:
            presentCarbEntryScreen(activity)
        default:
            break
        }
    }

    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        super.prepare(for: segue, sender: sender)

        var targetViewController = segue.destination

        if let navVC = targetViewController as? UINavigationController, let topViewController = navVC.topViewController {
            targetViewController = topViewController
        }

        switch targetViewController {
        case let vc as CarbAbsorptionViewController:
            vc.isOnboardingComplete = onboardingManager.isComplete
            vc.automaticDosingEnabled = settingsManager.dosingEnabled
            vc.deviceManager = deviceManager
            vc.loopDataManager = loopManager
            vc.analyticsServicesManager = analyticsServicesManager
            vc.carbStore = carbStore
            vc.hidesBottomBarWhenPushed = true
        case let vc as InsulinDeliveryTableViewController:
            vc.loopDataManager = loopManager
            vc.doseStore = doseStore
            vc.hidesBottomBarWhenPushed = true
            vc.enableEntryDeletion = FeatureFlags.entryDeletionEnabled
            vc.headerValueLabelColor = .insulinTintColor
        case let vc as PredictionTableViewController:
            vc.deviceManager = deviceManager
            vc.settingsManager = settingsManager
            vc.loopDataManager = loopManager
        default:
            break
        }
    }

    @IBAction func unwindFromEditing(_ segue: UIStoryboardSegue) {}

    @IBAction func unwindFromSettings(_ segue: UIStoryboardSegue) {}

    @IBAction func userTappedAddCarbs() {
        presentCarbEntryScreen(nil)
    }

    func presentCarbEntryScreen(_ activity: NSUserActivity?, value: LoopQuantity? = nil) {
        let navigationWrapper: UINavigationController
        if FeatureFlags.simpleBolusCalculatorEnabled && !settingsManager.dosingEnabled {
            let viewModel = SimpleBolusViewModel(delegate: loopManager, displayMealEntry: true, displayGlucosePreference: deviceManager.displayGlucosePreference)
            if let activity = activity {
                viewModel.restoreUserActivityState(activity)
            }
            if let carbString = value?.doubleValue(for: .gram) {
                viewModel.enteredCarbString = carbString.formatted()
            }
            let bolusEntryView = SimpleBolusView(viewModel: viewModel).environmentObject(deviceManager.displayGlucosePreference)
            let hostingController = DismissibleHostingController(rootView: bolusEntryView, isModalInPresentation: false)
            navigationWrapper = UINavigationController(rootViewController: hostingController)
            hostingController.navigationItem.leftBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Cancel", comment: ""), style: .plain, target: navigationWrapper, action: #selector(dismissWithAnimation))
            present(navigationWrapper, animated: true)
        } else {
            let viewModel = CarbEntryViewModel(delegate: loopManager)
            viewModel.carbsQuantity = value?.doubleValue(for: .gram)
            viewModel.deliveryDelegate = deviceManager
            viewModel.analyticsServicesManager = loopManager.analyticsServicesManager
            if let activity {
                viewModel.restoreUserActivityState(activity)
            }
            let hostingController: UIViewController
            if LoopInterfacePreference.useRedesign {
                hostingController = DismissibleHostingController(rootView: CarbEntryScreen(viewModel: viewModel, loadEarlierCarbs: { [weak loopManager] in
                    let now = Date()
                    let values = await loopManager?.dynamicCarbsOnBoard(from: now.addingTimeInterval(LoopConstants.maxCarbEntryPastTime), to: now.addingTimeInterval(LoopConstants.maxCarbAbsorptionTime * 1.5))
                    return (values ?? []).map { TimedValue(date: $0.startDate, value: $0.value) }
                })
                    .environmentObject(deviceManager.displayGlucosePreference), isModalInPresentation: false)
            } else {
                hostingController = DismissibleHostingController(rootView: CarbEntryView(viewModel: viewModel)
                    .environmentObject(deviceManager.displayGlucosePreference), isModalInPresentation: false)
            }
            present(hostingController, animated: true)
        }
        analyticsServicesManager?.didDisplayCarbEntryScreen()
    }

    @IBAction func presentBolusScreen() {
        presentBolusEntryView()
    }
    
    @ViewBuilder
    func bolusEntryView(enableManualGlucoseEntry: Bool = false) -> some View {
        if FeatureFlags.simpleBolusCalculatorEnabled && !settingsManager.dosingEnabled {
            SimpleBolusView(
                viewModel: SimpleBolusViewModel(
                    delegate: loopManager,
                    displayMealEntry: false,
                    displayGlucosePreference: deviceManager.displayGlucosePreference
                )
            )
            .environmentObject(deviceManager.displayGlucosePreference)
        } else {
            let viewModel: BolusEntryViewModel = {
                let viewModel = BolusEntryViewModel(
                    delegate: loopManager,
                    screenWidth: UIScreen.main.bounds.width,
                    isManualGlucoseEntryEnabled: enableManualGlucoseEntry
                )
                viewModel.deliveryDelegate = deviceManager
                viewModel.analyticsServicesManager = analyticsServicesManager
                
                return viewModel
            }()
            
            if LoopInterfacePreference.useRedesign {
                BolusScreen(viewModel: viewModel)
                    .environmentObject(deviceManager.displayGlucosePreference)
            } else {
                BolusEntryView(viewModel: viewModel)
                    .environmentObject(deviceManager.displayGlucosePreference)
            }
        }
    }

    func presentBolusEntryView(enableManualGlucoseEntry: Bool = false) {
        let hostingController = DismissibleHostingController(
            rootView: bolusEntryView(
                enableManualGlucoseEntry: enableManualGlucoseEntry
            ),
            isModalInPresentation: false
        )
        
        let navigationWrapper = UINavigationController(rootViewController: hostingController)
        hostingController.navigationItem.leftBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Cancel", comment: ""), style: .plain, target: navigationWrapper, action: #selector(dismissWithAnimation))
        present(navigationWrapper, animated: true)
        analyticsServicesManager?.didDisplayBolusScreen()
    }
    
    private(set) var isShowingPresets: Bool = false
    
    /// Both interfaces take the same inputs; only the screen differs.
    @ViewBuilder
    private var presetsContent: some View {
        let trainingContent = supportManager.availableSupports.flatMap({ $0.trainingMedia(for: .presets) })
        let automationHistory: () -> [AutomationHistoryEntry] = { [weak self] in self?.loopManager.automationHistory ?? [] }
        if usesRedesign {
            PresetsScreen(
                roundBasalRate: deviceManager.roundBasalRate,
                carbStore: deviceManager.carbStore,
                doseStore: deviceManager.doseStore,
                glucoseStore: deviceManager.glucoseStore,
                trainingContent: trainingContent,
                automationHistory: automationHistory
            )
        } else {
            PresetsView(
                roundBasalRate: deviceManager.roundBasalRate,
                carbStore: deviceManager.carbStore,
                doseStore: deviceManager.doseStore,
                glucoseStore: deviceManager.glucoseStore,
                trainingContent: trainingContent,
                automationHistory: automationHistory
            )
        }
    }

    func presentPresets() {
        let hostingController = DismissibleHostingController(
            rootView: presetsContent
            .onAppear { self.isShowingPresets = true }
            .onDisappear { self.isShowingPresets = false }
            .environmentObject(deviceManager.displayGlucosePreference)
            .environment(\.appName, Bundle.main.bundleDisplayName)
            .environment(\.isInvestigationalDevice, FeatureFlags.isInvestigationalDevice)
            .environment(\.colorPalette, .default)
            .environment(\.loopStatusColorPalette, .loopStatus)
            .environment(\.temporaryPresetsManager, temporaryPresetsManager)
            .environment(\.settingsManager, settingsManager),
        isModalInPresentation: false)
        present(hostingController, animated: true)
    }
    
    @IBAction func onSettingsTapped(_ sender: UIBarButtonItem) {
        presentSettings()
    }

    func presentSettings() {
        analyticsServicesManager?.didDisplaySettingsScreen()
        let hostingController = DismissibleHostingController(
            rootView: SettingsView(viewModel: statusTableViewModel.settingsViewModel, localizedAppNameAndVersion: supportManager.localizedAppNameAndVersion, now: usesRedesign ? nowModel : nil)
                .environmentObject(deviceManager.displayGlucosePreference)
                .environment(\.appName, Bundle.main.bundleDisplayName)
                .environment(\.isInvestigationalDevice, FeatureFlags.isInvestigationalDevice)
                .environment(\.loopStatusColorPalette, .loopStatus)
                .environment(\.colorPalette, .default)
                .environment(\.settingsManager, settingsManager)
                .environment(\.temporaryPresetsManager, temporaryPresetsManager)
                .environment(\.dosingStrategySelectionEnabled, FeatureFlags.dosingStrategySelectionEnabled),

            isModalInPresentation: false)
        if usesRedesign {
            // Settings is a tab, so it takes the same grounds as the other tabs. On a sheet's lighter ones the sunken
            // tiles match the cards they sit on.
            hostingController.traitOverrides.userInterfaceLevel = .base
        }
        present(hostingController, animated: true)
    }

    private func onPumpTapped() {
        guard let pumpManager = deviceManager.pumpManager as? PumpManagerUI else {
            return
        }

        var settingsViewController = pumpManager.settingsViewController(bluetoothProvider: deviceManager.bluetoothProvider, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures, allowedInsulinTypes: deviceManager.allowedInsulinTypes)
        settingsViewController.pumpManagerOnboardingDelegate = deviceManager
        settingsViewController.completionDelegate = self
        show(settingsViewController, sender: self)
    }

    private func onCGMTapped() {
        guard let cgmManager = deviceManager.cgmManager as? CGMManagerUI else {
            // assert?
            return
        }

        var settings = cgmManager.settingsViewController(bluetoothProvider: deviceManager.bluetoothProvider, displayGlucosePreference: deviceManager.displayGlucosePreference, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures)
        settings.cgmManagerOnboardingDelegate = deviceManager
        settings.completionDelegate = self
        show(settings, sender: self)
    }

    private func automaticDosingStatusChanged(_ automaticDosingEnabled: Bool) {
        log.debug("automaticDosingStatusChanged -> %{public}@", String(describing: automaticDosingEnabled))
        hudView?.loopCompletionHUD.loopIconClosed = deviceManager.isAutomaticDosingActive
        hudView?.loopCompletionHUD.closedLoopDisallowedLocalizedDescription = deviceManager.closedLoopDisallowedLocalizedDescription
        
        if automaticDosingEnabled {
            Task {
                log.debug("Triggering loop() from automatic dosing flag")
                await loopManager.loop()
            }
        }
    }

    // MARK: - HUDs

    @IBOutlet var hudView: StatusBarHUDView? {
        didSet {
            guard let hudView = hudView, hudView != oldValue else {
                return
            }

            let statusTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(showLoopCompletionMessage(_:)))
            hudView.loopCompletionHUD.addGestureRecognizer(statusTapGestureRecognizer)
            hudView.loopCompletionHUD.accessibilityHint = NSLocalizedString("Shows last loop error", comment: "Loop Completion HUD accessibility hint")

            let pumpStatusTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(pumpStatusTapped(_:)))
            hudView.pumpStatusHUD.addGestureRecognizer(pumpStatusTapGestureRecognizer)

            let cgmStatusTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(cgmStatusTapped(_:)))
            hudView.cgmStatusHUD.addGestureRecognizer(cgmStatusTapGestureRecognizer)

            for hud in [hudView.loopCompletionHUD, hudView.pumpStatusHUD, hudView.cgmStatusHUD] as [UIView] {
                hud.accessibilityTraits.insert(.button)
            }

            configurePumpManagerHUDViews()
            configureCGMManagerHUDViews()

            // when HUD view is initialized, update loop completion HUD (e.g., icon and last loop completed)
            hudView.loopCompletionHUD.stateColors = .loopStatus
            hudView.loopCompletionHUD.loopIconClosed = deviceManager.isAutomaticDosingActive
            hudView.loopCompletionHUD.lastLoopCompleted = loopManager.lastLoopCompleted
            hudView.loopCompletionHUD.mostRecentGlucoseDataDate = loopManager.mostRecentGlucoseDataDate
            hudView.loopCompletionHUD.mostRecentPumpDataDate = loopManager.mostRecentPumpDataDate
            hudView.loopCompletionHUD.onAgoUpdate = { [weak self] ago in
                self?.loopCompletionModalViewModel.ago = ago
            }

            hudView.cgmStatusHUD.stateColors = .cgmStatus
            hudView.cgmStatusHUD.tintColor = .label
            hudView.pumpStatusHUD.stateColors = .pumpStatus
            hudView.pumpStatusHUD.tintColor = .insulinTintColor

            refreshContext.update(with: .status)
            Task { @MainActor in
                log.debug("[reloadData] after hudView loaded")
                await reloadData()
            }
        }
    }

    private func configurePumpManagerHUDViews() {
        if let hudView = hudView {
            hudView.removePumpManagerProvidedView()
            if let pumpManagerHUDProvider = deviceManager.pumpManagerHUDProvider {
                if let view = pumpManagerHUDProvider.createHUDView() {
                    addPumpManagerViewToHUD(view)
                }
                pumpManagerHUDProvider.visible = active && onscreen
            }
            hudView.pumpStatusHUD.presentStatusHighlight(deviceManager.pumpStatusHighlight)
            hudView.pumpStatusHUD.lifecycleProgress = deviceManager.pumpLifecycleProgress
        }
    }

    private func configureCGMManagerHUDViews() {
        if let hudView = hudView {
            hudView.cgmStatusHUD.presentStatusHighlight(deviceManager.cgmStatusHighlight)
            hudView.cgmStatusHUD.lifecycleProgress = deviceManager.cgmLifecycleProgress
        }
    }

    /// The insulin screen behind the IOB chart and the Now screen's IOB tile.
    private func showInsulinDelivery(sender: Any?) {
        if LoopInterfacePreference.useRedesign {
            showInsulinScreen()
            return
        }

        let showLegacy = false
        
        if !showLegacy, let pumpManager = deviceManager.pumpManager {
            let hostingController = UIHostingController(
                rootView: InsulinDeliveryLog(
                    viewModel: InsulinDeliveryLogViewModel(
                        loopDataManager: loopManager,
                        pumpManager: pumpManager
                    ),
                    onTapGesture: { [weak self] doseEntry in
                        self?.showDoseRecord(doseEntry)
                    },
                    onEnterManualDose: { [weak self] in
                        self?.presentManualDoseEntry()
                    }
                )
                .navigationTitle(Text("Insulin"))
                .environment(\.colorPalette, .default)
                .environment(\.loopStatusColorPalette, .loopStatus)
            )
            
            hostingController.hidesBottomBarWhenPushed = true
            
            navigationController?.pushViewController(
                hostingController,
                animated: true
            )
        } else {
            performSegue(withIdentifier: InsulinDeliveryTableViewController.className, sender: sender)
        }
    }

    private func showInsulinScreen() {
        let model = InsulinScreenModel(
            now: nowModel,
            delivery: InsulinDeliveryLogViewModel(loopDataManager: loopManager, pumpManager: deviceManager.pumpManager),
            loopDataManager: loopManager
        )
        let screen = InsulinScreen(model: model, actions: InsulinScreen.Actions(
            showRecord: { [weak self] dose in
                self?.showDoseRecord(dose, title: NSLocalizedString("Technical details", comment: "Dose details row that shows everything Loop recorded about the dose, for a bug report"))
            },
            logDose: FeatureFlags.manualDoseEntryEnabled ? { [weak self] in self?.presentManualDoseEntry() } : nil,
            showStoredRecords: { [weak self] in
                self?.performSegue(withIdentifier: InsulinDeliveryTableViewController.className, sender: nil)
            }
        ))
        let hostingController = UIHostingController(rootView: screen)
        hostingController.hidesBottomBarWhenPushed = true
        navigationController?.pushViewController(hostingController, animated: true)
    }

    /// Everything recorded about a dose, as text that can be shared in a bug report.
    private func showDoseRecord(_ doseEntry: DoseEntry, title: String? = nil) {
        Task {
            var dosingDecision: StoredDosingDecision?
            if let decisionId = doseEntry.decisionId {
                do {
                    dosingDecision = try await loopManager.dosingDecisionStore.findDosingDecisionsById(decisionId)
                } catch {
                    log.error("Error finding dosing decision: %{public}@", String(describing: error))
                }
            }

            let viewController = CommandResponseViewController(command: { (completionHandler) -> String in
                var description = [String]()

                let timeFormatter: DateFormatter = {
                    let formatter = DateFormatter()

                    formatter.dateStyle = .none
                    formatter.timeStyle = .short

                    return formatter
                }()

                description.append(timeFormatter.string(from: doseEntry.startDate))

                description.append(String(describing: doseEntry))

                if let dosingDecision {
                    description.append(String(describing: dosingDecision))
                }

                return description.joined(separator: "\n\n")
            })

            viewController.title = title
            navigationController?.pushViewController(viewController, animated: true)
        }
    }

    private func addPumpManagerViewToHUD(_ view: BaseHUDView) {
        if let hudView = hudView {
            view.stateColors = .pumpStatus
            hudView.addPumpManagerProvidedHUDView(view)
        }
    }
    
    private lazy var loopCompletionModalViewModel = LoopStatusModalViewModel(
        deviceManager: deviceManager,
        loopManager: loopManager,
        settingsManager: settingsManager
    )
    
    @objc private func showLoopCompletionMessage(_: Any) {
        if #available(iOS 26.0, *) {
            let modalVC = UIHostingController(
                rootView: LoopStatusGlassOverlay(
                    viewModel: loopCompletionModalViewModel,
                    sourceFrameProvider: { [weak self] in
                        guard let sourceView = self?.hudView?.loopCompletionHUD.loopStatusTransitionSourceView,
                              sourceView.window != nil else { return nil }
                        return sourceView.convert(sourceView.bounds, to: nil)
                    },
                    onDismiss: { [weak self] in
                        self?.dismiss(animated: false)
                    },
                    onNavigateToSettings: { [weak self] in
                        self?.dismiss(animated: false) { [weak self] in
                            self?.presentSettings()
                        }
                    }
                )
                .environment(\.loopStatusColorPalette, .loopStatus)
            )
            modalVC.modalPresentationStyle = .overFullScreen
            modalVC.view.backgroundColor = .clear
            modalVC.view.accessibilityViewIsModal = true
            present(modalVC, animated: false)
            return
        }

        let modalVC = UIHostingController(
            rootView: LoopStatusModalView(viewModel: loopCompletionModalViewModel,
                                          onDismiss: { [weak self] in
                                             self?.dismiss(animated: false)
                                          },
                                          onNavigateToSettings: { [weak self] in
                                              self?.presentSettings()
                                          })
                .environment(\.loopStatusColorPalette, .loopStatus)
        )
        modalVC.modalPresentationStyle = .overCurrentContext
        modalVC.view.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        modalVC.view.frame = view.bounds
        modalVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        present(modalVC, animated: false)
    }

    /// What has gone wrong since Loop last completed: a device's error first, then the last run's own.
    private func errorSinceLastLoop() async -> Error? {
        if let deviceError = deviceManager.lastError, deviceError.date > (loopManager.lastLoopCompleted ?? .distantPast) {
            return deviceError.error
        }
        if let output = await loopManager.algorithmDisplayState.output, case .failure(let error) = output.recommendationResult {
            return error
        }
        return nil
    }

    @objc private func pumpStatusTapped(_ sender: UIGestureRecognizer) {
        if let pumpStatusView = sender.view as? PumpStatusHUDView {
            executeHUDTapAction(deviceManager.didTapOnPumpStatus(pumpStatusView.pumpManagerProvidedHUD), from: sender.view)
        }
    }

    @objc private func cgmStatusTapped( _ sender: UIGestureRecognizer) {
        executeHUDTapAction(deviceManager.didTapOnCGMStatus(), from: sender.view)
    }

    private func executeHUDTapAction(_ action: HUDTapAction?, from sourceView: UIView?) {
        guard let action = action else {
            return
        }

        switch action {
        case .presentViewController(let vc):
            var completionNotifyingVC = vc
            completionNotifyingVC.completionDelegate = self
            present(completionNotifyingVC, animated: true, completion: nil)
        case .openAppURL(let url):
            UIApplication.shared.open(url)
        case .setupNewCGM:
            addNewCGMManager(from: sourceView)
        case .setupNewPump:
            addNewPumpManager(from: sourceView)
        default:
            return
        }
    }

    private func addNewPumpManager(from sourceView: UIView?) {
        let availablePumpManagers = deviceManager.availablePumpManagers

        switch availablePumpManagers.count {
        case 1:
            if let availablePumpManager = availablePumpManagers.first {
                addPumpManager(withIdentifier: availablePumpManager.identifier)
            }
        default:
            presentPluginPicker(for: .pump)
        }
    }

    private func addNewCGMManager(from sourceView: UIView?) {
        let availableCGMManagers = deviceManager.availableCGMManagers

        switch availableCGMManagers.count {
        case 1:
            if let availableCGMManager = availableCGMManagers.first {
                addCGMManager(withIdentifier: availableCGMManager.identifier)
            }
        default:
            presentPluginPicker(for: .cgm)
        }
    }

    private func presentPluginPicker(for pluginType: PluginPickerView.PluginType) {
        let items: [PluginPickerView.Item] = {
            switch pluginType {
            case .cgm:
                deviceManager.availableCGMManagers.map { PluginPickerView.Item($0) }
            case .pump:
                deviceManager.availablePumpManagers.map { PluginPickerView.Item($0) }
            case .service:
                servicesManager.availableServices.map { PluginPickerView.Item($0) }
            }
        }()
        
        let selectionHandler: ((_ identifier: String) -> Void) = { [weak self] identifier in
            switch pluginType {
            case .cgm:
                self?.addCGMManager(withIdentifier: identifier)
            case .pump:
                self?.addPumpManager(withIdentifier: identifier)
            case .service:
                self?.addService(withIdentifier: identifier)
            }
        }
        
        let picker = PluginPickerView(
            pluginType: pluginType,
            items: items,
            onSelect: { [weak self] item in
                self?.dismiss(animated: true) {
                    selectionHandler(item.id)
                }
            },
            onCancel: { [weak self] in
                self?.dismiss(animated: true, completion: nil)
            }
        )
        
        let hostingController = UIHostingController(rootView: picker)
        hostingController.modalPresentationStyle = .fullScreen
        present(hostingController, animated: true)
    }
    
    // MARK: - Debug Scenarios and Simulated Core Data

    var lastOrientation: UIDeviceOrientation?
    var rotateCount = 0
    let maxRotationsToTrigger = 6
    var rotateTimer: Timer?
    let rotateTimerTimeout = TimeInterval.seconds(2)
    private func maybeOpenDebugMenu() {
        guard FeatureFlags.allowDebugFeatures else {
            return
        }
        // Opens the debug menu if you rotate the phone 6 times (or back & forth 3 times), each rotation within 2 secs.
        if lastOrientation != UIDevice.current.orientation {
            if UIDevice.current.orientation == .portrait && rotateCount >= maxRotationsToTrigger-1 {
                presentDebugMenu()
                rotateCount = 0
                rotateTimer?.invalidate()
                rotateTimer = nil
            } else {
                rotateTimer?.invalidate()
                rotateTimer = Timer.scheduledTimer(withTimeInterval: rotateTimerTimeout, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.rotateCount = 0
                        self?.rotateTimer?.invalidate()
                        self?.rotateTimer = nil
                    }
                }
                rotateCount += 1
            }
        }
        lastOrientation = UIDevice.current.orientation
    }

    private func presentDebugMenu() {
        guard FeatureFlags.allowDebugFeatures else {
            return
        }

        let actionSheet = UIAlertController(title: "Debug", message: nil, preferredStyle: .actionSheet)
        if FeatureFlags.scenariosEnabled {
            actionSheet.addAction(UIAlertAction(title: "Scenarios", style: .default) { _ in
                DispatchQueue.main.async {
                    self.presentScenarioSelector()
                }
            })
        }
        if FeatureFlags.simulatedCoreDataEnabled {
            actionSheet.addAction(UIAlertAction(title: "Simulated Core Data", style: .default) { _ in
                self.presentSimulatedCoreDataMenu()
            })
        }
        actionSheet.addAction(UIAlertAction(title: "Remove Exports Directory", style: .default) { _ in
            if let error = self.criticalEventLogExportManager.removeExportsDirectory() {
                self.presentError(error)
            }
        })
        if FeatureFlags.mockTherapySettingsEnabled {
            actionSheet.addAction(UIAlertAction(title: "Mock Therapy Settings", style: .default) { _ in
                let therapySettings = TherapySettings.mockTherapySettings
                self.settingsManager.mutateLoopSettings { settings in
                    settings.glucoseTargetRangeSchedule = therapySettings.glucoseTargetRangeSchedule
                    settings.preMealTargetRange = therapySettings.correctionRangeOverrides?.preMeal
                    settings.suspendThreshold = therapySettings.suspendThreshold
                    settings.maximumBolus = therapySettings.maximumBolus
                    settings.maximumBasalRatePerHour = therapySettings.maximumBasalRatePerHour
                    settings.insulinSensitivitySchedule = therapySettings.insulinSensitivitySchedule
                    settings.carbRatioSchedule = therapySettings.carbRatioSchedule
                    settings.basalRateSchedule = therapySettings.basalRateSchedule
                    settings.defaultRapidActingModel = therapySettings.defaultRapidActingModel
                }
            })
        }
        actionSheet.addAction(UIAlertAction(title: "Crash the App", style: .destructive) { _ in
            fatalError("Test Crash")
        })
        actionSheet.addAction(UIAlertAction(title: "Delete CGM Manager", style: .destructive) { _ in
            Task { await self.deviceManager.cgmManager?.delete() }
        })

        actionSheet.addAction(UIAlertAction(title: "Delete Pump Manager", style: .destructive) { _ in
            Task { await self.deviceManager.pumpManager?.delete() }
        })

        actionSheet.addCancelAction()
        present(actionSheet, animated: true)
    }

    private func presentScenarioSelector() {
        guard FeatureFlags.scenariosEnabled else {
            fatalError("\(#function) should be invoked only when scenarios are enabled")
        }

        let vc = TestingScenariosTableViewController(scenariosManager: testingScenariosManager)
        present(UINavigationController(rootViewController: vc), animated: true)
    }

    private func addScenarioStepGestureRecognizers() {
        if FeatureFlags.scenariosEnabled {
            let leftSwipe = UISwipeGestureRecognizer(target: self, action: #selector(stepActiveScenarioForward))
            leftSwipe.direction = .left
            let rightSwipe = UISwipeGestureRecognizer(target: self, action: #selector(stepActiveScenarioBackward))
            rightSwipe.direction = .right

            if let toolBar = navigationController?.toolbar {
                toolBar.addGestureRecognizer(leftSwipe)
                toolBar.addGestureRecognizer(rightSwipe)
            }
        }
    }

    private func presentSimulatedCoreDataMenu() {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        let actionSheet = UIAlertController(title: "Simulated Core Data", message: nil, preferredStyle: .actionSheet)
        actionSheet.addAction(UIAlertAction(title: "Generate Simulated Historical", style: .default) { _ in
            self.presentConfirmation(actionSheetMessage: "All existing Core Data older than 24 hours will be purged before generating new simulated historical Core Data. Are you sure?", actionTitle: "Generate Simulated Historical") {
                self.generateSimulatedHistoricalCoreData()
            }
        })
        actionSheet.addAction(UIAlertAction(title: "Purge Historical", style: .default) { _ in
            self.presentConfirmation(actionSheetMessage: "All existing Core Data older than 24 hours will be purged. Are you sure?", actionTitle: "Purge Historical") {
                self.purgeHistoricalCoreData()
            }
        })
        actionSheet.addCancelAction()
        present(actionSheet, animated: true)
    }

    private func generateSimulatedHistoricalCoreData() {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        presentActivityIndicator(title: "Simulated Core Data", message: "Generating simulated historical...") { dismissActivityIndicator in
            self.simulatedData.purgeHistoricalCoreData() { error in
                DispatchQueue.main.async {
                    if let error = error {
                        dismissActivityIndicator()
                        self.presentError(error)
                        return
                    }

                    self.simulatedData.generateSimulatedHistoricalCoreData() { error in
                        DispatchQueue.main.async {
                            dismissActivityIndicator()
                            if let error = error {
                                self.presentError(error)
                            }
                        }
                    }
                }
            }
        }
    }

    private func purgeHistoricalCoreData() {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        presentActivityIndicator(title: "Simulated Core Data", message: "Purging historical...") { dismissActivityIndicator in
            self.simulatedData.purgeHistoricalCoreData() { error in
                DispatchQueue.main.async {
                    dismissActivityIndicator()
                    if let error = error {
                        self.presentError(error)
                    }
                }
            }
        }
    }

    private func presentConfirmation(actionSheetMessage: String, actionTitle: String, handler: @escaping () -> Void) {
        let actionSheet = UIAlertController(title: nil, message: actionSheetMessage, preferredStyle: .actionSheet)
        actionSheet.addAction(UIAlertAction(title: actionTitle, style: .destructive) { _ in handler() })
        actionSheet.addCancelAction()
        present(actionSheet, animated: true)
    }

    private func presentError(_ error: Error, handler: (() -> Void)? = nil) {
        let alert = UIAlertController(title: "Error", message: "An error occurred: \(String(describing: error))", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in handler?() })
        present(alert, animated: true)
    }

    private func presentActivityIndicator(title: String, message: String, completion: @escaping (@escaping () -> Void) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addActivityIndicator()
        present(alert, animated: true) { completion { alert.dismiss(animated: true) } }
    }

    @objc private func stepActiveScenarioForward() {
        testingScenariosManager.stepActiveScenarioForward { _ in }
    }

    @objc private func stepActiveScenarioBackward() {
        testingScenariosManager.stepActiveScenarioBackward { _ in }
    }
}

extension UIAlertController {
    func addActivityIndicator() {
        let frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        let activityIndicator = UIActivityIndicatorView(frame: frame)
        activityIndicator.style = .default
        activityIndicator.startAnimating()
        let viewController = UIViewController()
        viewController.preferredContentSize = frame.size
        viewController.view.addSubview(activityIndicator)
        setValue(viewController, forKey: "contentViewController")
    }
}

extension StatusTableViewController: CompletionDelegate {
    func completionNotifyingDidComplete(_ object: CompletionNotifying) {
        if let vc = object as? UIViewController {
            if presentedViewController === vc {
                dismiss(animated: true, completion: nil)
            } else {
                vc.dismiss(animated: true, completion: nil)
            }
        }
    }
}

extension StatusTableViewController: PumpManagerStatusObserver {
    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        log.default("PumpManager:%{public}@ did update status", String(describing: type(of: pumpManager)))
        
        let reportedBolusState = cancellation.map { status.bolusState.whileCanceling($0.dose, waitsForAnswer: usesRedesign) } ?? status.bolusState
        if basalDeliveryState == status.basalDeliveryState,
           bolusState == reportedBolusState
        {
            // if the basal and bolus states have not changed, still update UI
            Task { @MainActor in
                refreshContext.update(with: .status)
                await self.reloadData(animated: true)
            }
        } else {
            basalDeliveryState = status.basalDeliveryState
            bolusState = reportedBolusState
        }
    }
}

extension DoseEntry {
    /// Whether this is the same delivery as `other`, whatever its amounts have been updated to since. Not every pump
    /// identifies its boluses, and then the amount and the time it started have to do.
    func isSameDelivery(as other: DoseEntry) -> Bool {
        if let doseId, let otherId = other.doseId { return doseId == otherId }
        if let syncIdentifier, let otherIdentifier = other.syncIdentifier { return syncIdentifier == otherIdentifier }
        return programmedUnits == other.programmedUnits && abs(startDate.timeIntervalSince(other.startDate)) < 1
    }
}

extension PumpManagerStatus.BolusState {
    /// What to show for a state the pump reports while `dose` is being stopped. Only a different bolus takes over
    /// before the pump has answered. The classic row lets "no bolus" through, because it then shows its own estimate.
    func whileCanceling(_ dose: DoseEntry, waitsForAnswer: Bool) -> Self {
        switch self {
        case .inProgress(let current) where !current.isSameDelivery(as: dose): return self
        case .noBolus where !waitsForAnswer: return self
        default: return .canceling
        }
    }
}

extension StatusTableViewController: CGMManagerStatusObserver {
    func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        refreshContext.update(with: .status)
        Task { await reloadData(animated: true) }
    }
}

/// Watches one bolus. A pump can hand its observers a different reporter from the one it returned, and boluses can
/// follow each other closely, so the observation itself says which bolus a report is about.
private final class BolusObservation: DoseProgressObserver {
    let dose: DoseEntry
    let reporter: DoseProgressReporter
    /// The reporter has nothing more to say.
    var hasCompleted = false
    private let didProgress: (BolusObservation) -> Void

    init(dose: DoseEntry, reporter: DoseProgressReporter, didProgress: @escaping (BolusObservation) -> Void) {
        self.dose = dose
        self.reporter = reporter
        self.didProgress = didProgress
    }

    func doseProgressReporterDidUpdate(_ doseProgressReporter: DoseProgressReporter) {
        didProgress(self)
    }
}

/// One tap on Stop.
private struct BolusCancellation {
    let id = UUID()
    let dose: DoseEntry
}

extension StatusTableViewController {
    fileprivate func addCGMManager(withIdentifier identifier: String) {
        switch deviceManager.setupCGMManager(withIdentifier: identifier) {
        case .failure(let error):
            log.error("Failure to setup CGM manager with identifier '%{public}@': %{public}@", identifier, String(describing: error))
        case .success(let success):
            switch success {
            case .userInteractionRequired(var setupViewController):
                setupViewController.cgmManagerOnboardingDelegate = deviceManager
                setupViewController.completionDelegate = self
                show(setupViewController, sender: self)
            case .createdAndOnboarded:
                log.default("CGM manager with identifier '%{public}@' created and onboarded", identifier)
            }
        }
    }
}

extension StatusTableViewController {
    fileprivate func addPumpManager(withIdentifier identifier: String) {
        guard let maximumBasalRate = settingsManager.settings.maximumBasalRatePerHour,
              let maxBolus = settingsManager.settings.maximumBolus,
              let basalSchedule = settingsManager.settings.basalRateSchedule else
        {
            log.error("Failure to setup pump manager: incomplete settings")
            return
        }
        
        let settings = PumpManagerSetupSettings(maxBasalRateUnitsPerHour: maximumBasalRate,
                                                maxBolusUnits: maxBolus,
                                                basalSchedule: basalSchedule)
        switch deviceManager.setupPumpManagerUI(withIdentifier: identifier, initialSettings: settings) {
        case .failure(let error):
            log.error("Failure to setup pump manager with identifier '%{public}@': %{public}@", identifier, String(describing: error))
        case .success(let success):
            switch success {
            case .userInteractionRequired(var setupViewController):
                setupViewController.pumpManagerOnboardingDelegate = deviceManager
                setupViewController.completionDelegate = self
                show(setupViewController, sender: self)
            case .createdAndOnboarded:
                log.default("Pump manager with identifier '%{public}@' created and onboarded", identifier)
            }
        }
    }
}

extension StatusTableViewController: BluetoothObserver {
    func bluetoothDidUpdateState(_ state: BluetoothState) {
        refreshContext.update(with: .status)
        Task { await reloadData(animated: true) }
    }
}

// MARK: - SettingsViewModel delegation
extension StatusTableViewController: SettingsViewModelDelegate {
    var automaticDosingEnabled: Bool {
        get {
            settingsManager.dosingEnabled
        }
        set {
            if settingsManager.dosingEnabled != newValue {
                settingsManager.dosingEnabled = newValue
            }
        }
    }
    
    var closedLoopDescriptiveText: String? {
        return deviceManager.closedLoopDisallowedLocalizedDescription
    }
    
    var automationHistory: [AutomationHistoryEntry] {
        loopManager.automationHistory
    }

    func dosingEnabledChanged(_ value: Bool) {
        settingsManager.mutateLoopSettings { settings in
            settings.dosingEnabled = value
        }
    }
    
    func dosingStrategyChanged(_ strategy: AutomaticDosingStrategy) {
        settingsManager.mutateLoopSettings { settings in
            settings.automaticDosingStrategy = strategy
        }
    }
}

// MARK: - Services delegation

extension StatusTableViewController: ServicesViewModelDelegate {
    func addService(withIdentifier identifier: String) {
        switch servicesManager.setupService(withIdentifier: identifier) {
        case .failure(let error):
            log.default("Failure to setup service with identifier '%{public}@': %{public}@", identifier, String(describing: error))
        case .success(let success):
            switch success {
            case .userInteractionRequired(var setupViewController):
                setupViewController.serviceOnboardingDelegate = servicesManager
                setupViewController.completionDelegate = self
                show(setupViewController, sender: self)
            case .createdAndOnboarded:
                log.default("Service with identifier '%{public}@' created and onboarded", identifier)
            }
        }
    }

    func gotoService(withIdentifier identifier: String) {
        guard let serviceUI = servicesManager.activeServices.first(where: { $0.pluginIdentifier == identifier }) as? ServiceUI else {
            return
        }
        showServiceSettings(serviceUI)
    }

    fileprivate func showServiceSettings(_ serviceUI: ServiceUI) {
        var settingsViewController = serviceUI.settingsViewController(colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures)
        settingsViewController.serviceOnboardingDelegate = servicesManager
        settingsViewController.completionDelegate = self
        show(settingsViewController, sender: self)
    }
}

extension StatusTableViewController {
    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateStatusBar()
    }
}

// Without a top status bar, the banner runs to the top edge and the display corners round it.
private struct WarningBannerStyle: ViewModifier {
    let fullBleedTopInset: CGFloat?

    func body(content: Content) -> some View {
        if let fullBleedTopInset {
            content
                .padding(.top, fullBleedTopInset)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .background(Color.critical)
        } else {
            content
                .padding(8)
                .background(Color.critical.cornerRadius(10))
                .padding([.top, .horizontal], 8)
        }
    }
}

// MARK: - Redesigned Now screen

extension StatusTableViewController {
    private func nowHostingCell<Content: View>(for indexPath: IndexPath, @ViewBuilder content: () -> Content) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.nowHostingCellIdentifier, for: indexPath)
        cell.selectionStyle = .none
        cell.backgroundColor = .clear
        cell.contentConfiguration = UIHostingConfiguration(content: content).margins(.all, 0)
        return cell
    }

    func presentSettingsFromTab() {
        if presentedViewController != nil {
            return
        }
        presentSettings()
    }

    private func showPredictionFromNow() {
        guard settingsManager.dosingEnabled || !FeatureFlags.simpleBolusCalculatorEnabled else { return }
        pushFromNow(PredictionScreen(loopDataManager: loopManager, provider: nowModel.provider))
    }

    private func showCarbsFromNow() {
        pushFromNow(CarbsOnBoardScreen(loopDataManager: loopManager, carbStore: carbStore, provider: nowModel.provider,
                                       canAdd: onboardingManager.isComplete, addCarbs: { [weak self] in self?.userTappedAddCarbs() }))
    }

    private func pushFromNow<Screen: View>(_ screen: Screen) {
        let controller = UIHostingController(rootView: screen.environmentObject(deviceManager.displayGlucosePreference))
        controller.hidesBottomBarWhenPushed = true
        navigationController?.pushViewController(controller, animated: true)
    }

    func showDay(_ day: Date) {
        let detail = UIHostingController(rootView: DayDetailView(provider: nowModel.provider, day: day))
        // As for the Insulin, Carbohydrates and Predicted Glucose screens pushed from Now.
        detail.hidesBottomBarWhenPushed = true
        navigationController?.pushViewController(detail, animated: true)
    }

    private func showLoopStatusFromNow() {
        // The classic HUD keeps this current; the new interface has no HUD, so set it before presenting.
        loopCompletionModalViewModel.ago = loopManager.lastLoopCompleted.map { Date().timeIntervalSince($0) }
        let sheet = UIHostingController(rootView: LoopStatusSheet(
            viewModel: loopCompletionModalViewModel,
            provider: nowModel.provider,
            lastError: { [weak self] in await self?.errorSinceLastLoop() },
            retry: { [weak self] in await self?.deviceManager.refreshDeviceData() },
            openSettings: { [weak self] in
                self?.dismiss(animated: true) { self?.presentSettings() }
            },
            done: { [weak self] in self?.dismiss(animated: true) }
        ).environment(\.loopStatusColorPalette, .loopStatus))
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
    }
}
