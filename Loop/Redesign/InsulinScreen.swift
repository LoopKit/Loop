//
//  InsulinScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import Charts
import LoopAlgorithm
import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI

private typealias P = LoopDesign.Palette

// MARK: - Active insulin over time

/// Active insulin from a few hours ago until it runs out, if nothing more is given.
struct ActiveInsulinCurve {
    /// Less than this reads as none: it is under what most pumps give in one go.
    static let negligible = 0.05

    let values: [TimedValue]
    let current: Double?
    let now: Date

    private var ahead: [TimedValue] { values.filter { $0.date > now } }

    /// `timeline` has a value every five minutes, so a bolus given since the last one is only in `current`, which the
    /// curve passes through.
    init(timeline: [TimedValue], current: Double?, now: Date) {
        self.current = current ?? nearest(timeline.map { ($0.date, $0.value) }, to: now, within: 10 * 60)
        self.now = now
        let passing = self.current.map { [TimedValue(date: now, value: $0)] } ?? []
        values = timeline.isEmpty ? [] : timeline.filter { $0.date < now } + passing + timeline.filter { $0.date > now }
    }

    /// When it has run out for good. A dose logged for later can lift the curve again, so this is the end of the last
    /// stretch with insulin working. Below zero, where basal was held back, it is when the shortfall has gone.
    var goneBy: Date? {
        guard let current, abs(current) >= Self.negligible else { return nil }
        return end { current > 0 ? $0 >= Self.negligible : $0 <= -Self.negligible }
    }

    var halfGoneBy: Date? {
        guard let current, current >= Self.negligible else { return nil }
        return end { $0 > current / 2 }
    }

    /// The first time ahead from which `isLeft` never holds again, or nil if it still holds at the end.
    private func end(while isLeft: (Double) -> Bool) -> Date? {
        let ahead = ahead
        guard let last = ahead.lastIndex(where: { isLeft($0.value) }) else { return ahead.first?.date }
        return last + 1 < ahead.count ? ahead[last + 1].date : nil
    }

    /// What the chart shows: four hours back, and on until a little after the insulin has gone.
    var window: DateInterval {
        let end = min(max(goneBy ?? now.addingTimeInterval(.hours(2)), now.addingTimeInterval(.hours(2))), now.addingTimeInterval(.hours(12)))
        return DateInterval(start: now.addingTimeInterval(-.hours(4)), end: end.addingTimeInterval(.minutes(25)))
    }
}

// MARK: - The log

/// One line of the delivery log.
enum InsulinLogRow: Identifiable {
    case event(InsulinDeliveryLogEvent)
    /// Basal that ran without the person changing it, newest first.
    case basal([DoseEntry])

    var id: String {
        switch self {
        // A suspend and its resume share the dose's identifier.
        case .event(let event): return "\(event.id)-\(event.date.timeIntervalSince1970)"
        case .basal(let doses): return "basal-\(doses.last?.startDate.timeIntervalSince1970 ?? 0)"
        }
    }

    var date: Date {
        switch self {
        case .event(let event): return event.date
        case .basal(let doses): return doses.first?.startDate ?? .distantPast
        }
    }

    /// The log, newest first. Loop can change basal every five minutes, so basal rows fold together until something the
    /// person did, or a suspend, comes between them. As in the Logbook, Loop's own boluses don't break a run, and every
    /// bolus keeps its own row.
    ///
    /// Basal comes from the doses rather than the events, which leave out basal whose dosing decision is no longer kept.
    static func rows(doses: [DoseEntry], events: [InsulinDeliveryLogEvent]) -> [InsulinLogRow] {
        let basal = doses.filter { ($0.type == .basal || $0.type == .tempBasal) && !$0.isTempBasalSetByHand }.map { InsulinLogRow.basal([$0]) }
        let others = events.filter { event in
            guard case .pumpEvent(.basal(let kind, _), _) = event.type else { return true }
            if case .manualTempBasal = kind { return true }
            return false
        }.map { InsulinLogRow.event($0) }

        var rows: [InsulinLogRow] = []
        var run: [DoseEntry] = []
        func endRun() {
            if !run.isEmpty { rows.append(.basal(run)) }
            run = []
        }
        for row in (basal + others).sorted(by: { $0.date > $1.date }) {
            switch row {
            case .basal(let doses):
                run += doses
            case .event(let event):
                if !event.isAutomaticBolus { endRun() }
                rows.append(row)
            }
        }
        endRun()
        return rows.sorted { $0.date > $1.date }
    }
}

extension InsulinDeliveryLogEvent {
    var isAutomaticBolus: Bool {
        if case .pumpEvent(.bolus(.automated, _, _), _) = type { return true }
        return false
    }

    /// A bolus the person gave or logged, rather than one Loop gave.
    var isOwnBolus: Bool {
        if case .pumpEvent(.bolus, _) = type { return !isAutomaticBolus }
        return false
    }

    var dose: DoseEntry? {
        if case .pumpEvent(_, let dose) = type { return dose }
        return nil
    }

    /// What Loop recommended when the person gave this bolus.
    var recommendedUnits: Double? {
        switch type {
        case .pumpEvent(.bolus(.meal(let amount, _, _), _, _), _): return amount.doubleValue(for: .internationalUnit)
        case .pumpEvent(.bolus(.correction(let amount), _, _), _): return amount?.doubleValue(for: .internationalUnit)
        default: return nil
        }
    }

