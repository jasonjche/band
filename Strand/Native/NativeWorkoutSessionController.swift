import SwiftUI
import Combine
import StrandDesign
import StrandAnalytics
import WhoopProtocol
import WhoopStore

// MARK: - Pure policies & clock anchor (unit-tested on macOS)

/// Battery-conscious push gate for the workout Lock Screen Live Activity.
///
/// The elapsed clock ticks natively client-side via `Text(timerInterval:)`, so the app only needs
/// to push when meaningful live metrics (HR, strain, distance, pace) change — and never at 1 Hz.
enum WorkoutLiveActivityPushPolicy {
    static let foregroundMinInterval: TimeInterval = 10
    static let backgroundMinInterval: TimeInterval = 15

    static func shouldPush(
        contentChanged: Bool,
        urgent: Bool,
        sinceLastPush: TimeInterval,
        appActive: Bool
    ) -> Bool {
        if urgent { return true }
        guard contentChanged else { return false }
        let floor = appActive ? foregroundMinInterval : backgroundMinInterval
        return sinceLastPush >= floor
    }
}

/// Pause-aware anchor shared by the in-app ticking clock, the floating ongoing bar, and the Lock
/// Screen Live Activity so every surface reads from ONE calculation and cannot disagree.
struct NativeWorkoutClockAnchor: Equatable {
    var startTs: Int
    var pausedAtTs: Int?
    var pausedDuration: TimeInterval

    var isPaused: Bool { pausedAtTs != nil }
    var startedAt: Date { Date(timeIntervalSince1970: TimeInterval(startTs)) }
    var pausedAt: Date? { pausedAtTs.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    /// Effective start date for `Text(timerInterval: effectiveTimerStart...end, countsDown: false)`
    /// while running: shifting `startedAt` forward by `pausedDuration` makes a client-side timer
    /// count active elapsed time accurately across any number of pauses.
    var effectiveTimerStart: Date {
        Date(timeIntervalSince1970: TimeInterval(startTs) + pausedDuration)
    }

    func elapsedSeconds(at now: Date = Date()) -> TimeInterval {
        NativeLiveActivityLogic.elapsed(
            start: startedAt,
            now: now,
            pausedAt: pausedAt,
            pausedDuration: pausedDuration
        )
    }

    func elapsedText(at now: Date = Date()) -> String {
        NativeActiveWorkoutState.elapsedClock(
            from: startedAt,
            to: now,
            pausedAt: pausedAt,
            pausedDuration: pausedDuration
        )
    }
}

/// Cross-platform value payload forwarded to the iOS `WorkoutLiveActivityController` (kept free of
/// `ActivityKit` so `Strand` compiles on macOS and tests can assert the exact fields pushed).
struct WorkoutLiveActivityPayload: Equatable {
    var startTs: Int
    var sport: String
    var symbol: String
    var isPaused: Bool
    var isRecovery: Bool
    var timerStart: Date
    var pausedElapsedText: String?
    var bpm: Int?
    var hrZone: Int
    var strainText: String?
    var distanceText: String?
    var paceText: String?
}

// MARK: - App-root session controller

/// App-root owner for an ongoing Native workout (mirroring `LiftSessionController`).
///
/// Owning the session ABOVE any sheet or screen solves two structural bugs at once:
/// 1. Closing/minimizing the workout screen or backgrounding the app never drops the session,
///    never stops recording HR/GPS, and never "logs the user out" of their ongoing activity.
/// 2. The full-screen workout view, the floating Ongoing Activity bar, the Home Activities
///    Ongoing row, and the Lock Screen Live Activity all read from ONE source of truth.
@MainActor
final class NativeWorkoutSessionController: ObservableObject {

    /// The running workout, or nil when idle.
    @Published private(set) var session: NativeActiveWorkoutState?
    /// True while the full-screen workout view is open; false when minimized to the ongoing bar.
    @Published var isPresented: Bool = false

