//
//  LoanControl.swift
//  LoopCore
//
//  Who controls the pod: the decisions of Documentation/SportMode/Control.md, section 5, as one function. Both apps
//  describe the situation at each decision point, call `decide`, and carry out what it returns; the
//  mechanisms (take back, stand aside, query, hand back) decide nothing. One case per row, in the
//  document's order; each case's comment is the row's reason. A different ruling for a row is a change
//  to its case and to its test in LoanControlTests.
//
//  The document's physical-configuration columns (where a device is, whether it is alive) are not
//  inputs: no device can know them. The inputs are the control state and what the acting device can
//  see; the physical columns become the tests' scenarios.
//

import Foundation

public enum LoanControl {

    // MARK: - Inputs

    public enum Device: Equatable {
        case phone, watch
    }

    /// The phone's part in control, as it knows it.
    public enum PhoneRole: Equatable {
        /// The resting state: it holds the pod and loops.
        case holdsPod
        /// It lent the pod to the watch (a grant, or a loan it adopted).
        case lending
        /// It stands aside for a loan the watch started without it.
        case standingAside
        /// Mid-transfer (a grant out, a hand-back being written, a take-back reaching for the pod):
        /// transfers decide for themselves.
        case transferring

        /// The phone means to be without the pod, so its pod driver lets go of the pod: only lending or
        /// standing aside. Holding the pod it keeps it, and a transfer moves the pod driver itself, so a
        /// read that ends late cannot undo a take-back.
        public var isWithoutThePod: Bool { self == .lending || self == .standingAside }
    }

    /// How the loan the watch claims relates to the phone's own record.
    public enum ClaimedLoan: Equatable {
        /// One the phone has ended.
        case closed
        /// The phone's live loan.
        case current
        /// One newer than any the phone knows: started on the watch without it.
        case newer
    }

    /// The watch saying it holds the pod: a status report, or records.
    public struct Claim: Equatable {
        public var loan: ClaimedLoan
        /// When the loan started, or the latest it could have: a report says it; records bound it by
        /// their first record or their send time. A bound before the takeover is as sure as the time.
        public var startedAt: Date?
        /// Whether the watch read the pod within its last cycle; nil when not said.
        public var podReachable: Bool?
        /// The phone already refused this loan as a revived claim.
        public var refusedBefore: Bool

        public init(loan: ClaimedLoan, startedAt: Date? = nil, podReachable: Bool? = nil, refusedBefore: Bool = false) {
            self.loan = loan
            self.startedAt = startedAt
            self.podReachable = podReachable
            self.refusedBefore = refusedBefore
        }
    }

    /// What just happened, as the acting device sees it.
    public enum Trigger: Equatable {
        // The watch's taps and events
        case startTapped
        case endTapped
        /// The watch app is back from being off (dead, or relaunched) with a loan saved.
        case backFromOff
        /// A message from the phone while no loan runs: the watch hears the phone, which loops (state 1).
        case phoneHeardWithNoLoan
        /// The watch's pump no longer has a pod: the looper deactivated the faulted one there.
        case podDeactivated

        // The phone's observations and taps
        /// A pod reading: whether it shows a difference from the phone's records beyond the band.
        case podReading(differenceBeyondBand: Bool)
        /// No report from the watch for longer than a cycle.
        case watchReportOverdue
        /// No report from the watch for `watchSilenceWarning`.
        case watchSilentLong
        case watchClaims(Claim)
        case takeBackTapped

        // Either device
        /// The pod driver found, on reaching the pod, that another controller has used it since this
        /// device last did, and stopped: it sends the pod nothing until this device takes control again.
        case otherControllerSeen
    }

