import Foundation
#if os(iOS)
import CoreMotion
#endif

/// One-shot HISTORICAL phone step count for a finished workout window `[start, end]` (#398).
///
/// CoreMotion's `CMPedometer` retains ~7 days of step history on-device, so a manual-workout summary can
/// show the phone's own step tally for a walk WITHOUT any live motion updates or a persistent sensor
/// subscription — a single historical query at display time, reconciled against the strap's own counter.
/// iOS only (`CMPedometer` is unavailable on macOS); the macOS build gets `nil` and falls back to strap
/// steps. `nil` always means "no phone steps" (unavailable / not authorized / query failed), never a
/// fabricated zero.
enum WorkoutPedometer {
    #if os(iOS)
    private static let pedometer = CMPedometer()

    /// The phone's step count between two unix-second bounds, or `nil` when steps can't be counted, Motion
    /// access is denied/restricted, the window is empty, or the query fails. The first call on a fresh
    /// install triggers the Motion & Fitness permission prompt (see `NSMotionUsageDescription`).
    static func steps(fromSec: Int, toSec: Int) async -> Int? {
        guard fromSec < toSec, CMPedometer.isStepCountingAvailable() else { return nil }
        switch CMPedometer.authorizationStatus() {
        case .denied, .restricted: return nil
        default: break
        }
        let start = Date(timeIntervalSince1970: TimeInterval(fromSec))
        let end = Date(timeIntervalSince1970: TimeInterval(toSec))
        return await withCheckedContinuation { (cont: CheckedContinuation<Int?, Never>) in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                cont.resume(returning: data?.numberOfSteps.intValue)
            }
        }
    }

    /// Non-prompting step query for background paths (such as morning wake confirmation): returns
    /// steps only when Motion & Fitness access is already `.authorized`, never triggering a system prompt.
    static func stepsIfAuthorized(fromSec: Int, toSec: Int) async -> Int? {
        guard fromSec < toSec,
              CMPedometer.isStepCountingAvailable(),
              CMPedometer.authorizationStatus() == .authorized else { return nil }
        return await steps(fromSec: fromSec, toSec: toSec)
    }
    /// One-shot historical distance (in metres) from Apple's hardware M-coprocessor for `[fromSec, toSec]`.
    static func distanceMeters(fromSec: Int, toSec: Int) async -> Double? {
        guard fromSec < toSec, CMPedometer.isDistanceAvailable() else { return nil }
        switch CMPedometer.authorizationStatus() {
        case .denied, .restricted: return nil
        default: break
        }
        let start = Date(timeIntervalSince1970: TimeInterval(fromSec))
        let end = Date(timeIntervalSince1970: TimeInterval(toSec))
        return await withCheckedContinuation { (cont: CheckedContinuation<Double?, Never>) in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                let meters = data?.distance?.doubleValue
                cont.resume(returning: (meters ?? 0) > 0 ? meters : nil)
            }
        }
    }
    #else
    /// macOS has no pedometer — steps come from the strap counter only.
    static func steps(fromSec: Int, toSec: Int) async -> Int? { nil }
    static func stepsIfAuthorized(fromSec: Int, toSec: Int) async -> Int? { nil }
    static func distanceMeters(fromSec: Int, toSec: Int) async -> Double? { nil }
    #endif
}

/// Live hardware pedometer distance tracker for foot-based workouts when GPS ("Track Route") is OFF.
///
/// Uses Apple's always-on motion coprocessor (`CMPedometer`) — negligible battery cost (~0.1%/hr),
/// works indoors on a treadmill or outdoors with GPS disabled, and recovers distance captured while
/// the app was terminated via a historical query on `restore`.
@MainActor
final class PedometerDistanceTracker {
    private(set) var isActive = false
    private(set) var distanceM: Double = 0

    private var bankedMeters: Double = 0
    private var currentSegmentMeters: Double = 0
    private var segmentStart: Date?
    private var onUpdate: ((Double) -> Void)?

    #if os(iOS)
    private let pedometer = CMPedometer()
    #endif