    /// "45 g 🍕", for a bolus given with carbs.
    var meal: String? {
        guard case .pumpEvent(.bolus(.meal(_, let carbs, let emoji), _, _), _) = type else { return nil }
        return [LoopFormat.grams(carbs.doubleValue(for: .gram)), emoji].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension DoseEntry {
    var isTempBasalSetByHand: Bool { type == .tempBasal && automatic == false }

    /// Units given inside `interval` by `now`. A temp basal is recorded with the whole time it is set to run.
    func unitsGiven(in interval: DateInterval, by now: Date) -> Double {
        guard type == .basal || type == .tempBasal else { return deliveredUnits ?? programmedUnits }
        let start = max(startDate, interval.start), end = min(endDate, interval.end, now)
        guard end > start, duration > 0 else { return 0 }
        return (endDate > now ? programmedUnits : unitsInDeliverableIncrements) * end.timeIntervalSince(start) / duration
    }
}

// MARK: - What the pump is doing

/// What basal is doing now, decided from the same state as Loop's other insulin screen.
enum BasalNow: Equatable {
    case noPump
    case suspended
    case noDelivery
    /// A temp basal the person set, which Loop waits for.
    case setByHand(until: Date)
    case scheduled
    case stopped
    case lowered
    case raised

    init(state: InsulinDeliveryOverview.State, hasPump: Bool, rate: Double?, plan: Double?, tempBasal: DoseEntry?, now: Date) {
        switch state {
        case _ where !hasPump:
            self = .noPump
        case .error(.suspended):
            self = .suspended
        case .error(.noDelivery):
            self = .noDelivery
        case .automationOn, .automationOff:
            if let tempBasal, tempBasal.isTempBasalSetByHand, tempBasal.endDate > now {
                self = .setByHand(until: tempBasal.endDate)
            } else if case .automationOn(.decreased, _) = state {
                self = rate == 0 ? .stopped : .lowered
            } else if case .automationOn(.increased, _) = state, let rate, let plan, rate > plan {
                // Loop also calls delivery increased just after an automatic bolus, with basal as scheduled.
                self = .raised
            } else {
                self = .scheduled
            }
        }
    }
}

// MARK: - Model

@MainActor
final class InsulinScreenModel: ObservableObject {
    struct Day {
        let rows: [InsulinLogRow]
        /// Doses logged for a time after the day has ended.
        let upcoming: [InsulinLogRow]
        let split: InsulinSplit
        let interval: DateInterval
    }

    @Published private(set) var curve: ActiveInsulinCurve?
    @Published private(set) var log: Day?
    @Published private(set) var logError: String?
    @Published var day: Date { didSet { if day != oldValue { log = nil; loadLog() } } }

    /// The Now screen's model, so both screens give the same active insulin, basal and prediction.
    let now: NowModel
    /// Loop's other insulin screen's model, which decides what the pump is doing and names each event.
    let delivery: InsulinDeliveryLogViewModel
    private let loopDataManager: LoopDataManager
    private var logTask: Task<Void, Never>?
    private var curveTask: Task<Void, Never>?

    init(now: NowModel, delivery: InsulinDeliveryLogViewModel, loopDataManager: LoopDataManager) {
        self.now = now
        self.delivery = delivery
        self.loopDataManager = loopDataManager
        day = Calendar.current.startOfDay(for: Date())
    }

    var isToday: Bool { Calendar.current.isDateInToday(day) }

    /// The first whole day Loop still keeps, as in the Logbook.
    var isFirstDay: Bool { day <= Calendar.current.startOfDay(for: now.provider.localHistoryStart.addingTimeInterval(.days(1))) }

    func step(days: Int) {
        day = Calendar.current.date(byAdding: .day, value: days, to: day) ?? day
    }

    func refresh() {
        now.refresh()
        Task { await delivery.fetchData() }
        curveTask?.cancel()
        curveTask = Task {
            let date = Date()
            let window = DateInterval(start: date.addingTimeInterval(-.hours(4)), end: date.addingTimeInterval(.hours(12) + InsulinMath.defaultInsulinActivityDuration))
            let values = (try? await loopDataManager.insulinOnBoardTimeline(in: window)) ?? []
            guard !Task.isCancelled else { return }
            curve = ActiveInsulinCurve(timeline: values.map { TimedValue(date: $0.startDate, value: $0.value) }, current: loopDataManager.activeInsulin?.value, now: date)
        }
        loadLog()
    }

    func loadLog() {
        logTask?.cancel()
        logTask = Task {
            let calendar = Calendar.current
            let whole = DateInterval(start: day, end: calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(.days(1)))
            // A dose can be logged up to six hours ahead, which late in the evening is tomorrow.
            let interval = isToday ? DateInterval(start: day, end: max(whole.end, Date().addingTimeInterval(.hours(6)))) : whole
            do {
                async let history = now.provider.dayHistory(whole)
                let (doses, events) = try await delivery.dayLog(in: interval)
                let split = try await history.insulinSplit
                guard !Task.isCancelled else { return }
                log = Day(rows: InsulinLogRow.rows(doses: doses.filter { $0.startDate < whole.end }, events: events.filter { $0.date < whole.end }),
                          upcoming: InsulinLogRow.rows(doses: [], events: events.filter { $0.date >= whole.end }),
                          split: split, interval: whole)
                logError = nil
            } catch {
                guard !Task.isCancelled else { return }
                logError = error.localizedDescription
            }
        }
    }

    func delete(_ dose: DoseEntry) async throws {
        try await now.provider.delete(dose: dose)
        refresh()
    }

    /// How much of one bolus is still working.
    func stillActive(_ dose: DoseEntry) -> Double {
        [dose.simpleDose(with: loopDataManager.insulinModel(for: dose.insulinType))].annotated(with: []).insulinOnBoard(at: Date())
    }
}

// MARK: - Screen

/// How much insulin is working, when it will have gone, and what has been given.
///
/// The curve is drawn in units against the boluses behind it, also in units, so each bolus can be seen going in and
/// running down. The rows under it are drawn as the same insulin is drawn in the chart and the log.
struct InsulinScreen: View {
    struct Actions {
        /// Shows everything Loop recorded about a dose, as text to share.
        var showRecord: (DoseEntry) -> Void = { _ in }
        /// Nil where logging doses is switched off.
        var logDose: (() -> Void)?
        /// The older tables of pump events and reservoir readings, for when there is no pump to show them.
        var showStoredRecords: () -> Void = {}
    }

    @StateObject private var model: InsulinScreenModel
    @ObservedObject private var now: NowModel
    private let actions: Actions

    init(model: InsulinScreenModel, actions: Actions) {
        _model = StateObject(wrappedValue: model)
        now = model.now
        self.actions = actions
    }

    private var delivery: InsulinDeliveryLogViewModel.DisplayData? {
        switch model.delivery.state {
        case .loading: return nil
        case .fetched(let data), .refreshing(let data): return data
        }
    }

    var body: some View {
        List {
            Section { activeInsulin }
            if let delivery {
                Section { deliveringNow(delivery) }
            }
            if let upcoming = model.log?.upcoming, let first = upcoming.last {
                Section {
                    ForEach(upcoming) { logRow($0, in: DateInterval(start: first.date, duration: 0)) }
                } header: {
                    Text(LoopFormat.weekdayDay(first.date)).textCase(nil)
                }
            }
            log
            if now.pump == nil {
                Section {
                    Button(action: actions.showStoredRecords) {
                        LabeledContent {
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(P.inkMuted)
                        } label: {
                            Text(NSLocalizedString("Stored pump records", comment: "Row on the Insulin screen when no pump is set up; opens tables of old pump events, reservoir readings and logged doses"))
                                .foregroundStyle(P.ink)
                        }
                    }
                } footer: {
                    Text(NSLocalizedString("See or delete everything kept from a pump you used before.", comment: "Under the stored pump records row on the Insulin screen"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(LoopDesign.Space.s4)
        .contentMargins(.top, LoopDesign.Space.s2, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(P.surface)
        .navigationTitle(Text("Insulin"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let logDose = actions.logDose {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: logDose) {
                        Text("Log Dose", comment: "Accessibility label for the manual dose entry button on the insulin delivery screen")
                    }
                }
            }
        }
        .refreshable { model.refresh() }
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .LoopDataUpdated).debounce(for: .seconds(2), scheduler: RunLoop.main)) { _ in
            model.refresh()
        }
    }

    // MARK: Active insulin

    private var activeUnits: Double? { model.curve?.current ?? now.iob }

    private var activeInsulin: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(NSLocalizedString("Active Insulin", comment: "Title describing quantity of still-absorbing insulin"))
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.inkMuted)
                if let activeUnits {
                    HStack(alignment: .firstTextBaseline, spacing: LoopDesign.Space.s1) {
                        Text(LoopFormat.number(activeUnits, decimals: 2))
                            .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(P.ink)
                            .contentTransition(.numericText())
                        Text(NSLocalizedString("U", comment: "Abbreviation for insulin units, after the amount on the bolus screen"))
                            .font(.system(size: 28, weight: .semibold, design: .rounded))
                            .foregroundStyle(P.inkMuted)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                }
                if let curve = model.curve {
                    Text(Self.summary(curve, units: activeUnits))
                        .font(LoopDesign.Typeface.subhead)
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            if let curve = model.curve, !curve.values.isEmpty {
                ActiveInsulinChart(curve: curve, boluses: boluses(in: curve.window))
            } else {
                ChartPlaceholder(message: model.curve == nil ? "" : NSLocalizedString("Loop can't work out your active insulin right now", comment: "In place of the chart on the Insulin screen when active insulin isn't known"), height: 200)
                    .overlay { if model.curve == nil { ProgressView() } }
            }
        }
        .padding(.vertical, LoopDesign.Space.s1)
    }

    /// Loop counts active insulin against the basal schedule, so it can be nothing, or less than nothing, while basal runs.
    private static func summary(_ curve: ActiveInsulinCurve, units: Double?) -> String {
        guard let units, let current = curve.current else { return "" }
        if units <= -ActiveInsulinCurve.negligible {
            guard let goneBy = curve.goneBy else {
                return NSLocalizedString("Less insulin is working than your basal schedule would give.", comment: "Under a negative amount of active insulin on the Insulin screen")
            }
            return String(format: NSLocalizedString("Less insulin is working than your basal schedule would give. That evens out by %1$@.", comment: "Under a negative amount of active insulin on the Insulin screen. (1: time)"), LoopFormat.time(goneBy))
        }
        guard current >= ActiveInsulinCurve.negligible else {
            return NSLocalizedString("Nothing is working beyond your scheduled basal.", comment: "Under the amount of active insulin on the Insulin screen when it is about zero")
        }
        guard let half = curve.halfGoneBy, let goneBy = curve.goneBy else {
            return NSLocalizedString("Loop can't say when it will run out right now.", comment: "Under the amount of active insulin on the Insulin screen when the forecast is missing or too short")
        }
        return String(format: NSLocalizedString("Half gone by %1$@ and all gone by %2$@, if nothing more is given.", comment: "Under the amount of active insulin on the Insulin screen: when it runs out. (1: time half is left; 2: time none is left)"), LoopFormat.time(half), LoopFormat.time(goneBy))
    }

    private func boluses(in window: DateInterval) -> [BolusEvent] {
        (delivery?.events ?? []).compactMap { event in
            guard event.isAutomaticBolus || event.isOwnBolus, let units = event.dose?.confirmedUnits, let dose = event.dose, window.contains(event.date) else { return nil }
            return BolusEvent(id: event.id, date: event.date, units: units, automatic: event.isAutomaticBolus, manuallyEntered: dose.manuallyEntered)
        }
    }

    // MARK: Now

    @ViewBuilder
    private func deliveringNow(_ data: InsulinDeliveryLogViewModel.DisplayData) -> some View {
        basalRow(data)
        if now.pump != nil {
            lastBolus(automatic: true, in: data.events, title: NSLocalizedString("Last automatic bolus", comment: "Insulin screen row: the latest bolus Loop gave by itself"))
        }
        lastBolus(automatic: false, in: data.events, title: NSLocalizedString("Your last bolus", comment: "Insulin screen row: the latest bolus the person gave or logged themselves"))
    }

    private var tempBasal: DoseEntry? {
        if case .tempBasal(let dose)? = now.basalDeliveryState { return dose }
        return nil
    }

    private var basalStart: Date? {
        switch now.basalDeliveryState {
        case .tempBasal(let dose)?: return dose.startDate
        case .suspended(let date)?, .active(let date)?: return date
        default: return nil
        }
    }

    @ViewBuilder
    private func basalRow(_ data: InsulinDeliveryLogViewModel.DisplayData) -> some View {
        let basal = BasalNow(state: data.insulinDeliveryState, hasPump: now.pump != nil, rate: now.basalRate, plan: now.scheduledBasalRate, tempBasal: tempBasal, now: now.now)
        let (title, detail) = words(for: basal, state: data.insulinDeliveryState)
        // A device pump can hold a rate for days, and "since 09:12" would then name the wrong day.
        let since = basalStart.flatMap { Calendar.current.isDateInToday($0) ? String(format: NSLocalizedString("since %@", comment: "Format fragment for a start time"), LoopFormat.time($0)) : nil }
        LogEntryRow(entry: LogEntry(
            id: "basal", date: now.now, title: title, subtitle: detail,
            amount: basal == .noPump ? "" : now.basalRate.map(LoopFormat.rate) ?? "–",
            amountColor: P.ink, detail: basal == .noPump ? "" : since ?? "",
            icon: basal == .suspended ? "pause.fill" : basal == .noDelivery ? "exclamationmark" : "waveform.path.ecg",
            iconStyle: basal == .suspended ? .solid(P.statusWarning) : basal == .noDelivery ? .solid(P.statusCritical) : .basal,
            filters: []))
    }

    private func words(for basal: BasalNow, state: InsulinDeliveryOverview.State) -> (title: String, detail: String) {
        switch basal {
        case .noPump:
            return (NSLocalizedString("No pump set up", comment: "Insulin screen row when Loop has no pump"),
                    NSLocalizedString("Loop only counts the insulin you log here.", comment: "Under 'No pump set up' on the Insulin screen"))
        case .suspended:
            return (NSLocalizedString("Insulin Suspended", comment: "The title of the cell indicating the pump is suspended"),
                    NSLocalizedString("Your pump gives nothing until you resume it.", comment: "Under 'Insulin Suspended' on the Insulin screen"))
        case .noDelivery:
            return (NSLocalizedString("No Delivery", comment: "Insulin screen row when the pump can't give insulin"),
                    NSLocalizedString("Your pump isn't giving basal. Check it now.", comment: "Under 'No Delivery' on the Insulin screen"))
        case .setByHand(let until):
            return (NSLocalizedString("Your temp basal", comment: "Insulin screen row while a temporary basal rate the person set is running"),
                    String(format: NSLocalizedString("You set this rate. It runs until %1$@.", comment: "Under 'Your temp basal' on the Insulin screen. (1: time it ends)"), LoopFormat.time(until)))
        case .scheduled:
            if state == .automationOff {
                return (NSLocalizedString("Scheduled basal", comment: "Insulin screen row while basal follows the person's schedule"),
                        NSLocalizedString("Closed loop is off, so Loop isn't changing it.", comment: "Under 'Scheduled basal' on the Insulin screen while closed loop is off"))
            }
            return (NSLocalizedString("Scheduled basal", comment: "Insulin screen row while basal follows the person's schedule"),
                    now.closedLoopPaused
                    ? NSLocalizedString("Closed loop is paused, so Loop isn't changing it.", comment: "Under 'Scheduled basal' on the Insulin screen while closed loop can't run")
                    : NSLocalizedString("Loop isn't changing it right now.", comment: "Under 'Scheduled basal' on the Insulin screen while closed loop is running"))
        case .stopped:
            return (NSLocalizedString("Loop has stopped basal", comment: "Insulin screen row while Loop has set basal to zero"), [plan, reason(lowered: true)].compactMap { $0 }.joined(separator: " "))
        case .lowered:
            return (NSLocalizedString("Loop has lowered basal", comment: "Insulin screen row while Loop is giving less basal than scheduled"), [plan, reason(lowered: true)].compactMap { $0 }.joined(separator: " "))
        case .raised:
            return (NSLocalizedString("Loop has raised basal", comment: "Insulin screen row while Loop is giving more basal than scheduled"), [plan, reason(lowered: false)].compactMap { $0 }.joined(separator: " "))
        }
    }

    private var plan: String? {
        now.scheduledBasalRate.map { rate in
            if let preset = now.preset?.createPreset().name, rate != now.programmedBasalRate {
                return String(format: NSLocalizedString("Your schedule with %1$@ on is %2$@.", comment: "Insulin screen: the basal rate a preset changes the schedule to. (1: preset name; 2: rate, e.g. 0.65 U/h)"), preset, LoopFormat.rate(rate))
            }
            return String(format: NSLocalizedString("Your schedule is %1$@.", comment: "Insulin screen: the scheduled basal rate at the moment. (1: rate, e.g. 1.25 U/h)"), LoopFormat.rate(rate))
        }
    }

    /// Only said while the prediction still supports it; the rate may have been set a few minutes ago.
    private func reason(lowered: Bool) -> String? {
        let ahead = now.prediction.filter { $0.date >= now.now }
        guard let target = now.targetRange, let point = lowered ? ahead.min(by: { $0.mgdl < $1.mgdl }) : ahead.last,
              lowered ? point.mgdl < target.lowerBound : point.mgdl > target.upperBound else { return nil }
        return String(format: lowered
                      ? NSLocalizedString("Loop predicts %1$@ %2$@ by %3$@, below your target.", comment: "Insulin screen: why Loop is giving less basal. (1: predicted glucose; 2: glucose unit; 3: time)")
                      : NSLocalizedString("Loop predicts %1$@ %2$@ by %3$@, above your target.", comment: "Insulin screen: why Loop is giving more basal. (1: predicted glucose; 2: glucose unit; 3: time)"),
                      now.unit.formatPrediction(point.mgdl), now.unit.unitName, LoopFormat.time(point.date))
    }

    @ViewBuilder
    private func lastBolus(automatic: Bool, in events: [InsulinDeliveryLogEvent], title: String) -> some View {
        if let event = events.filter({ (automatic ? $0.isAutomaticBolus : $0.isOwnBolus) && $0.date <= now.now }).max(by: { $0.date < $1.date }), let dose = event.dose {
            NavigationLink {
                details(dose, event: event)
            } label: {
                LogEntryRow(entry: entry(for: event, title: title,
                                         subtitle: dose.confirmedUnits == nil ? nil : now.now.timeIntervalSince(event.date) < 60
                                         ? NSLocalizedString("Just now", comment: "Insulin screen: a bolus was given less than a minute ago")
                                         : String(format: NSLocalizedString("%1$@ ago", comment: "Insulin screen: how long ago a bolus was given. (1: duration, e.g. 2h 5m)"), LoopFormat.ago(event.date, now: now.now))))
            }
        } else {
            LogEntryRow(entry: LogEntry(
                id: title, date: now.now, title: title,
                subtitle: NSLocalizedString("None in the last 24 hours", comment: "Insulin screen row when there has been no bolus in the last 24 hours"),
                amount: "", amountColor: P.ink, detail: "",
                icon: automatic ? Self.automaticIcon : Self.ownIcon, iconStyle: automatic ? .hatch(P.bolus) : .solid(P.bolus), filters: []))
        }
    }

    // MARK: Log

    private var log: some View {
        Section {
            daySummary
            if let error = model.logError {
                Text(String(format: NSLocalizedString("Couldn't load this day: %1$@", comment: "Day page error when the day's history can't be read. (1: system error description)"), error))
                    .foregroundStyle(P.statusCritical)
                Button(NSLocalizedString("Retry", comment: "Button to try loading the Logbook again")) { model.loadLog() }
            } else if let log = model.log {
                let rows = rows(log)
                if rows.isEmpty {
                    Text(log.rows.isEmpty
                         ? NSLocalizedString("Nothing logged", comment: "Logbook day with no entries")
                         : NSLocalizedString("Nothing to show for this filter", comment: "Logbook day with no entries matching the selected filter"))
                        .font(LoopDesign.Typeface.footnote)
                        .foregroundStyle(P.inkMuted)
                }
                ForEach(rows) { row in
                    logRow(row, in: log.interval)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        } header: {
            filter
        }
    }

    private func rows(_ log: InsulinScreenModel.Day) -> [InsulinLogRow] {
        log.rows.filter { row in
            switch row {
            case .basal: return model.delivery.selectedFilterOption == .all
            case .event(let event): return model.delivery.selectedFilterOption.includes(event)
            }
        }
    }

    private var filter: some View {
        HStack(spacing: LoopDesign.Space.s2) {
            ForEach(InsulinDeliveryLogViewModel.FilterOptions.allCases.reversed(), id: \.self) { option in
                let selected = model.delivery.selectedFilterOption == option
                Button {
                    model.delivery.selectedFilterOption = option
                } label: {
                    Text(option == .all
                         ? NSLocalizedString("All", comment: "Logbook filter chip: show every entry")
                         : NSLocalizedString("By you", comment: "Insulin log filter: only what the person did, not what Loop did"))
                        .font(LoopDesign.Typeface.footnote.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .foregroundStyle(selected ? Color(uiColor: .systemBackground) : P.ink)
                        .background(selected ? P.ink : P.surfaceSunken, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .textCase(nil)
    }

    private var daySummary: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s2) {
            HStack {
                StepButton(systemName: "chevron.backward", label: NSLocalizedString("Previous day", comment: "Accessibility label for the day page button that steps back a day"), enabled: !model.isFirstDay) { model.step(days: -1) }
                Spacer(minLength: 0)
                Text(dayTitle)
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(P.ink)
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
                StepButton(systemName: "chevron.forward", label: NSLocalizedString("Next day", comment: "Accessibility label for the day page button that steps forward a day"), enabled: !model.isToday) { model.step(days: 1) }
            }
            .padding(.horizontal, -LoopDesign.Space.s2)
            if let split = model.log?.split, split.total > 0 {
                AdaptiveRow {
                    Text(LoopFormat.totalUnits(split.total))
                        .font(LoopDesign.Typeface.statValueSmall)
                        .foregroundStyle(P.ink)
                    if let usual {
                        Text(usual)
                            .font(LoopDesign.Typeface.footnote.monospacedDigit())
                            .foregroundStyle(P.inkMuted)
                    }
                }
                .accessibilityElement(children: .combine)
                InsulinSplitLine(split: split, partial: model.isToday)
            }
            if let unconfirmed = model.log?.split.unconfirmedBolus, unconfirmed >= 0.005 {
                Text(String(format: NSLocalizedString("Plus %1$@ asked for, not confirmed yet", comment: "Insulin screen, under the day's total: boluses the pump hasn't reported on, which the total leaves out. (1: amount of insulin, e.g. 2.00 U)"), LoopFormat.doseUnits(unconfirmed)))
                    .font(LoopDesign.Typeface.footnote.monospacedDigit())
                    .foregroundStyle(P.inkMuted)
            }
        }
        .padding(.vertical, LoopDesign.Space.s1)
    }

    private var dayTitle: String {
        let date = LoopFormat.weekdayDay(model.day)
        return model.isToday
            ? String(format: NSLocalizedString("Today · %1$@", comment: "Logbook day header for today. (1: weekday and date, e.g. Sun 25 Oct)"), date)
            : date
    }

    private var usual: String? {
        guard model.isToday, let typical = delivery?.typicalInsulinDelivered else { return nil }
        return String(format: NSLocalizedString("Usually %1$@ by %2$@", comment: "Trends: the median insulin delivered by this time of day over the last 14 days. (1: units, 2: time of day)"),
                      LoopFormat.totalUnits(typical.quantity.doubleValue(for: .internationalUnit)), LoopFormat.time(typical.date))
    }

    // MARK: Rows

    private static let automaticIcon = "arrow.triangle.2.circlepath"
    private static let ownIcon = "syringe.fill"

    @ViewBuilder
    private func logRow(_ row: InsulinLogRow, in interval: DateInterval) -> some View {
        switch row {
        case .event(let event):
            if let dose = event.dose {
                NavigationLink { details(dose, event: event) } label: { LogEntryRow(entry: entry(for: event)) }
            } else {
                LogEntryRow(entry: entry(for: event))
            }
        case .basal(let doses):
            if doses.count == 1 {
                NavigationLink { details(doses[0]) } label: { LogEntryRow(entry: entry(forBasal: doses, in: interval)) }
            } else {
                NavigationLink {
                    List(doses, id: \.self) { dose in
                        NavigationLink { details(dose) } label: { LogEntryRow(entry: entry(forBasal: [dose], in: interval)) }
                    }
                    .navigationTitle(NSLocalizedString("Basal", comment: "Chart callout label for the basal rate at the touched time"))
                    .navigationBarTitleDisplayMode(.inline)
                } label: {
                    LogEntryRow(entry: entry(forBasal: doses, in: interval))
                }
            }
        }
    }

    private func details(_ dose: DoseEntry, event: InsulinDeliveryLogEvent? = nil) -> DoseDetailsScreen {
        DoseDetailsScreen(dose: dose, event: event, stillActive: dose.type == .bolus ? model.stillActive(dose) : nil,
                          showRecord: actions.showRecord, delete: model.delete)
    }

    private func entry(forBasal doses: [DoseEntry], in interval: DateInterval) -> LogEntry {
        let start = max(doses.last?.startDate ?? interval.start, interval.start)
        let end = min(doses.first?.endDate ?? interval.end, interval.end, now.now)
        let units = doses.reduce(0) { $0 + $1.unitsGiven(in: interval, by: now.now) }
        let rates = doses.map(\.unitsPerHour)
        let lowest = LoopFormat.number(rates.min() ?? 0, decimals: 2), highest = LoopFormat.number(rates.max() ?? 0, decimals: 2)
        let single = doses.count == 1 ? doses[0] : nil
        return LogEntry(
            id: "", date: start,
            title: NSLocalizedString("Basal", comment: "Chart callout label for the basal rate at the touched time"),
            subtitle: single.map(Self.describe) ?? (lowest == highest
                ? LoopFormat.rate(rates[0])
                : String(format: NSLocalizedString("%1$@ to %2$@ U/h", comment: "Insulin log: the lowest and highest basal rate over a stretch of time. (1: lowest rate, e.g. 0.00; 2: highest rate, e.g. 1.25)"), lowest, highest)),
            amount: LoopFormat.doseUnits(units), amountColor: P.ink,
            detail: "\(LoopFormat.time(start))–\(LoopFormat.time(max(start, end)))",
            icon: "waveform.path.ecg", iconStyle: .basal, filters: [], quiet: true)
    }

    /// "0.00 U/h, lowered by Loop"
    private static func describe(_ dose: DoseEntry) -> String {
        let rate = LoopFormat.rate(dose.unitsPerHour)
        guard let change = DoseDetailsScreen.change(dose) else { return rate }
        switch change {
        case .orderedAscending: return String(format: NSLocalizedString("%1$@, lowered by Loop", comment: "Insulin log: a basal rate below the schedule. (1: rate, e.g. 0.50 U/h)"), rate)
        case .orderedDescending: return String(format: NSLocalizedString("%1$@, raised by Loop", comment: "Insulin log: a basal rate above the schedule. (1: rate, e.g. 1.60 U/h)"), rate)
        case .orderedSame: return String(format: NSLocalizedString("%1$@, as scheduled", comment: "Insulin log: a basal rate the same as the schedule. (1: rate, e.g. 1.25 U/h)"), rate)
        }
    }

    private func entry(for event: InsulinDeliveryLogEvent, title: String? = nil, subtitle: String? = nil) -> LogEntry {
        var words: (title: String, subtitle: String) = ("", "")
        var amount = ""
        var amountColor = P.ink
        var icon = "circle.dashed"
        var style = IconTile.Style.solid(P.inkMuted.opacity(0.5))

        switch event.type {
        case .pumpEvent(.bolus(let kind, _, let delivered), let dose):
            let units = delivered.doubleValue(for: .internationalUnit)
            amount = LoopFormat.doseUnits(units)
            words.title = DoseDetailsScreen.title(dose, automatic: event.isAutomaticBolus)
            if case .external = kind {
                words.subtitle = dose?.insulinType?.brandName ?? ""
                (icon, style) = ("pencil", .solid(P.bolus))
            } else if event.isAutomaticBolus {
                (icon, style) = (Self.automaticIcon, .hatch(P.bolus))
            } else {
                words.subtitle = event.recommendedUnits.map { String(format: NSLocalizedString("Loop recommended %1$@", comment: "Insulin log, under a bolus the person gave. (1: amount of insulin, e.g. 2.30 U)"), LoopFormat.doseUnits($0)) } ?? ""
                (icon, style) = (Self.ownIcon, .solid(P.bolus))
            }
            if let dose, dose.confirmedUnits == nil {
                amount = LoopFormat.doseUnits(dose.programmedUnits)
                amountColor = P.inkMuted
                words.subtitle = NSLocalizedString("Asked for, not confirmed yet", comment: "Insulin log, under a bolus whose pump hasn't reported how much went in. The amount shown is what was asked for.")
            } else if let dose, !dose.isMutable, LoopFormat.doseUnits(dose.programmedUnits) != amount {
                words.subtitle = String(format: NSLocalizedString("%1$@ of %2$@ given", comment: "Insulin log, under a bolus that was stopped early. (1: units given; 2: units asked for)"), LoopFormat.number(units, decimals: 2), LoopFormat.doseUnits(dose.programmedUnits))
            }
        case .pumpEvent(.basal(_, let rate), let dose):
            words = (NSLocalizedString("Temp basal", comment: "Logbook row title: a temporary basal rate"),
                     dose.map { String(format: NSLocalizedString("Set by you, until %1$@", comment: "Insulin log, under a temporary basal rate the person set. (1: time it ends)"), LoopFormat.time($0.endDate)) } ?? "")
            amount = LoopFormat.rate(rate.doubleValue(for: .internationalUnitsPerHour))
            amountColor = P.ink
            (icon, style) = ("waveform.path.ecg", .basal)
        case .pumpEvent(.insulin(.suspended), _):
            words.title = NSLocalizedString("Insulin Suspended", comment: "The title of the cell indicating the pump is suspended")
            (icon, style) = ("pause.fill", .solid(P.statusWarning))
        case .pumpEvent(.insulin(.resumed), _):
            words.title = NSLocalizedString("Insulin Resumed", comment: "Insulin log: insulin delivery started again after a suspend")
            icon = "play.fill"
        case .automation(.on):
            words.title = NSLocalizedString("Closed loop on", comment: "Insulin log: closed loop was switched on")
        case .automation(.off):
            words.title = NSLocalizedString("Closed loop off", comment: "Insulin log: closed loop was switched off")
        case .automation(.unavailable):
            words.title = NSLocalizedString("Closed loop unavailable", comment: "Insulin log: closed loop could not run")
        case .preset(let change, _, let name):
            words = (name, change == .enabled
                     ? NSLocalizedString("Preset started", comment: "Insulin log, under a preset's name: the preset was turned on")
                     : NSLocalizedString("Preset ended", comment: "Insulin log, under a preset's name: the preset was turned off"))
            icon = "slider.horizontal.3"
        }
        if event.date > now.now {
            words.subtitle = NSLocalizedString("Logged for later", comment: "Insulin log, under a dose logged for a time that hasn't come yet")
        }
        return LogEntry(id: event.id, date: event.date, title: title ?? words.title, subtitle: subtitle ?? words.subtitle,
                        amount: amount, amountColor: amountColor, detail: LoopFormat.time(event.date),
                        icon: icon, iconStyle: style, filters: [], quiet: event.isAutomaticBolus)
    }
}

// MARK: - Chart

/// Active insulin and the boluses behind it on one scale of units. Dashed from now on, as projections are elsewhere.
struct ActiveInsulinChart: View {
    let curve: ActiveInsulinCurve
    let boluses: [BolusEvent]

    @State private var selection: Date?
    @Environment(\.colorScheme) private var scheme

    private var window: DateInterval { curve.window }
    private var values: [TimedValue] { curve.values.filter { window.contains($0.date) } }

    private var top: Double { max(1, (values.map(\.value) + boluses.map(\.units)).max() ?? 0) * 1.12 }
    private var bottom: Double { min(0, (values.map(\.value).min() ?? 0) * 1.1) }

    private var ticks: [Double] {
        let step = InsulinDailyTotalsView.niceStep(top / 3)
        // Adding zero turns a negative zero, which would be labelled "-0", into zero.
        return stride(from: (bottom / step).rounded(.up) * step, through: top, by: step).map { $0 + 0 }
    }

    /// Now and when it's gone, with whole hours wherever they leave room.
    private var times: [Date] {
        let fixed = [curve.now] + (curve.goneBy.map { [$0] } ?? [])
        let step = window.duration > .hours(9) ? 3 : 2
        let hours = stride(from: 0, through: 24, by: 1).compactMap { Calendar.current.dateInterval(of: .hour, for: window.start)?.start.addingTimeInterval(.hours(Double($0))) }
        return fixed + hours.filter { hour in
            window.contains(hour) && Calendar.current.component(.hour, from: hour) % step == 0
                && hour.timeIntervalSince(window.start) > window.duration / 20
                && fixed.allSatisfy { abs($0.timeIntervalSince(hour)) > window.duration / 7 }
        }
    }

    var body: some View {
        Chart {
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                AreaMark(x: .value("Time", value.date), yStart: .value("Base", 0), yEnd: .value("Active", value.value), series: .value("Series", "fill"))
                    .foregroundStyle(P.insulin.opacity(0.16))
                LineMark(x: .value("Time", value.date), y: .value("Active", value.value), series: .value("Series", value.date > curve.now ? "ahead" : "past"))
                    .foregroundStyle(P.insulin)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, dash: value.date > curve.now ? [5, 4] : []))
            }
            RuleMark(y: .value("Zero", 0))
                .foregroundStyle(P.inkMuted)
                .lineStyle(StrokeStyle(lineWidth: 1))
            // A card-coloured slot a point wider, as on the day charts, keeps each bolus clear of the area behind it.
            ForEach(boluses) { bolus in
                RectangleMark(x: .value("Time", bolus.date), yStart: .value("Base", 0), yEnd: .value("Bolus", bolus.units), width: .fixed(7))
                    .foregroundStyle(P.surfaceRaised)
                if bolus.automatic {
                    RectangleMark(x: .value("Time", bolus.date), yStart: .value("Base", 0), yEnd: .value("Bolus", bolus.units), width: .fixed(5))
                        .foregroundStyle(Hatch.paint(P.bolus, scheme: scheme))
                } else {
                    RectangleMark(x: .value("Time", bolus.date), yStart: .value("Base", 0), yEnd: .value("Bolus", bolus.units), width: .fixed(5))
                        .foregroundStyle(P.bolus)
                }
            }
            RuleMark(x: .value("Now", curve.now))
                .foregroundStyle(P.inkMuted)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            if let current = curve.current {
                PointMark(x: .value("Time", curve.now), y: .value("Active", current))
                    .symbolSize(90)
                    .foregroundStyle(P.insulin)
            }
            if let goneBy = curve.goneBy {
                PointMark(x: .value("Time", goneBy), y: .value("Active", 0))
                    .symbolSize(50)
                    .foregroundStyle(P.insulin)
            }
            if let selection {
                RuleMark(x: .value("Selected", selection)).foregroundStyle(P.ink.opacity(0.6))
            }
        }
        .frame(height: 200)
        .chartXScale(domain: window.start...window.end)
        .chartYScale(domain: bottom...top)
        .chartXAxis {
            AxisMarks(values: times) { value in
                // Centred on its time; the axis would otherwise start the label there.
                AxisValueLabel(horizontalSpacing: -24) {
                    if let date = value.as(Date.self) {
                        Text(date == curve.now ? NSLocalizedString("now", comment: "Prediction chart x-axis label marking the current time") : LoopFormat.time(date))
                            .foregroundStyle(date == curve.goneBy ? P.ink : P.inkMuted)
                            .fontWeight(date == curve.goneBy ? .bold : .medium)
                            .frame(width: 48)
                    }
                }
                .font(LoopDesign.Typeface.caption)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                AxisGridLine().foregroundStyle(P.grid)
                AxisValueLabel {
                    if let units = value.as(Double.self) { Text(units.formatted(.number.precision(.fractionLength(0...1)))) }
                }
                .font(LoopDesign.Typeface.caption)
                .foregroundStyle(P.ink)
            }
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            ScrubOverlay(proxy: proxy, selection: $selection, clampTo: window)
        }
        .overlay(alignment: .top) {
            if let selection {
                ScrubCallout(rows: scrubRows(at: selection)).allowsHitTesting(false)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        // The amount and the sentence over the chart already say what it shows.
        .accessibilityHidden(true)
    }

    private func scrubRows(at date: Date) -> [ScrubCallout.Row] {
        var rows: [ScrubCallout.Row] = [.init(label: nil, value: LoopFormat.time(date), color: P.ink)]
        if let value = nearest(values.map { ($0.date, $0.value) }, to: date, within: 10 * 60) {
            rows.append(.init(label: NSLocalizedString("IOB", comment: "Abbreviation for insulin on board (active insulin)"), value: LoopFormat.doseUnits(value), color: P.ink))
        }
        if let bolus = boluses.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }), abs(bolus.date.timeIntervalSince(date)) < 5 * 60 {
            rows.append(.init(label: bolus.automatic
                              ? NSLocalizedString("Automatic bolus", comment: "Chart callout label for a bolus Loop delivered automatically near the touched time")
                              : NSLocalizedString("Bolus", comment: "Chart callout label for a bolus near the touched time"),
                              value: LoopFormat.doseUnits(bolus.units), color: P.ink))
        }
        return rows
    }
}

// MARK: - Dose details

/// What one dose was, who gave it, and how much of it is left.
struct DoseDetailsScreen: View {
    let dose: DoseEntry
    /// The log's own record of the dose, which knows what Loop recommended.
    let event: InsulinDeliveryLogEvent?
    /// Units of a bolus still working. Nil for basal, which Loop only counts against the schedule.
    let stillActive: Double?
    let showRecord: (DoseEntry) -> Void
    let delete: (DoseEntry) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var deleteError: String?

    private var deletion: DoseDeletion { DoseDeletion(dose: dose) }
    private var isBasal: Bool { dose.type == .basal || dose.type == .tempBasal }
    private var isSuspend: Bool { dose.type == .suspend || dose.type == .resume }
    /// Nil for a bolus the pump hasn't confirmed.
    private var given: Double? {
        dose.type == .bolus ? dose.confirmedUnits : dose.unitsGiven(in: DateInterval(start: .distantPast, end: .distantFuture), by: Date())
    }

    /// Loop's rate against the schedule, or nil when Loop didn't set it or the schedule isn't recorded.
    static func change(_ dose: DoseEntry) -> ComparisonResult? {
        if dose.type == .basal { return .orderedSame }
        guard dose.type == .tempBasal, dose.automatic == true, let scheduled = dose.scheduledBasalRate?.doubleValue(for: .internationalUnitsPerHour) else { return nil }
        let difference = dose.unitsPerHour - scheduled
        return abs(difference) < 0.005 ? .orderedSame : difference < 0 ? .orderedAscending : .orderedDescending
    }

    static func title(_ dose: DoseEntry?, automatic: Bool) -> String {
        if dose?.manuallyEntered == true { return NSLocalizedString("Logged dose", comment: "Insulin taken outside Loop, such as with a pen, that the person logged") }
        return automatic
            ? NSLocalizedString("Automatic bolus", comment: "Logbook row title: a bolus Loop delivered automatically")
            : NSLocalizedString("Bolus", comment: "Logbook row title: a bolus")
    }

    private var title: String {
        switch dose.type {
        case .bolus: return Self.title(dose, automatic: dose.automatic == true)
        case .basal: return NSLocalizedString("Scheduled basal", comment: "Insulin screen row while basal follows the person's schedule")
        case .tempBasal: return NSLocalizedString("Temp basal", comment: "Logbook row title: a temporary basal rate")
        case .suspend, .resume: return NSLocalizedString("Insulin Suspended", comment: "The title of the cell indicating the pump is suspended")
        }
    }

    /// Who gave it, in a sentence.
    private var source: String {
        if dose.manuallyEntered {
            return NSLocalizedString("You logged this. Your pump didn't give it.", comment: "Dose details: who gave a dose that was logged by hand")
        }
        if dose.wasProgrammedByPumpUI {
            return NSLocalizedString("You set this on your pump.", comment: "Dose details: who gave a dose programmed on the pump itself")
        }
        switch (dose.type, dose.automatic) {
        case (.basal, _): return NSLocalizedString("Your pump gave this from your basal schedule.", comment: "Dose details: where scheduled basal came from")
        case (.bolus, true?): return NSLocalizedString("Loop gave this by itself.", comment: "Dose details: who gave an automatic bolus")
        case (.bolus, false?): return NSLocalizedString("You gave this.", comment: "Dose details: who gave a manual bolus")
        case (_, true?): return NSLocalizedString("Loop set this by itself.", comment: "Dose details: who set a temporary basal rate or suspended insulin")
        case (_, false?): return NSLocalizedString("You set this.", comment: "Dose details: who set a temporary basal rate or suspended insulin")
        case (_, nil): return NSLocalizedString("Your pump didn't say who set this.", comment: "Dose details: the record doesn't say whether Loop or the person gave the dose")
        }
    }

    var body: some View {
        List {
            Section { summary }
            Section { facts } footer: {
                if dose.isMutable, deletion.isAllowedOnceFinished {
                    Text(NSLocalizedString("You can delete this once it has finished.", comment: "Under the details of a dose that is still running, which can't be deleted"))
                }
            }
            Section {
                Button { showRecord(dose) } label: {
                    LabeledContent {
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(P.inkMuted)
                    } label: {
                        Text(NSLocalizedString("Technical details", comment: "Dose details row that shows everything Loop recorded about the dose, for a bug report"))
                            .foregroundStyle(P.ink)
                    }
                }
            }
            if deletion.isAllowed {
                Section {
                    Button(deletion.buttonTitle) { confirmingDelete = true }
                        .buttonStyle(.loopAction(.destructive))
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .confirmationDialog(Text(deletion.confirmationTitle), isPresented: $confirmingDelete, titleVisibility: .visible) {
                            Button(NSLocalizedString("Delete", comment: "Swipe action to delete a Logbook entry"), role: .destructive) {
                                Task {
                                    do {
                                        try await delete(dose)
                                        dismiss()
                                    } catch {
                                        deleteError = error.localizedDescription
                                    }
                                }
                            }
                            Button(NSLocalizedString("Cancel", comment: "Button label for cancel"), role: .cancel) {}
                        } message: {
                            if let message = deletion.confirmationMessage { Text(message) }
                        }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(LoopDesign.Space.s4)
        .contentMargins(.top, LoopDesign.Space.s2, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(P.surface)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .alert(NSLocalizedString("Couldn't delete", comment: "Alert title when deleting a Logbook entry fails"), isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button(NSLocalizedString("OK", comment: "Button to dismiss the Logbook delete error alert"), role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: LoopDesign.Space.s3) {
            VStack(alignment: .leading, spacing: 2) {
                if !isSuspend {
                    Text(LoopFormat.doseUnits(given ?? dose.programmedUnits))
                        .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                        .foregroundStyle(isBasal ? P.ink : given == nil ? P.inkMuted : P.ink)
                }
                if given == nil {
                    Text(NSLocalizedString("This is what was asked for. Your pump hasn't confirmed how much went in.", comment: "Dose details, under the amount of a bolus the pump hasn't reported on"))
                        .font(LoopDesign.Typeface.subhead.weight(.semibold))
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(source)
                    .font(LoopDesign.Typeface.subhead)
                    .foregroundStyle(P.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let stillActive, let given, given > 0 {
                VStack(alignment: .leading, spacing: LoopDesign.Space.s1) {
                    GeometryReader { geometry in
                        Capsule().fill(P.surfaceSunken)
                            .overlay(alignment: .leading) {
                                Capsule().fill(P.insulin).frame(width: geometry.size.width * min(max(stillActive / given, 0), 1))
                            }
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                    Text(stillActive < 0.005
                         ? NSLocalizedString("None of it is still working", comment: "Dose details: all of a bolus has been used up")
                         : String(format: NSLocalizedString("%1$@ still working", comment: "Dose details: how much of a bolus is still active. (1: amount of insulin, e.g. 0.14 U)"), LoopFormat.doseUnits(stillActive)))
                        .font(LoopDesign.Typeface.footnote.monospacedDigit())
                        .foregroundStyle(P.inkMuted)
                }
            }
        }
        .padding(.vertical, LoopDesign.Space.s1)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var facts: some View {
        fact(NSLocalizedString("When", comment: "Dose details row: the day and time of the dose"), when)
        if dose.isMutable {
            fact(NSLocalizedString("Status", comment: "Dose details row: whether the dose has finished"),
                 dose.endDate > Date()
                 ? NSLocalizedString("Still running", comment: "Dose details: the dose is still being given")
                 : NSLocalizedString("Waiting for the pump to confirm", comment: "Dose details: the dose should have finished but the pump hasn't reported it"))
        }
        if isBasal {
            fact(NSLocalizedString("Rate", comment: "Dose details row: basal rate"), LoopFormat.rate(dose.unitsPerHour))
            if let scheduled = dose.scheduledBasalRate?.doubleValue(for: .internationalUnitsPerHour), dose.type == .tempBasal {
                fact(NSLocalizedString("Your schedule", comment: "Dose details row: the scheduled basal rate at the time"), LoopFormat.rate(scheduled))
            }
        } else if !isSuspend {
            if !dose.manuallyEntered {
                fact(NSLocalizedString("Asked for", comment: "Dose details row: units the pump was asked to give"), LoopFormat.doseUnits(dose.programmedUnits))
            }
            if let recommended = event?.recommendedUnits {
                fact(NSLocalizedString("Loop recommended", comment: "Dose details row: units Loop recommended before the person gave the bolus"), LoopFormat.doseUnits(recommended))
            }
            if let meal = event?.meal {
                fact(NSLocalizedString("Carbs", comment: "Logbook row title: a carb entry"), meal)
            }
        }
        if !isSuspend {
            fact(dose.isMutable
                 ? NSLocalizedString("Given so far", comment: "Dose details row: units given by a dose that is still running")
                 : NSLocalizedString("Given", comment: "Dose details row: units actually given"),
                 given.map(LoopFormat.doseUnits) ?? NSLocalizedString("Not confirmed yet", comment: "Dose details: the pump hasn't reported how much of a bolus went in"))
            fact(NSLocalizedString("Insulin Type", comment: "Insulin type label"),
                 dose.insulinType?.brandName ?? NSLocalizedString("Not recorded", comment: "Dose details: the insulin type isn't known"))
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        LabeledContent {
            Text(value)
                .foregroundStyle(P.ink)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        } label: {
            Text(label).foregroundStyle(P.inkMuted)
        }
        .accessibilityElement(children: .combine)
    }

    /// "Fri 1 Jan, 09:05", or "Fri 1 Jan, 09:05–09:35" once it has run for a minute or more.
    private var when: String {
        let day = LoopFormat.weekdayDay(dose.startDate), start = LoopFormat.time(dose.startDate)
        guard !dose.isMutable, dose.duration >= 60 else {
            return String(format: NSLocalizedString("%1$@, %2$@", comment: "Dose details: the day and time of a dose. (1: weekday and date; 2: time or times)"), day, start)
        }
        return String(format: NSLocalizedString("%1$@, %2$@", comment: "Dose details: the day and time of a dose. (1: weekday and date; 2: time or times)"), day, "\(start)–\(LoopFormat.time(dose.endDate))")
    }
}

extension LoopDataManager {
    /// Insulin on board across `interval`, from the doses and basal history Loop keeps, as `iobValues` is for the display window.
    func insulinOnBoardTimeline(in interval: DateInterval) async throws -> [InsulinValue] {
        let dosesStart = interval.start.addingTimeInterval(-InsulinMath.defaultInsulinActivityDuration)
        let doses = try await doseStore.getNormalizedDoseEntries(start: dosesStart, end: interval.end)
            .map { $0.simpleDose(with: insulinModel(for: $0.insulinType)) }
        let basalStart = min(dosesStart, doses.map(\.startDate).min() ?? dosesStart)
        let basal = try await settingsProvider.getBasalHistory(startDate: basalStart, endDate: interval.end)
        let overrides = temporaryPresetsManager.presetHistory.getOverrideHistory(startDate: basalStart, endDate: interval.end)
        return doses.annotated(with: overrides.applyBasal(over: basal).algorithmSchedule())
            .insulinOnBoardTimeline(from: interval.start, to: interval.end)
            .map(\.loopKit)
    }
}
