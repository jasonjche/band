#if os(iOS)
import Foundation
import ActivityKit
import UIKit

/// Starts, updates, and ends the Lock Screen + Dynamic Island Live Activity for an ongoing workout.
///
/// Content-driven and battery-conscious: the elapsed clock ticks natively in SpringBoard from
/// `timerStart` via `Text(timerInterval:)`, so this controller NEVER pushes once a second.
/// State transitions (start, pause, resume, end) push immediately; routine metric updates (HR,
/// strain, GPS distance/pace) are deduplicated and throttled through `WorkoutLiveActivityPushPolicy`.
@MainActor
final class WorkoutLiveActivityController {
    private var activity: Activity<WorkoutActivityAttributes>?
    private var lastPushedState: WorkoutActivityAttributes.ContentState?
    private var lastPushAt: Date = .distantPast
    private let authInfo = ActivityAuthorizationInfo()
    private var isStarting = false
    private let log: (String) -> Void

    /// Generous stale window because the elapsed clock ticks client-side even with no pushes.
    private static let staleAfter: TimeInterval = 15 * 60

    init(log: @escaping (String) -> Void = { _ in }) {
        self.log = log
    }

    /// Update or start the Lock Screen Live Activity for an ongoing workout.
    /// Pass `force: true` for start, pause, resume, or foreground re-sync.
    func update(
        startTs: Int,
        state: WorkoutActivityAttributes.ContentState,
        force: Bool = false
    ) {
        guard authInfo.areActivitiesEnabled else { return }

        if let current = activity, !Self.isShowing(current) {
            activity = nil
            lastPushedState = nil
        }

        // Re-adopt a surviving Live Activity across app relaunch so we update or end it cleanly.
        if activity == nil {
            let listed = Activity<WorkoutActivityAttributes>.activities
            if let match = listed.first(where: { Self.isShowing($0) && $0.attributes.startTs == startTs }) {
                activity = match
            } else if let anyShowing = listed.first(where: Self.isShowing) {
                activity = anyShowing
            }
            for stale in listed where stale.id != activity?.id {
                Task { await stale.end(nil, dismissalPolicy: .immediate) }
            }
        }

        let now = Date()
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(Self.staleAfter))

        if let activity {
            let appActive = UIApplication.shared.applicationState == .active
            let pauseChanged = lastPushedState?.isPaused != state.isPaused
            let sportChanged = lastPushedState?.sport != state.sport
            let contentChanged = lastPushedState != state
            let due = WorkoutLiveActivityPushPolicy.shouldPush(
                contentChanged: contentChanged,
                urgent: force || pauseChanged || sportChanged,
                sinceLastPush: now.timeIntervalSince(lastPushAt),
                appActive: appActive
            )
            guard due else { return }
            lastPushedState = state
            lastPushAt = now
            Task { await activity.update(content) }
            return
        }

        // ActivityKit only allows starting a new Live Activity while the app is foregrounded.
        // If the session was restored in the background, `appBecameActive` calls back in foreground.
        guard UIApplication.shared.applicationState == .active else { return }
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        do {
            activity = try Activity.request(
                attributes: WorkoutActivityAttributes(startTs: startTs),
                content: content,
                pushType: nil
            )
            lastPushedState = state
            lastPushAt = now
            log("Workout Live Activity: started (\(state.sport))")
        } catch {
            activity = nil
            log("Workout Live Activity: request refused — \(error.localizedDescription)")
        }
    }

    /// End every active Workout Live Activity immediately (called on Save or Discard).
    func end() {
        lastPushedState = nil
        lastPushAt = .distantPast
        activity = nil
        Task {
            for act in Activity<WorkoutActivityAttributes>.activities {
                await act.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private static func isShowing(_ activity: Activity<WorkoutActivityAttributes>) -> Bool {
        switch activity.activityState {
        case .active, .stale: return true
        default: return false
        }
    }
}
#endif