    public struct Situation: Equatable {
        public var device: Device
        public var trigger: Trigger
        /// The phone's role; ignored on the watch.
        public var phoneRole: PhoneRole
        /// When the phone last took control on silence.
        public var tookOverOnSilenceAt: Date?
        /// The phone sees the sensor, so it is near the body (and the pod).
        public var sensorFresh: Bool
        /// The phone left an offline-start copy with the watch, so the watch could have started without it.
        public var offlineCopyOut: Bool
        /// The watch holds an offline-start copy.
        public var watchHasStoredCopy: Bool
        /// The watch reads the CGM itself (the phone's Read on Apple Watch setting).
        public var watchReadsCGM: Bool
        /// That CGM reports a valid sensor session: false until the watch is set up with the sensor. True
        /// when the watch does not read the CGM itself.
        public var watchHasSensorSession: Bool

        public init(device: Device, trigger: Trigger, phoneRole: PhoneRole = .holdsPod, tookOverOnSilenceAt: Date? = nil,
                    sensorFresh: Bool = true, offlineCopyOut: Bool = false, watchHasStoredCopy: Bool = false,
                    watchReadsCGM: Bool = true, watchHasSensorSession: Bool = true) {
            self.device = device
            self.trigger = trigger
            self.phoneRole = phoneRole
            self.tookOverOnSilenceAt = tookOverOnSilenceAt
            self.sensorFresh = sensorFresh
            self.offlineCopyOut = offlineCopyOut
            self.watchHasStoredCopy = watchHasStoredCopy
            self.watchReadsCGM = watchReadsCGM
            self.watchHasSensorSession = watchHasSensorSession
        }
    }

    // MARK: - Outputs

    /// How long a query waits for its answer before silence counts.
    public enum Wait: Equatable {
        /// The looper waits on screen (Start, End): the watch app is in front and its live path usually
        /// works; a late answer costs a second tap.
        case onScreen
        /// In the background a question and its answer may each travel queued; the slowest one-way
        /// delivery seen was 15 s and a round trip took 15.5 s. A late answer here moves control wrongly,
        /// so the wait covers twice the slowest delivery.
        case inBackground
        /// A Start waits for the phone to say it has the request. With the phone in Bluetooth reach that
        /// took 0.1 to 2.9 s over 11 Starts (2026-11-11). With the phone reachable only over Wi-Fi it took
        /// 2.7, 4.9 and 8.0 s over three Starts (2026-11-28), and at 6 s the slowest was read as silence.
        /// The wait covers the slowest seen. The phone ignores a request older than this (`requestTTL`).
        case startRequest
        /// The phone has said it has the Start request. What remains is the phone's own
        /// work (building the grant) and the grant's delivery: 3 to 10 s over 16 Starts (2026-11-11,
        /// when the phone also read the pod first; it no longer does); the wait is twice the slowest.
        case requestReceived

        public var seconds: TimeInterval {
            switch self {
            case .onScreen: return 10
            case .inBackground: return 30
            case .startRequest: return 10
            case .requestReceived: return 20
            }
        }
    }

    /// What the looper is told.
    public enum Tell: Equatable {
        case watchNotResponding
        /// The watch has not reported and did not answer, or cannot reach the pod; the phone could loop.
        case watchMayNotBeLooping
        case phoneAwayCannotHandBack
        case noResponseFromPhone
        /// No answer, and the watch has no CGM reading of its own to dose from.
        case noResponseFromPhoneAndNoCGM
        case notHearingFromPhone
        /// The pod is deactivated, and the phone ends Sport Mode when it hears.
        case podDeactivatedPhoneAway
        /// The pod shows the watch ran it, and the watch does not answer: Sport Mode probably runs there.
        case watchProbablyLooping
        /// The pod shows the phone ran it, and the phone does not answer: probably a take-back whose stop
        /// has not arrived.
        case phoneMayHaveTakenPod
        /// The watch's CGM has no valid sensor session yet; its note says what is missing.
        case sensorNotReady
    }

    public enum Prompt: Equatable {
        case startWithoutPhone
    }