    /// Live smoothed BPM from the strap while active.
    @Published private(set) var bpm: Int?
    /// Running 0–100 strain (refreshed periodically, never every 1 s).
    @Published private(set) var effort100: Double?
    @Published private(set) var avgHr: Int?
    @Published private(set) var maxHr: Int?
    @Published private(set) var kcal: Double?

    /// Live GPS distance & pace (pulled from `GpsWorkoutRecorder` without copying `[LatLng]` on every fix).
    @Published private(set) var gpsDistanceM: Double = 0
    @Published private(set) var gpsPaceSecPerKm: Double?
    @Published private(set) var gpsPointCount: Int = 0

    /// Cached HR chart series; recomputed only when metrics refresh while foregrounded.
    @Published private(set) var hrPoints: [NativeHourPoint] = []
    @Published private(set) var targetHapticCount: Int = 0

    /// Bumped whenever a finished workout is saved so Home reloads automatically.
    @Published private(set) var savedWorkoutSeq: Int = 0
    /// The `startTs` of the just-saved workout, consumed by Home to open its detail page.
    @Published var pendingSavedStartTs: Int?

    var isActive: Bool { session != nil }
    var isPaused: Bool { session?.isPaused ?? false }
    var isRecovery: Bool { session.map { !NativeLiveActivityLogic.showsStrain($0.sport) } ?? false }

    var clockAnchor: NativeWorkoutClockAnchor? {
        guard let session else { return nil }
        return NativeWorkoutClockAnchor(
            startTs: session.startTs,
            pausedAtTs: session.pausedAtTs,
            pausedDuration: session.pausedDuration
        )
    }

    /// Raw route points read on-demand when the Map tab is actually visible in the foreground.
    var routePoints: [RouteMath.LatLng] {
        model?.gpsRecorder.points ?? []
    }

    var zoneSet: HRZoneSet? {
        guard let model else { return nil }
        return model.profile.displayZoneSet(restingHR: cachedRestingHR)
    }

    var strainTargetRange: ClosedRange<Double>? {
        guard session?.strainTargetEnabled == true else { return nil }
        return cachedStrainTarget?.range
    }

    var caloriesReady: Bool {
        guard let profile = model?.profile else { return false }
        return profile.weightKg > 0 && profile.age > 0
    }

    // MARK: - Private state

    private weak var model: AppModel?
    private var defaults: UserDefaults = .standard
    private var cancellables: Set<AnyCancellable> = []
    private var samples: [HRSample] = []
    private var hrSum: Int = 0
    private var lastMetricsAt: Date = .distantPast
    private var lastPersistAt: Date?
    private var lastPersistedSampleCount: Int = 0
    private var cachedRestingHR: Double = BandStrain.defaultRestingHR
    private var cachedStrainTarget: BandStrainTarget.Result?
    private var targetFired = false
    private var holdingForegroundHR = false
    private var isForeground = true
    private let pedometerTracker = PedometerDistanceTracker()

    /// Periodic persistence cadence while running (seconds). Start/pause/resume/background flush immediately.
    static let persistInterval: TimeInterval = 45
    /// Periodic strain/calorie recomputation cadence (seconds) while foregrounded.
    static let foregroundMetricsInterval: TimeInterval = 10
    /// Periodic strain/calorie recomputation cadence (seconds) while backgrounded (for Live Activity).
    static let backgroundMetricsInterval: TimeInterval = 20

    private var onLiveActivityUpdate: ((WorkoutLiveActivityPayload, _ force: Bool) -> Void)?
    private var onLiveActivityEnd: (() -> Void)?

    /// Attach to the app's shared `AppModel` and optional iOS Live Activity hooks.
    func attach(
        model: AppModel,
        defaults: UserDefaults = .standard,
        onLiveActivityUpdate: ((WorkoutLiveActivityPayload, _ force: Bool) -> Void)? = nil,
        onLiveActivityEnd: (() -> Void)? = nil
    ) {
        self.model = model
        self.defaults = defaults
        self.onLiveActivityUpdate = onLiveActivityUpdate
        self.onLiveActivityEnd = onLiveActivityEnd
        cancellables.removeAll()

        model.$bpm
            .removeDuplicates()
            .sink { [weak self] value in
                self?.handleBPM(value)
            }
            .store(in: &cancellables)

        model.gpsRecorder.$pointCount
            .removeDuplicates()
            .sink { [weak self] count in
                self?.handleGPSUpdate(pointCount: count)
            }
            .store(in: &cancellables)
    }

