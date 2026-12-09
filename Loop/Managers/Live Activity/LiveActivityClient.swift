import ActivityKit
import LoopCore
import LoopKit
import UIKit

@available(iOS 16.2, *)
@MainActor
protocol LiveActivityClient {
    var activitiesEnabled: Bool { get }
    var canCreateActivity: Bool { get }
    func needsRecreation(settings: LiveActivitySettings) -> Bool
    func adoptExistingActivity(settings: LiveActivitySettings) async
    func endActivities() async
    func publish(_ state: GlucoseActivityAttributes.ContentState, settings: LiveActivitySettings) async throws
}

/// An ActivityKit activity's identity, lifecycle, and update operations.
@available(iOS 16.2, *)
@MainActor
protocol LiveActivityHandle {
    var id: String { get }
    var attributes: GlucoseActivityAttributes { get }
    var activityState: ActivityState { get }
    func update(_ content: ActivityContent<GlucoseActivityAttributes.ContentState>) async
    func end() async
}

/// Owns ActivityKit operations. The manager serializes calls to this client.
@available(iOS 16.2, *)
@MainActor
final class ActivityKitLiveActivityClient: LiveActivityClient {
    typealias ActivityRequest = @MainActor (
        GlucoseActivityAttributes, ActivityContent<GlucoseActivityAttributes.ContentState>
    ) throws -> LiveActivityHandle

    private var activity: LiveActivityHandle?
    private var activitySettings: LiveActivitySettings?
    private var publishedState: GlucoseActivityAttributes.ContentState?
    private var startDate = Date.now
    private let existingActivities: @MainActor () -> [LiveActivityHandle]
    private let isAppActive: @MainActor () -> Bool
    private let authorizationEnabled: @MainActor () -> Bool
    private let requestActivity: ActivityRequest

    init(
        existingActivities: (@MainActor () -> [LiveActivityHandle])? = nil,
        isAppActive: (@MainActor () -> Bool)? = nil,
        activitiesEnabled: (@MainActor () -> Bool)? = nil,
        requestActivity: ActivityRequest? = nil
    ) {
        self.existingActivities = existingActivities ?? {
            Activity<GlucoseActivityAttributes>.activities.map { ActivityKitHandle($0) }
        }
        self.isAppActive = isAppActive ?? { UIApplication.shared.applicationState == .active }
        self.authorizationEnabled = activitiesEnabled ?? { ActivityAuthorizationInfo().areActivitiesEnabled }
        self.requestActivity = requestActivity ?? { attributes, content in
            ActivityKitHandle(try Activity.request(
                attributes: attributes,
                content: content,
                pushType: .token
            ))
        }
    }

    var activitiesEnabled: Bool { authorizationEnabled() }
    var canCreateActivity: Bool { isAppActive() }

    func needsRecreation(settings: LiveActivitySettings) -> Bool {
        guard let activity else { return false }
        if activitySettings != settings { return true }
        switch activity.activityState {
        case .active:
            return Date.now.timeIntervalSince(startDate) > .hours(1)
        default:
            return true
        }
    }

    // Ending the activity after a background relaunch would leave none until Loop is opened.
    func adoptExistingActivity(settings: LiveActivitySettings) async {
        let activities = existingActivities()
        // Stale content can still be updated after a background relaunch.
        activity = activities.first { $0.activityState == .active }
            ?? activities.first { $0.activityState == .stale }
        publishedState = nil
        for other in activities where other.id != activity?.id {
            await other.end()
        }
        guard let activity else { return }
        activitySettings = activity.attributes == GlucoseActivityAttributes(settings) ? settings : nil
        startDate = .distantPast
    }

    func endActivities() async {
        for activity in existingActivities() {
            await activity.end()
        }
        activity = nil
        activitySettings = nil
        publishedState = nil
    }

    func publish(_ state: GlucoseActivityAttributes.ContentState, settings: LiveActivitySettings) async throws {
        var staleDate = Date.now.addingTimeInterval(.hours(1))
        if state.watchLooping == true {
            // PODLOAN: while the watch loops, the reading goes stale at 15 minutes, and iOS redraws it as
            // dashes then without the phone running.
            staleDate = state.date.addingTimeInterval(LoopCoreConstants.inputDataRecencyInterval)
        }
        let content = ActivityContent(state: state, staleDate: staleDate)
        if let activity {
            // Every update re-renders the widget extension.
            guard state != publishedState else { return }
            await activity.update(content)
        } else if canCreateActivity {
            activity = try requestActivity(GlucoseActivityAttributes(settings), content)
            activitySettings = settings
            startDate = .now
        } else {
            return
        }
        publishedState = state
    }
}

@available(iOS 16.2, *)
extension GlucoseActivityAttributes {
    init(_ settings: LiveActivitySettings) {
        self.init(
            mode: settings.mode,
            addPredictiveLine: settings.addPredictiveLine,
            useLimits: settings.useLimits,
            upperLimitChartMmol: settings.upperLimitChartMmol,
            lowerLimitChartMmol: settings.lowerLimitChartMmol,
            upperLimitChartMg: settings.upperLimitChartMg,
            lowerLimitChartMg: settings.lowerLimitChartMg
        )
    }
}

@available(iOS 16.2, *)
@MainActor
private final class ActivityKitHandle: LiveActivityHandle {
    private let activity: Activity<GlucoseActivityAttributes>

    init(_ activity: Activity<GlucoseActivityAttributes>) {
        self.activity = activity
    }

    var id: String { activity.id }
    var attributes: GlucoseActivityAttributes { activity.attributes }
    var activityState: ActivityState { activity.activityState }

    func update(_ content: ActivityContent<GlucoseActivityAttributes.ContentState>) async {
        await activity.update(content)
    }

    func end() async {
        await activity.end(nil, dismissalPolicy: .immediate)
    }
}