    public indirect enum Decision: Equatable {
        case nothing
        /// Ask the other device whether it holds the pod. An answer that says it does is acted on where
        /// it lands; silence, or "I hold it but cannot reach it", leads to `onSilence` (`afterQuery`), and
        /// so does "I hold nothing" unless `onHoldsNothing` says otherwise.
        case query(Wait, onSilence: Decision, onHoldsNothing: Decision? = nil)
        /// Phone: it already holds the pod and keeps it, taking control again if its driver stopped;
        /// remember the takeover. Only where nobody else is looping: no other device's sessions (row 5),
        /// or the watch says it holds nothing (row 28).
        case keepPodOnSilence
        /// Phone: take the pod back from a watch that says it holds nothing; remember the takeover; tell.
        case takeOnHoldsNothing(Tell)
        /// Phone: take the pod back because the looper tapped.
        case takeOnTap
        /// Phone: stand aside for the watch's loan.
        case standAside
        /// Phone: stand aside for a loan only the pod shows, and tell: the watch has not answered.
        case standAsideUnheard(Tell)
        /// Phone: send the stop for the claimed loan.
        case sendStop
        /// Phone: the watch is still there; renew its hold.
        case renewHold
        /// Watch: carry on with what it was last told.
        case carryOn
        /// Watch: refuse the looper's tap and say why.
        case refuse(Tell)
        case prompt(Prompt)
        case tell(Tell)
        /// Watch: tell the looper if nothing more is heard within `after`; each new word pushes it out.
        /// Pre-scheduled, so it fires even if the watch app is not running.
        case tellIfSilent(Tell, after: TimeInterval)
    }

    /// What came back to a query.
    public enum Answer: Equatable {
        case silence
        case holdsPodButCannotReach
        /// The other device says it does not hold the pod (a watch that let it go, or never had it).
        case holdsNothing
        /// Anything else: the other device is there, and its message is acted on where it lands.
        case answered
    }

    /// The one rule for answers. Silence, and "I hold it but cannot reach it" (rows 14, 20), lead to
    /// `onSilence`, which never moves the pod (rule 4). "I hold nothing" leads to `onHoldsNothing` where
    /// given (a watch that let the pod go after a hand-back whose final offer went unacknowledged,
    /// transfer H: without it the phone would leave the pod with nobody), else to `onSilence`.
    public static func afterQuery(_ answer: Answer, onSilence: Decision, onHoldsNothing: Decision? = nil) -> Decision {
        switch answer {
        case .silence, .holdsPodButCannotReach: return onSilence
        case .holdsNothing: return onHoldsNothing ?? onSilence
        case .answered: return .nothing
        }
    }

    /// The watch's report is overdue after this long without one: one loop cycle and a margin.
    public static let watchReportOverdue: TimeInterval = 6 * 60

    /// The looper is told of a silent watch after this long. A watch that misses a reading or two is
    /// usually back at the next.
    public static let watchSilenceWarning: TimeInterval = 20 * 60

    /// How long a takeover has to reach the pod, for a grant and for an offline start alike. Every
    /// takeover seen reached the pod within 25 s, most within 4; a pod not reached in a minute was
    /// not reached in five either, and the looper waited that long to be told.
    public static let takeoverLease: TimeInterval = 60

    /// With no loan running, the watch warns when it has heard nothing from the phone for this long:
    /// after the phone's own pre-scheduled Loop Failure (20 min), which reaches the wrist when the phone is
    /// near or by a cellular watch's relay (seen 10-18), so the watch's is the backup for a dead phone or
    /// a watch with no route to it.
    public static let notHearingFromPhoneWarning: TimeInterval = 25 * 60

    // MARK: - The decisions, row by row