    /// Rehydrate any in-flight workout saved before the app was terminated.
    /// Automatically re-arms GPS + lightweight HR and re-opens the workout screen so the user is
    /// never unexpectedly "logged out" of an ongoing activity after a relaunch.
    func rehydrate(defaults overrideDefaults: UserDefaults? = nil) {
        if let overrideDefaults { self.defaults = overrideDefaults }
        let store = self.defaults
        guard session == nil, let loaded = NativeActiveWorkoutState.load(store) else { return }
        session = loaded
        samples = loaded.samples
        hrSum = samples.reduce(0) { $0 + $1.bpm }
        avgHr = samples.isEmpty ? nil : Int((Double(hrSum) / Double(samples.count)).rounded())
        maxHr = samples.map(\.bpm).max()
        lastPersistedSampleCount = samples.count
        targetFired = false
        refreshCachedContext()

        if let model {
            bpm = model.bpm
            if loaded.trackRoute {
                model.gpsRecorder.restore(
                    startMs: Int64(loaded.startTs) * 1000,
                    pausedAtMs: loaded.pausedAtTs.map { Int64($0) * 1000 },
                    pausedDurationMs: Int64(loaded.pausedDuration * 1000)
                )
                syncGPSReadouts()
            } else if NativeLiveActivityLogic.usesPedometerDistance(loaded.sport) {
                pedometerTracker.restore(
                    startedAt: loaded.startedAt,
                    pausedAt: loaded.pausedAt,
                    pausedDuration: loaded.pausedDuration
                ) { [weak self] meters in
                    self?.handlePedometerDistance(meters)
                }
            }
            model.ble.setWorkoutLightweightHR(!loaded.isPaused)
        }

        recomputeMetrics(now: Date(), force: true, rebuildChart: true)
        isPresented = true
        reconcileForegroundHR()
        pushLiveActivity(force: true)
    }

    /// Begin a new live workout from the Start Activity screen.
    func start(
        sport: String,
        trackRoute: Bool,
        strainTargetEnabled: Bool,
        now: Date = Date()
    ) {
        if session != nil {
            // If a session is somehow still open, surface it rather than clobbering it.
            open()
            return
        }
        let startTs = Int(now.timeIntervalSince1970)
        let state = NativeActiveWorkoutState(
            sport: sport,
            startTs: startTs,
            trackRoute: trackRoute,
            strainTargetEnabled: strainTargetEnabled
        )
        session = state
        samples = []
        hrSum = 0
        avgHr = nil
        maxHr = nil
        effort100 = nil
        kcal = nil
        hrPoints = []
        gpsDistanceM = 0
        gpsPaceSecPerKm = nil
        gpsPointCount = 0
        targetFired = false
        lastMetricsAt = .distantPast
        lastPersistAt = nil
        lastPersistedSampleCount = 0
        refreshCachedContext()

        NativeActiveWorkoutState.persist(state, in: defaults)
        lastPersistAt = now

        if let model {
            bpm = model.bpm
            if trackRoute {
                model.gpsRecorder.start(startMs: Int64(startTs) * 1000)
            } else if NativeLiveActivityLogic.usesPedometerDistance(sport) {
                pedometerTracker.start(from: now) { [weak self] meters in
                    self?.handlePedometerDistance(meters)
                }
            }
            model.ble.setWorkoutLightweightHR(true)
        }

        isPresented = true
        reconcileForegroundHR()
        pushLiveActivity(force: true)
    }

    func open() {
        guard session != nil else { return }
        isPresented = true
        reconcileForegroundHR()
        recomputeMetrics(now: Date(), force: true, rebuildChart: true)
        pushLiveActivity(force: true)
    }