    func start(from startDate: Date = Date(), onUpdate: @escaping (Double) -> Void) {
        stopImmediately()
        self.onUpdate = onUpdate
        bankedMeters = 0
        currentSegmentMeters = 0
        distanceM = 0
        isActive = true
        beginSegment(from: startDate)
    }

    func restore(
        startedAt: Date,
        pausedAt: Date?,
        pausedDuration: TimeInterval,
        onUpdate: @escaping (Double) -> Void
    ) {
        stopImmediately()
        self.onUpdate = onUpdate
        bankedMeters = 0
        currentSegmentMeters = 0
        distanceM = 0

        #if os(iOS)
        let queryEnd = pausedAt ?? Date()
        let startSec = Int(startedAt.timeIntervalSince1970)
        let endSec = Int(queryEnd.timeIntervalSince1970)
        if let pausedAt {
            // Restored while paused: fetch historical distance up to pause, keep live updates off.
            isActive = false
            Task { @MainActor [weak self] in
                let historical = await WorkoutPedometer.distanceMeters(fromSec: startSec, toSec: endSec) ?? 0
                guard let self, !self.isActive else { return }
                self.bankedMeters = max(0, historical)
                self.distanceM = self.bankedMeters
                self.onUpdate?(self.distanceM)
            }
            _ = pausedAt
        } else {
            isActive = true
            // Start live updates from the effective start so M-coprocessor covers history + live seamlessly
            // when there were no pauses, or query prior + live segment when pauses occurred.
            if pausedDuration <= 0 {
                beginSegment(from: startedAt)
            } else {
                let resumeNow = Date()
                Task { @MainActor [weak self] in
                    let historical = await WorkoutPedometer.distanceMeters(
                        fromSec: startSec,
                        toSec: Int(resumeNow.timeIntervalSince1970)
                    ) ?? 0
                    guard let self, self.isActive else { return }
                    self.bankedMeters = max(0, historical)
                    self.publishTotal()
                }
                beginSegment(from: resumeNow)
            }
        }
        #else
        isActive = pausedAt == nil
        #endif
    }

    func pause() {
        guard isActive else { return }
        bankedMeters += currentSegmentMeters
        currentSegmentMeters = 0
        segmentStart = nil
        isActive = false
        #if os(iOS)
        pedometer.stopUpdates()
        #endif
        publishTotal()
    }

    func resume(at now: Date = Date()) {
        guard !isActive else { return }
        isActive = true
        beginSegment(from: now)
    }

    func stop() async -> Double? {
        let activeSegmentStart = segmentStart
        let wasActive = isActive
        let snapshotLive = bankedMeters + currentSegmentMeters
        stopImmediately()

        #if os(iOS)
        if wasActive, let activeSegmentStart {
            let startSec = Int(activeSegmentStart.timeIntervalSince1970)
            let endSec = Int(Date().timeIntervalSince1970)
            if let queried = await WorkoutPedometer.distanceMeters(fromSec: startSec, toSec: endSec) {
                let total = max(snapshotLive, bankedMeters + queried)
                distanceM = total
                return total > 0 ? total : nil
            }
        }
        #endif
        distanceM = snapshotLive
        return snapshotLive > 0 ? snapshotLive : nil
    }

    private func beginSegment(from startDate: Date) {
        segmentStart = startDate
        currentSegmentMeters = 0
        #if os(iOS)
        guard CMPedometer.isDistanceAvailable() else { return }
        switch CMPedometer.authorizationStatus() {
        case .denied, .restricted: return
        default: break
        }
        pedometer.startUpdates(from: startDate) { [weak self] data, _ in
            guard let meters = data?.distance?.doubleValue, meters.isFinite, meters >= 0 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.currentSegmentMeters = meters
                self.publishTotal()
            }
        }
        #endif
    }

    private func stopImmediately() {
        isActive = false
        segmentStart = nil
        #if os(iOS)
        pedometer.stopUpdates()
        #endif
    }

    private func publishTotal() {
        let total = max(0, bankedMeters + currentSegmentMeters)
        guard abs(total - distanceM) >= 1 else { return }
        distanceM = total
        onUpdate?(total)
    }
}