    public static func decide(_ s: Situation) -> Decision {
        switch (s.device, s.trigger) {

        // Rows 1 and 2 · Start tapped on the watch. The request is the query. The phone answers with a
        // grant (a transfer, decided there). With no answer, the phone is away or dead; starting from the
        // stored copy is entering Sport Mode, which needs the looper's tap, so it is offered, as the
        // nearest thing to the refused Start. The watch doses from its own CGM reading, so without one
        // there is nothing to offer.
        //
        // A watch set to read the CGM itself that has never authenticated with the current sensor does
        // not ask: it would take the pod with nothing of its own to loop on, and nothing tells the looper
        // for 20 minutes. First contact needs the looper anyway (the code on the phone, or the app on
        // screen across one reading), so the Start is refused with what to do, before the pod moves.
        // "Has authenticated with this sensor", not "has a recent reading": a known sensor reconnects
        // in the background, and a gap in readings is the 20-minute warning's business.
        case (.watch, .startTapped):
            guard s.watchHasSensorSession else { return .refuse(.sensorNotReady) }
            guard s.watchReadsCGM else { return .query(.startRequest, onSilence: .tell(.noResponseFromPhoneAndNoCGM)) }
            return .query(.startRequest, onSilence: s.watchHasStoredCopy ? .prompt(.startWithoutPhone) : .tell(.noResponseFromPhone))

        // Row 3 · The phone is dead or away and no loan runs. Deliberate exception: looping is safer,
        // but taking the pod would enter Sport Mode without a tap, and the watch cannot tell a dead phone
        // from one left at home. Nothing is taken; the looper is told. This state is easy to enter and
        // rarely chosen (a forgotten phone), so the watch warns once when the phone has been silent for
        // 25 minutes, and Start is one tap away. Each word from the phone pushes the warning out. The phone
        // talks with its loop cycles, so a phone that stops looping also goes quiet; its own Loop Failure
        // at 20 minutes comes first, and the watch's is the backup for a dead phone.
        case (.watch, .phoneHeardWithNoLoan):
            return .tellIfSilent(.notHearingFromPhone, after: notHearingFromPhoneWarning)

        // Row 4 · A clean reading: the resting state carries on.
        // Row 5 · A reading shows insulin the phone's records cannot explain. The insulin is booked
        // regardless (rule 1, in the ledger). A watch that ran the pod would have moved its session count,
        // and the pod driver stops at that before any reading (row 28): every copy this phone hands out
        // marks the pod shared. So no other device's sessions are behind this insulin, nobody else is
        // looping, and keeping the pod on silence is a known fact, not a guess. The watch is still asked:
        // a loan it claims makes the phone stand aside (row 17).
        case (.phone, .podReading(let beyondBand)):
            guard beyondBand, s.phoneRole == .holdsPod, s.offlineCopyOut else { return .nothing }
            return .query(.inBackground, onSilence: .keepPodOnSilence)

        // Rows 6, 12, 16, 17 and 19 · The watch says it holds the pod.
        case (.phone, .watchClaims(let claim)):
            switch claim.loan {
            // Row 6, and row 12 from the phone's side · A loan the phone has ended: the watch missed the
            // stop, so it gets it again.
            case .closed:
                return s.phoneRole == .holdsPod ? .sendStop : .nothing
            // Row 16 · The watch reporting on the live loan is still there, unless it says it cannot
            // reach the pod (row 14), which is not renewed.
            case .current:
                return s.phoneRole == .lending && claim.podReachable != false ? .renewHold : .nothing
            case .newer:
                guard s.phoneRole == .holdsPod else { return .nothing }
                // Row 19 · A watch back from off claiming a loan started before this phone took over on
                // silence. A watch's word normally makes the phone stand aside, because a watch that says
                // it holds a loan is usually looping it. But this watch was out of the conversation: the
                // phone queried, heard nothing, and has looped since. Standing aside would move control,
                // silently, to a device the looper stopped using. The takeover stands; a loan started
                // after it is a fresh Start, honoured below.
                if claim.refusedBefore || startedBefore(claim.startedAt, s.tookOverOnSilenceAt) {
                    return .sendStop
                }
                // Row 17 · A watch that started without the phone and is alive: the looper's latest
                // decision was that Start; the phone's return is not a decision.
                return s.offlineCopyOut ? .standAside : .nothing
            }

        // Rows 7, 8 and 21 · End tapped on the watch. The hand-back offer is the query. With the phone
        // there, the hand-back goes ahead (a transfer). With no answer the End is refused: it names an
        // action that needs the phone, and what the looper meant may be "stop dosing", which can be done,
        // so the refusal says how.
        case (.watch, .endTapped):
            return .query(.onScreen, onSilence: .refuse(.phoneAwayCannotHandBack))

        // Row 9 · Take Back tapped on the phone: the looper's latest decision; no query needed.
        case (.phone, .takeBackTapped):
            return .takeOnTap

        // Rows 10 and 14 · No report from the watch for longer than a cycle, with the phone beside the
        // body. Silence (or "cannot reach the pod") does not prove the watch is not looping: a watch that
        // missed its readings sleeps, and watchOS may not wake it for the question. So the phone tells the
        // looper, once the silence has lasted `watchSilenceWarning`, and leaves the choice to a tap. A
        // watch that holds nothing has let the pod go: nobody loops it, so the phone takes it, at the
        // first question.
        // Rows 11 and 15 · The phone does not see the sensor: the body is elsewhere, nothing to act on.
        case (.phone, .watchReportOverdue), (.phone, .watchSilentLong):
            guard s.sensorFresh, s.phoneRole == .lending || s.phoneRole == .standingAside else { return .nothing }
            return .query(.inBackground, onSilence: s.trigger == .watchSilentLong ? .tell(.watchMayNotBeLooping) : .nothing,
                          onHoldsNothing: .takeOnHoldsNothing(.watchNotResponding))

        // Rows 12, 13 and 19 · The watch back from off. It cannot know what was decided while it was out,
        // so it asks before touching the pod. A phone that holds the pod answers with the stop, acted on
        // where it lands. With no answer it is the only device there and carries on.
        // Rows 28 and 29 · The pod driver found another controller using the pod and stopped. The
        // driver only sees it; who should hold the pod is decided here. Silence never moves the pod
        // (rule 4): the stop shows another device ran the pod, and a silent device may still be looping.
        // The phone holding the pod asks the watch (a loan started without it): an answer makes it stand
        // aside; silence, or "I hold it but cannot reach it", makes it stand aside too, staying off the
        // pod, and tell the looper, whose tap takes the pod back (rows 18, 20). A watch holding a loan
        // asks the phone (a take-back whose stop it missed): the stop makes it stand aside; silence leaves
        // it stopped, and it tells the looper and asks again. A watch that says it holds nothing is not
        // looping: the phone takes control again, reads the pod and counts what it delivered.
        case (.phone, .otherControllerSeen):
            guard s.phoneRole == .holdsPod else { return .nothing }
            return .query(.inBackground, onSilence: .standAsideUnheard(.watchProbablyLooping),
                          onHoldsNothing: .keepPodOnSilence)
        case (.watch, .otherControllerSeen):
            return .query(.inBackground, onSilence: .tell(.phoneMayHaveTakenPod))

        case (.watch, .backFromOff):
            return .query(.inBackground, onSilence: .carryOn)

        // Rows 26 and 27 · The looper deactivated the faulted pod on the watch. Nothing is left to loop, so
        // Sport Mode ends: the hand-back offer is the query, as for End. With the phone there it is a
        // hand-back (transfer H); the phone's pump manager takes on the watch's report of its pump, finds
        // no pod and forgets its own. With no answer the End cannot finish, but unlike row 8 there is no
        // loop to keep: the looper is told, the loan stays open with its records, and the watch offers
        // the End again when the phone is back in reach (row 27).
        case (.watch, .podDeactivated):
            return .query(.onScreen, onSilence: .tell(.podDeactivatedPhoneAway))

        // Rows 11, 15, 22 and 23 have no acting device. Any other pairing is not a decision point.
        default:
            return .nothing
        }
    }