    func openIfActive() {
        guard isActive else { return }
        open()
    }

    func minimize() {
        isPresented = false
        reconcileForegroundHR()
    }

    func togglePause(now: Date = Date()) {
        guard var current = session else { return }
        if let pausedAt = current.pausedAt {
            current.pausedDuration += max(0, now.timeIntervalSince(pausedAt))
            current.pausedAtTs = nil
            if current.trackRoute {
                model?.gpsRecorder.resume()
            } else if NativeLiveActivityLogic.usesPedometerDistance(current.sport) {
                pedometerTracker.resume(at: now)
            }
            model?.ble.setWorkoutLightweightHR(true)
        } else {
            current.pausedAtTs = Int(now.timeIntervalSince1970)
            if current.trackRoute {
                model?.gpsRecorder.pause()
            } else if NativeLiveActivityLogic.usesPedometerDistance(current.sport) {
                pedometerTracker.pause()
            }
            model?.ble.setWorkoutLightweightHR(false)
        }
        session = current
        reconcileForegroundHR()
        persistSession(force: true, now: now)
        recomputeMetrics(now: now, force: true, rebuildChart: isPresented && isForeground)
        pushLiveActivity(force: true)
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            reconcileForegroundHR()
            if isActive {
                syncGPSReadouts()
                recomputeMetrics(now: Date(), force: true, rebuildChart: isPresented)
                pushLiveActivity(force: true)
            }
        case .background:
            isForeground = false
            // Drop the heavy foreground R10/R11 stream immediately; lightweight 0x2A37 stays armed
            // while an unpaused workout is running so HR + Live Activity stay alive at minimal power.
            reconcileForegroundHR()
            if isActive {
                persistSession(force: true, now: Date())
                pushLiveActivity(force: true)
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// End the workout: stop GPS + BLE streams, dismiss Live Activity, and save (unless discarded
    /// or shorter than `NativeActiveWorkoutState.minimumDuration`).
    func finish(discard: Bool, now: Date = Date()) async {
        guard let current = session else { return }
        let elapsed = NativeLiveActivityLogic.elapsed(
            start: current.startedAt,
            now: now,
            pausedAt: current.pausedAt,
            pausedDuration: current.pausedDuration
        )
        recomputeMetrics(now: now, force: true, rebuildChart: false)

        var route: WorkoutRoute?
        var pedometerDistanceM: Double?
        if current.trackRoute, let recorder = model?.gpsRecorder {
            recorder.stop()
            route = recorder.capturedRoute()
        } else if NativeLiveActivityLogic.usesPedometerDistance(current.sport) {
            pedometerDistanceM = await pedometerTracker.stop()
        }

        let capturedSamples = samples
        let capturedModel = model

        // Tear down live state immediately so UI, GPS, BLE, and Live Activity all stop at once.
        releaseForegroundHR()
        capturedModel?.ble.setWorkoutLightweightHR(false)
        onLiveActivityEnd?()

        session = nil
        isPresented = false
        samples = []
        hrSum = 0
        avgHr = nil
        maxHr = nil
        effort100 = nil
        kcal = nil
        hrPoints = []
        gpsDistanceM = 0
        gpsPaceSecPerKm = nil
        gpsPointCount = 0
        targetFired = false
        lastPersistAt = nil
        lastPersistedSampleCount = 0
        NativeActiveWorkoutState.clear(defaults)

        guard !discard, !NativeActiveWorkoutState.shouldDiscard(elapsed: elapsed) else { return }
        guard let model = capturedModel else { return }

        let endTs = Int(now.timeIntervalSince1970)
        var resolvedFallbackDistanceM = pedometerDistanceM
        if route == nil && (resolvedFallbackDistanceM ?? 0) <= 0
            && NativeLiveActivityLogic.usesPedometerDistance(current.sport) {
            let steps = await model.repo.workoutStepCount(
                from: current.startTs,
                to: endTs,
                ticksPerStep: model.profile.stepTicksPerStep,
                stored: nil
            )
            resolvedFallbackDistanceM = NativeLiveActivityLogic.estimatedDistanceMeters(
                steps: steps,
                sport: current.sport,
                heightCm: model.profile.heightCm,
                sex: model.profile.sex
            )
        }

        let today = NativeDayLogic.logicalToday()
        let restingHR = NativeStrain.restingHR(
            day: model.repo.days.last { $0.day == today },
            days: model.repo.days,
            dayKey: today
        )
        let zoneRestingHR = HRZones.medianRestingHR(model.repo.days.compactMap(\.restingHr))
        guard let row = NativeLiveActivityLogic.makeRow(
            sport: current.sport,
            startTs: current.startTs,
            end: now,
            elapsed: elapsed,
            samples: capturedSamples,
            maxHR: model.profile.effortHRmax ?? Double(model.profile.hrMax),
            restingHR: restingHR,
            profile: UserProfile(
                weightKg: model.profile.weightKg,
                heightCm: model.profile.heightCm,
                age: Double(model.profile.age),
                sex: model.profile.sex
            ),
            route: route,
            zoneSet: model.profile.displayZoneSet(restingHR: zoneRestingHR),
            fallbackDistanceM: resolvedFallbackDistanceM
        ) else { return }

        if let route {
            RouteStore.store(route, startTs: row.startTs, sport: row.sport)
        }
        await model.repo.saveManualWorkout(row, replacing: nil)
        await model.intelligence.analyzeRecent()
        pendingSavedStartTs = row.startTs
        savedWorkoutSeq += 1
    }

    /// Build a snapshot for `NativeActiveWorkoutScreen` without recomputing heavy arrays.
    func makeSnapshot(now: Date = Date(), includeRoute: Bool = false) -> NativeActiveWorkoutSnapshot? {
        guard let session else { return nil }
        let distSystem = resolvedDistanceSystem()
        let currentZone = bpm.flatMap { value in
            zoneSet?.zoneNumber(forBPM: Double(value))
        } ?? 0
        return NativeActiveWorkoutSnapshot(
            sport: session.sport,
            elapsed: NativeActiveWorkoutState.elapsedClock(
                from: session.startedAt,
                to: now,
                pausedAt: session.pausedAt,
                pausedDuration: session.pausedDuration
            ),
            strainText: NativeLiveActivityLogic.strainText(effort100),
            strainBand: NativeLiveActivityLogic.strainBand(effort100).rawValue,
            strainFraction: NativeLiveActivityLogic.strainFraction(effort100),
            bpm: bpm,
            zone: currentZone,
            zoneSet: zoneSet,
            avgHr: avgHr,
            maxHr: maxHr,
            caloriesText: kcal.map { "\(Int($0.rounded()))" } ?? "—",
            caloriesHint: caloriesReady
                ? nil
                : "Add weight, birthdate and sex to your profile to estimate calories.",
            distanceText: UnitFormatter.distanceFromMeters(gpsDistanceM, system: distSystem),
            paceText: UnitFormatter.paceFromSecPerKm(gpsPaceSecPerKm, system: distSystem),
            isRecovery: isRecovery,
            isPaused: session.isPaused,
            targetFraction: strainTargetRange.map { NativeStrainTarget.ringFraction($0) },
            hrPoints: hrPoints,
            route: includeRoute ? routePoints : [],
            showsMap: session.trackRoute,
            showsDistancePace: NativeLiveActivityLogic.showsLiveDistancePace(
                sport: session.sport, trackRoute: session.trackRoute
            )
        )
    }

    // MARK: - Live ingestion & throttled computation

    private func handleBPM(_ value: Int?) {
        bpm = value
        guard let session, !session.isPaused, let value else { return }
        let now = Date()
        if NativeLiveActivityLogic.recordSample(into: &samples, bpm: value, at: now) {
            // O(1) running average & peak — never walks the whole samples array per beat.
            hrSum += value
            avgHr = Int((Double(hrSum) / Double(samples.count)).rounded())
            maxHr = max(maxHr ?? value, value)
            recomputeMetrics(now: now, force: false, rebuildChart: isPresented && isForeground)
            persistSession(force: false, now: now)
            pushLiveActivity(force: false)
        }
    }

    private func handleGPSUpdate(pointCount: Int) {
        guard let session, session.trackRoute else { return }
        syncGPSReadouts()
        pushLiveActivity(force: false)
    }

    private func handlePedometerDistance(_ meters: Double) {
        guard let session, !session.trackRoute, let anchor = clockAnchor else { return }
        gpsDistanceM = meters
        let elapsed = anchor.elapsedSeconds(at: Date())
        gpsPaceSecPerKm = RouteMath.paceSecPerKm(meters: meters, seconds: elapsed)
        pushLiveActivity(force: false)
    }

    private func syncGPSReadouts() {
        guard let session, session.trackRoute, let recorder = model?.gpsRecorder else { return }
        if gpsDistanceM != recorder.distanceM { gpsDistanceM = recorder.distanceM }
        if gpsPaceSecPerKm != recorder.paceSecPerKm { gpsPaceSecPerKm = recorder.paceSecPerKm }
        if gpsPointCount != recorder.pointCount { gpsPointCount = recorder.pointCount }
    }

    private func recomputeMetrics(now: Date, force: Bool, rebuildChart: Bool) {
        guard let session else { return }
        let interval = isForeground ? Self.foregroundMetricsInterval : Self.backgroundMetricsInterval
        if !force && now.timeIntervalSince(lastMetricsAt) < interval { return }
        lastMetricsAt = now

        if let model {
            let maxHR = model.profile.effortHRmax ?? Double(model.profile.hrMax)
            if !isRecovery {
                effort100 = NativeLiveActivityLogic.strain(
                    samples: samples,
                    maxHR: maxHR,
                    restingHR: cachedRestingHR
                )
                if NativeLiveActivityLogic.shouldFireTarget(
                    enabled: session.strainTargetEnabled,
                    alreadyFired: targetFired,
                    strain21: NativeLiveActivityLogic.strain21(effort100),
                    range: cachedStrainTarget?.range
                ) {
                    targetFired = true
                    targetHapticCount += 1
                }
            }
            kcal = NativeLiveActivityLogic.calories(
                samples: samples,
                profile: UserProfile(
                    weightKg: model.profile.weightKg,
                    heightCm: model.profile.heightCm,
                    age: Double(model.profile.age),
                    sex: model.profile.sex
                ),
                maxHR: maxHR,
                restingHR: cachedRestingHR
            )
        }

        if rebuildChart {
            hrPoints = NativeHRSmoothing.smooth(NativeLiveActivityLogic.hrPoints(samples))
        }
    }

    private func refreshCachedContext() {
        guard let model else { return }
        let today = NativeDayLogic.logicalToday()
        cachedRestingHR = NativeStrain.restingHR(
            day: model.repo.days.last { $0.day == today },
            days: model.repo.days,
            dayKey: today
        )
        if session?.strainTargetEnabled == true {
            cachedStrainTarget = NativeStrainTarget.resolve(
                viewingKey: today,
                todayKey: today,
                days: model.repo.days,
                sleeps: model.repo.sleeps,
                workouts: [],
                importedSleep: model.repo.importedSleep
            )
        } else {
            cachedStrainTarget = nil
        }
    }

    private func persistSession(force: Bool, now: Date) {
        guard var current = session else { return }
        if !force {
            guard samples.count > lastPersistedSampleCount else { return }
            if let lastPersistAt, now.timeIntervalSince(lastPersistAt) < Self.persistInterval {
                return
            }
        }
        lastPersistAt = now
        lastPersistedSampleCount = samples.count
        current.samples = samples
        NativeActiveWorkoutState.persist(current, in: defaults)
    }

    private func reconcileForegroundHR() {
        let shouldHold = isActive && isPresented && isForeground && !isPaused
        if shouldHold && !holdingForegroundHR {
            model?.startRealtimeHR()
            holdingForegroundHR = true
        } else if !shouldHold && holdingForegroundHR {
            releaseForegroundHR()
        }
    }

    private func releaseForegroundHR() {
        guard holdingForegroundHR else { return }
        model?.stopRealtimeHR()
        holdingForegroundHR = false
    }

    private func resolvedDistanceSystem() -> UnitSystem {
        let rawSystem = defaults.string(forKey: UnitPrefs.systemKey) ?? UnitSystem.metric.rawValue
        let rawOverride = defaults.string(forKey: UnitPrefs.distanceSystemKey) ?? ""
        return UnitPrefs.resolveDistance(
            system: UnitSystem(rawValue: rawSystem) ?? .metric,
            override: rawOverride
        )
    }

    private func pushLiveActivity(force: Bool) {
        guard let session, let anchor = clockAnchor, let onLiveActivityUpdate else { return }
        let showDistance = NativeLiveActivityLogic.showsLiveDistancePace(
            sport: session.sport, trackRoute: session.trackRoute
        )
        let distSystem = resolvedDistanceSystem()
        let currentZone = bpm.flatMap { zoneSet?.zoneNumber(forBPM: Double($0)) } ?? 0
        let payload = WorkoutLiveActivityPayload(
            startTs: session.startTs,
            sport: session.sport,
            symbol: sportSymbol(session.sport),
            isPaused: session.isPaused,
            isRecovery: isRecovery,
            timerStart: anchor.effectiveTimerStart,
            pausedElapsedText: session.isPaused ? anchor.elapsedText(at: Date()) : nil,
            bpm: bpm,
            hrZone: currentZone,
            strainText: isRecovery ? nil : NativeLiveActivityLogic.strainText(effort100),
            distanceText: showDistance ? UnitFormatter.distanceFromMeters(gpsDistanceM, system: distSystem) : nil,
            paceText: showDistance ? UnitFormatter.paceFromSecPerKm(gpsPaceSecPerKm, system: distSystem) : nil
        )
        onLiveActivityUpdate(payload, force)
    }
}

// MARK: - Isolated ticking clock leaf

/// Ticks ONLY the elapsed clock text once a second when active & unpaused — never wraps the
/// workout ring, HR chart, or MapKit view in a 1-second `TimelineView`.
struct NativeWorkoutClockText: View {
    var anchor: NativeWorkoutClockAnchor
    var fallbackText: String = "0:00:00"
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if anchor.isPaused || scenePhase != .active {
            Text(anchor.elapsedText(at: Date()))
                .monospacedDigit()
        } else {
            TimelineView(.periodic(from: anchor.startedAt, by: 1)) { context in
                Text(anchor.elapsedText(at: context.date))
                    .monospacedDigit()
            }
        }
    }
}

// MARK: - Floating Ongoing Activity Bar (above tab bar)

/// Compact floating pill bar shown above the tab bar across every tab while an activity is
/// running and minimized — tapping returns immediately to the full-screen workout.
struct NativeOngoingWorkoutBar: View {
    @EnvironmentObject private var workoutSession: NativeWorkoutSessionController
    @Environment(\.nativeStyle) private var style
    @AppStorage(UnitPrefs.systemKey) private var unitSystemRaw = UnitSystem.metric.rawValue
    @AppStorage(UnitPrefs.distanceSystemKey) private var distanceSystemRaw = ""

