import XCTest
import CoreLocation
import WhoopProtocol
@testable import Strand

@MainActor
final class NativeWorkoutSessionTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let name = "NativeWorkoutSessionTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    // MARK: - Live Activity push policy

    func testPushPolicyThrottlesRoutineUpdatesAndAllowsUrgentImmediately() {
        // Urgent state transitions (start / pause / resume) always push immediately.
        XCTAssertTrue(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: false, urgent: true, sinceLastPush: 0, appActive: false
        ))
        // Unchanged non-urgent content never pushes.
        XCTAssertFalse(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: true, urgent: false, sinceLastPush: 5, appActive: true
        ))
        XCTAssertFalse(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: false, urgent: false, sinceLastPush: 60, appActive: true
        ))
        // Foreground floor is 10 s; background floor is 15 s.
        XCTAssertTrue(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: true, urgent: false, sinceLastPush: 10, appActive: true
        ))
        XCTAssertFalse(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: true, urgent: false, sinceLastPush: 12, appActive: false
        ))
        XCTAssertTrue(WorkoutLiveActivityPushPolicy.shouldPush(
            contentChanged: true, urgent: false, sinceLastPush: 15, appActive: false
        ))
    }

    // MARK: - Clock anchor parity

    func testClockAnchorEffectiveTimerStartAccountsForPausedDuration() {
        let startTs = 1_700_000_000
        let anchor = NativeWorkoutClockAnchor(
            startTs: startTs,
            pausedAtTs: nil,
            pausedDuration: 90
        )
        // Effective start shifts forward by pausedDuration so client-side timerInterval counts
        // active time only.
        XCTAssertEqual(
            anchor.effectiveTimerStart.timeIntervalSince1970,
            TimeInterval(startTs) + 90,
            accuracy: 0.001
        )
        let now = Date(timeIntervalSince1970: TimeInterval(startTs + 300))
        XCTAssertEqual(anchor.elapsedSeconds(at: now), 210, accuracy: 0.001)
        XCTAssertEqual(anchor.elapsedText(at: now), "0:03:30")
    }

    func testClockAnchorFreezesWhilePaused() {
        let startTs = 1_700_000_000
        let anchor = NativeWorkoutClockAnchor(
            startTs: startTs,
            pausedAtTs: startTs + 125,
            pausedDuration: 5
        )
        XCTAssertTrue(anchor.isPaused)
        let muchLater = Date(timeIntervalSince1970: TimeInterval(startTs + 999))
        XCTAssertEqual(anchor.elapsedSeconds(at: muchLater), 120, accuracy: 0.001)
        XCTAssertEqual(anchor.elapsedText(at: muchLater), "0:02:00")
    }

    // MARK: - GPS battery configuration

    func testGpsPowerConfigUsesBatteryConsciousAccuracyAndFilter() {
        XCTAssertEqual(GpsPowerConfig.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(GpsPowerConfig.distanceFilterMeters, 10)
    }

    // MARK: - Pedometer distance fallback when Track Route is OFF

    func testPedometerDistanceAppliesToFootSportsWithoutGPS() throws {
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Running"))
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Treadmill run"))
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Treadmill walk"))
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Nordic walking"))
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Walking"))
        XCTAssertTrue(NativeLiveActivityLogic.usesPedometerDistance("Hiking"))
        XCTAssertFalse(NativeLiveActivityLogic.usesPedometerDistance("Cycling"))
        XCTAssertFalse(NativeLiveActivityLogic.usesPedometerDistance("Strength"))
        XCTAssertFalse(NativeLiveActivityLogic.usesPedometerDistance("Sauna"))

        // When Track Route is OFF, foot sports still surface Distance & Pace via pedometer;
        // Cycling requires GPS so it stays hidden without Track Route.
        XCTAssertTrue(NativeLiveActivityLogic.showsLiveDistancePace(sport: "Running", trackRoute: false))
        XCTAssertTrue(NativeLiveActivityLogic.showsLiveDistancePace(sport: "Treadmill run", trackRoute: false))
        XCTAssertFalse(NativeLiveActivityLogic.showsLiveDistancePace(sport: "Cycling", trackRoute: false))
        XCTAssertTrue(NativeLiveActivityLogic.showsLiveDistancePace(sport: "Cycling", trackRoute: true))

        // Saving a non-GPS run with pedometer fallback preserves distanceM on the WorkoutRow.
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let row = try XCTUnwrap(NativeLiveActivityLogic.makeRow(
            sport: "Running",
            startTs: Int(start.timeIntervalSince1970),
            end: start.addingTimeInterval(20 * 60),
            elapsed: 20 * 60,
            samples: [
                HRSample(ts: Int(start.timeIntervalSince1970) + 1, bpm: 150),
                HRSample(ts: Int(start.timeIntervalSince1970) + 60, bpm: 155),
            ],
            maxHR: 190,
            restingHR: 60,
            profile: .init(),
            route: nil,
            fallbackDistanceM: 3_250
        ))
        XCTAssertEqual(row.distanceM, 3_250)
    }

    // MARK: - Session controller lifecycle (start, minimize, pause, resume, rehydrate, discard)

    func testControllerPersistsRehydratesAndKeepsSessionActiveAcrossMinimize() async {
        let defaults = freshDefaults()
        let controller = NativeWorkoutSessionController()
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        // Persist directly through the controller's public start path (without AppModel/BLE).
        // Inject a fresh defaults store via rehydrate/start.
        let seeded = NativeActiveWorkoutState(
            sport: "Running",
            startTs: Int(start.timeIntervalSince1970),
            trackRoute: true,
            strainTargetEnabled: false,
            samples: [
                HRSample(ts: Int(start.timeIntervalSince1970) + 1, bpm: 140),
                HRSample(ts: Int(start.timeIntervalSince1970) + 2, bpm: 150),
            ]
        )
        NativeActiveWorkoutState.persist(seeded, in: defaults)

        controller.rehydrate(defaults: defaults)
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(controller.isPresented, "Relaunching during an active workout must return to it")
        XCTAssertEqual(controller.session?.sport, "Running")
        XCTAssertEqual(controller.avgHr, 145)
        XCTAssertEqual(controller.maxHr, 150)

        // Minimizing hides the full-screen cover without ending the workout.
        controller.minimize()
        XCTAssertTrue(controller.isActive)
        XCTAssertFalse(controller.isPresented)

        // Tapping the ongoing bar / Home banner re-opens the workout.
        controller.openIfActive()
        XCTAssertTrue(controller.isPresented)

        // Pause and resume update pause state cleanly.
        let pauseAt = start.addingTimeInterval(120)
        controller.togglePause(now: pauseAt)
        XCTAssertTrue(controller.isPaused)
        controller.togglePause(now: pauseAt.addingTimeInterval(30))
        XCTAssertFalse(controller.isPaused)
        XCTAssertEqual(controller.session?.pausedDuration ?? 0, 30, accuracy: 0.001)

        // Discarding clears active state cleanly.
        await controller.finish(discard: true, now: start.addingTimeInterval(200))
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.session)
    }

    func testStrapStepDistanceEstimateCoversTreadmillAndFootSports() {
        // 5,000 steps on a treadmill run for 178 cm male (~1.00 m/step -> ~5,000 m / ~3.1 mi)
        let runM = NativeLiveActivityLogic.estimatedDistanceMeters(
            steps: 5_000, sport: "Treadmill Run", heightCm: 178, sex: "male")
        XCTAssertNotNil(runM)
        XCTAssertEqual(runM ?? 0, 4984, accuracy: 50)

        // Walking uses shorter stride (~0.74 m/step)
        let walkM = NativeLiveActivityLogic.estimatedDistanceMeters(
            steps: 5_000, sport: "Walking", heightCm: 178, sex: "male")
        XCTAssertNotNil(walkM)
        XCTAssertLessThan(walkM ?? 99_999, runM ?? 0)

        // Too few steps or non-foot sport returns nil
        XCTAssertNil(NativeLiveActivityLogic.estimatedDistanceMeters(
            steps: 10, sport: "Running", heightCm: 178, sex: "male"))
        XCTAssertNil(NativeLiveActivityLogic.estimatedDistanceMeters(
            steps: 5_000, sport: "Weightlifting", heightCm: 178, sex: "male"))
    }

    func testManualDistanceParsingSupportsMetricAndImperial() {
        let empty = NativeAddActivityLogic.parseManualDistance("  ", imperial: true)
        XCTAssertTrue(empty.valid)
        XCTAssertNil(empty.meters)

        let miles = NativeAddActivityLogic.parseManualDistance("3.10", imperial: true)
        XCTAssertTrue(miles.valid)
        XCTAssertEqual(miles.meters ?? 0, 3.10 * 1609.344, accuracy: 0.1)

        let km = NativeAddActivityLogic.parseManualDistance("5,5", imperial: false)
        XCTAssertTrue(km.valid)
        XCTAssertEqual(km.meters ?? 0, 5500, accuracy: 0.1)

        XCTAssertFalse(NativeAddActivityLogic.parseManualDistance("abc", imperial: true).valid)
        XCTAssertFalse(NativeAddActivityLogic.parseManualDistance("-2", imperial: true).valid)
    }
}