    /// Row 19's test: a loan started before this phone took over on silence. No start time: not refused.
    static func startedBefore(_ started: Date?, _ tookOver: Date?) -> Bool {
        guard let started, let tookOver else { return false }
        return started < tookOver
    }

    // MARK: - Nobody takes the pod while it is giving a bolus

    /// A bolus under way: from the moment it is sent until it has finished or been cancelled. A
    /// Start, an End and a Take Back are refused meanwhile (transfers G, H and T).
    public struct BolusUnderWay: Equatable {
        /// When it ends, once the pump has accepted it; nil while it is being sent or cancelled.
        public let endsAt: Date?
        public init(endsAt: Date?) { self.endsAt = endsAt }
    }

    /// An End tapped during an automatic bolus waits this long at most for it to finish, then goes ahead:
    /// an automatic bolus is small, seconds on the pod, and refusing the tap only made the looper tap again.
    /// A manual bolus, or a longer one, refuses the End as before.
    public static let endWaitsForAutomaticBolus: TimeInterval = 15

    /// Whether an End tapped now waits for this bolus instead of being refused. One still being sent has no
    /// end time yet; the wait's limit bounds it.
    public static func endWaits(for bolus: BolusUnderWay, automatic: Bool, now: Date) -> Bool {
        guard automatic else { return false }
        guard let endsAt = bolus.endsAt else { return true }
        return endsAt.timeIntervalSince(now) <= endWaitsForAutomaticBolus
    }