    private var distanceSystem: UnitSystem {
        UnitPrefs.resolveDistance(
            system: UnitSystem(rawValue: unitSystemRaw) ?? .metric,
            override: distanceSystemRaw
        )
    }

    var body: some View {
        if let session = workoutSession.session, let anchor = workoutSession.clockAnchor {
            let tint = session.isPaused
                ? StrandPalette.metricAmber
                : (workoutSession.isRecovery ? NativePaint.sleep(style) : NativePaint.strain(style))
            Button {
                workoutSession.open()
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(tint.opacity(0.18))
                            .frame(width: 34, height: 34)
                        Image(systemName: session.isPaused ? "pause.fill" : sportSymbol(session.sport))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(tint)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(tint)
                                .frame(width: 7, height: 7)
                            Text(session.sport)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(session.isPaused ? "Paused" : "Ongoing")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(tint.opacity(0.15), in: Capsule())
                        }
                        HStack(spacing: 8) {
                            if let bpm = workoutSession.bpm {
                                Label("\(bpm) bpm", systemImage: "heart.fill")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            if NativeLiveActivityLogic.showsLiveDistancePace(
                                sport: session.sport, trackRoute: session.trackRoute) {
                                Text(UnitFormatter.distanceFromMeters(
                                    workoutSession.gpsDistanceM, system: distanceSystem))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    NativeWorkoutClockText(anchor: anchor)
                        .font(NativePaint.number(18, style: style))
                        .foregroundStyle(tint)

                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Ongoing \(session.sport) activity. Tap to resume.")
        }
    }
}

// MARK: - Highlighted Ongoing Activity Row inside Home Activities Card

/// Leaf view observing `NativeWorkoutSessionController` so `NativeHomeView` never re-diffs on HR/GPS
/// ticks. Renders a highlighted banner row at the top of the Home Activities card whenever a live
/// workout is in progress, so returning to the app immediately surfaces the ongoing activity.
struct HomeOngoingActivityBanner: View {
    @EnvironmentObject private var workoutSession: NativeWorkoutSessionController
    @Environment(\.nativeStyle) private var style
    @AppStorage(UnitPrefs.systemKey) private var unitSystemRaw = UnitSystem.metric.rawValue
    @AppStorage(UnitPrefs.distanceSystemKey) private var distanceSystemRaw = ""

    private var distanceSystem: UnitSystem {
        UnitPrefs.resolveDistance(
            system: UnitSystem(rawValue: unitSystemRaw) ?? .metric,
            override: distanceSystemRaw
        )
    }

    var body: some View {
        if let session = workoutSession.session, let anchor = workoutSession.clockAnchor {
            let tint = session.isPaused
                ? StrandPalette.metricAmber
                : (workoutSession.isRecovery ? NativePaint.sleep(style) : NativePaint.strain(style))
            Button {
                workoutSession.open()
            } label: {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: session.isPaused ? "pause.fill" : sportSymbol(session.sport))
                            .font(.body.weight(.semibold))
                            .frame(width: 20, alignment: .center)
                        NativeWorkoutClockText(anchor: anchor)
                            .font(style == .whoop
                                  ? NativeTokens.whoopNumber(14, weight: .bold)
                                  : StrandFont.rounded(14, weight: .semibold))
                            .minimumScaleFactor(0.75)
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(tint)
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(style == .whoop ? session.sport.uppercased() : session.sport)
                                .font(style == .whoop ? NativeTokens.whoopCaps(12) : .subheadline.weight(.semibold))
                                .tracking(style == .whoop ? NativeTokens.whoopCapsTracking : 0)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(session.isPaused ? "PAUSED" : "ONGOING")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(tint.opacity(0.16), in: Capsule())
                        }
                        HStack(spacing: 8) {
                            if let bpm = workoutSession.bpm {
                                Text("\(bpm) BPM")
                                    .monospacedDigit()
                            }
                            if NativeLiveActivityLogic.showsLiveDistancePace(
                                sport: session.sport, trackRoute: session.trackRoute) {
                                Text(UnitFormatter.distanceFromMeters(
                                    workoutSession.gpsDistanceM, system: distanceSystem))
                                    .monospacedDigit()
                            }
                            if workoutSession.bpm == nil && !NativeLiveActivityLogic.showsLiveDistancePace(
                                sport: session.sport, trackRoute: session.trackRoute) {
                                Text("Tap to return to activity")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(tint)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(tint.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(tint.opacity(0.35), lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Ongoing \(session.sport) activity. Tap to open.")
        }
    }
}