    /// How long after a take-back's stop the phone leaves the watch to send the records it still holds,
    /// before insulin that no record explains is booked as an estimate. The stop alone has taken 10.7 s.
    public static let takeBackWaitsForRecords: TimeInterval = 15

    /// Whether insulin no record explains may still be explained by the watch's answer to the stop. The
    /// clock says only when an estimate may be booked, never who holds the pump. With no time for the
    /// stop (the phone app has relaunched since) nothing is waited for.
    public static func mayStillHearRecords(closingRecordsIn: Bool, stoppedAt: Date?, now: Date,
                                           limit: TimeInterval = takeBackWaitsForRecords) -> Bool {
        guard !closingRecordsIn, let stoppedAt else { return false }
        return (0..<limit).contains(now.timeIntervalSince(stoppedAt))
    }

    /// An End refused because the phone did not answer within `Wait.onScreen`, whose answer then arrives
    /// within this long of the tap, goes ahead on its own: the phone was there, only slow. Twice the
    /// slowest one-way delivery seen, as `Wait.inBackground`.
    public static let lateAnswerStartsTheEnd: TimeInterval = Wait.inBackground.seconds

    /// What the looper is told when the pod driver keeps the pod at an End because a command to it is
    /// unconfirmed (it refuses `releaseControl()`). A Start is not refused for it: the phone lends anyway.
    /// `device`: the pump manager's title.
    public static func unconfirmedCommandRefusal(_ device: String?) -> String {
        String(format: LocalizedString("Try again in a minute. %@ hasn't confirmed the last command.", comment: "End refused: the pod driver keeps the pod while a command to it is unconfirmed (1: the pump manager's title)"),
               deviceName(device))
    }

    /// What the looper is told when a Start, an End or a Take Back meets a bolus under way.
    public static func bolusRefusal(_ bolus: BolusUnderWay, now: Date) -> String {
        guard let endsAt = bolus.endsAt else {
            return NSLocalizedString("A bolus is still being given. Try again when it has finished.", comment: "Start, End or Take Back refused while a bolus is being sent to the pod")
        }
        let left = max(1, endsAt.timeIntervalSince(now)).rounded(.up)
        return String(format: NSLocalizedString("A bolus is still being given. Try again in %.0f seconds.", comment: "Start, End or Take Back refused while a bolus is being given (1: seconds left)"), left)
    }
}

// MARK: - Words both devices say

extension LoanControl {
    /// The device as the looper knows it: the pump manager's own title, so these words name no device
    /// type themselves.
    public static func deviceName(_ title: String?) -> String {
        title ?? LocalizedString("pump", comment: "Sport Mode: the device's name when its pump manager gives none")
    }

    /// The Start refusal while the phone's pump has no device: the phone's answer to a Start, and the
    /// watch's note under a greyed Start before the tap. `device`: the pump manager's title.
    public static func noDeviceOnPhoneText(_ device: String?) -> String {
        String(format: LocalizedString("No %@ on the iPhone. Pair a new one there first.",
                                       comment: "Sport Mode Start refused while the phone's pump has no device (1: the pump manager's title)"),
               deviceName(device))
    }
}
