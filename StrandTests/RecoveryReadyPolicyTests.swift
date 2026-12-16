import XCTest
@testable import Strand

/// `RecoveryReadyNotifier.RecoveryReadyPolicy` — once-per-day post-wake recovery-ready gate + copy.
/// No notification/UserDefaults runtime. Contract: fire at most once per local day, only for today's
/// own recovery after the main sleep ends, never for a nap or a recomputation of an already-notified day.
final class RecoveryReadyPolicyTests: XCTestCase {
    private typealias Policy = RecoveryReadyNotifier.RecoveryReadyPolicy

    func testFiresWhenEnabledMainSleepEndedAndNotYetToday() {
        XCTAssertTrue(Policy.shouldNotify(
            enabled: true, recovery: 67, isMainSleep: true, sleepEnded: true,
            lastNotifiedDay: "2026-07-17", today: "2026-07-18"))
    }

    func testSuppressedWhenDisabled() {
        XCTAssertFalse(Policy.shouldNotify(
            enabled: false, recovery: 80, isMainSleep: true, sleepEnded: true,
            lastNotifiedDay: nil, today: "2026-07-18"))
    }

    func testSuppressedWhenAlreadyFiredToday() {
        XCTAssertFalse(Policy.shouldNotify(
            enabled: true, recovery: 80, isMainSleep: true, sleepEnded: true,
            lastNotifiedDay: "2026-07-18", today: "2026-07-18"))
    }

    func testSuppressedWhenRecoveryUnknown() {
        XCTAssertFalse(Policy.shouldNotify(
            enabled: true, recovery: nil, isMainSleep: true, sleepEnded: true,
            lastNotifiedDay: nil, today: "2026-07-18"))
    }

    func testSuppressedForNap() {
        XCTAssertFalse(Policy.shouldNotify(
            enabled: true, recovery: 70, isMainSleep: false, sleepEnded: true,
            lastNotifiedDay: nil, today: "2026-07-18"))
    }

    func testSuppressedWhileMainSleepStillInProgress() {
        XCTAssertFalse(Policy.shouldNotify(
            enabled: true, recovery: 70, isMainSleep: true, sleepEnded: false,
            lastNotifiedDay: nil, today: "2026-07-18"))
    }

    func testNapCeilingMatchesDetector() {
        XCTAssertFalse(Policy.isMainSleep(durationMinutes: 90))
        XCTAssertFalse(Policy.isMainSleep(durationMinutes: 45))
        XCTAssertTrue(Policy.isMainSleep(durationMinutes: 91))
        XCTAssertTrue(Policy.isMainSleep(durationMinutes: 480))
    }

    func testDisplayedPercentMatchesHomeRingRounding() {
        XCTAssertEqual(Policy.displayedPercent(66.4), 66)
        XCTAssertEqual(Policy.displayedPercent(66.5), 67)
        XCTAssertEqual(Policy.displayedPercent(33.4), 33)
        XCTAssertEqual(Policy.displayedPercent(33.6), 34)
        // Same integer the Home ring prints and then tints from.
        XCTAssertEqual(Policy.displayedPercent(66.5),
                       Int(NativeScoreMath.percentValue(NativeScoreMath.percent(66.5)) ?? -1))
        XCTAssertEqual(NativeChrome.recoveryBandIndex(Double(Policy.displayedPercent(33.6))), 1)
    }

    func testZoneWordMatchesHomeBandIndex() {
        XCTAssertEqual(Policy.zoneWord(percent: 33), "red")
        XCTAssertEqual(Policy.zoneWord(percent: 34), "yellow")
        XCTAssertEqual(Policy.zoneWord(percent: 66), "yellow")
        XCTAssertEqual(Policy.zoneWord(percent: 67), "green")
    }

    func testDriverOnlyWhenHrvZAtOrBelowMinusOne() {
        XCTAssertEqual(Policy.driverLine(hrvZ: -1), "HRV well below your baseline")
        XCTAssertEqual(Policy.driverLine(hrvZ: -1.4), "HRV well below your baseline")
        XCTAssertNil(Policy.driverLine(hrvZ: -0.99))
        XCTAssertNil(Policy.driverLine(hrvZ: 0))
        XCTAssertNil(Policy.driverLine(hrvZ: nil))
    }

    func testCopyStatesPercentZoneAndOptionalDriver() {
        let plain = Policy.copy(percent: 72, hrvZ: 0.2)
        XCTAssertEqual(plain.title, "Your Recovery is ready.")
        XCTAssertTrue(plain.body.contains("72%"))
        XCTAssertTrue(plain.body.contains("green"))
        XCTAssertFalse(plain.body.contains("HRV"))

        let driven = Policy.copy(percent: 28, hrvZ: -1.2)
        XCTAssertTrue(driven.body.contains("28%"))
        XCTAssertTrue(driven.body.contains("red"))
        XCTAssertTrue(driven.body.contains("HRV well below your baseline"))
    }

    func testSleepConfirmedEndedBlocksMidSleepSyncAndShortAwakenings() {
        let end = 1_700_000_000
        // Mid-sleep background sync: latest sample IS the sleep end.
        XCTAssertFalse(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end + 5, latestSampleTs: end, isImportedOrEdited: false))
        // Brief 10-minute awakening: post-sleep data under 20 minutes.
        XCTAssertFalse(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end + 600, latestSampleTs: end + 600, isImportedOrEdited: false))
        // Stale disconnect while still asleep: wall clock moved on, but no post-sleep samples arrived.
        XCTAssertFalse(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end + 3600, latestSampleTs: end, isImportedOrEdited: false))
        // Real wake: 20+ minutes elapsed AND 20+ minutes of post-sleep HR recorded.
        XCTAssertTrue(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end + Policy.wakeConfirmSeconds,
            latestSampleTs: end + Policy.wakeConfirmSeconds, isImportedOrEdited: false))
        // Imported or user-edited sleep confirms immediately once past endTs.
        XCTAssertTrue(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end + 10, latestSampleTs: nil, isImportedOrEdited: true))
        XCTAssertFalse(Policy.isSleepConfirmedEnded(
            sleepEndTs: end, nowSec: end - 10, latestSampleTs: nil, isImportedOrEdited: true))
    }

    func testEffectiveWakeEndTsExtendsAcrossSplitSleepButIgnoresAfternoonNap() {
        let base = 1_700_000_000
        // 11:00 PM -> 4:30 AM (main), awake 45 min, back to sleep 5:15 AM -> 7:30 AM
        let mainStart = base
        let mainEnd = base + 5 * 3600 + 30 * 60
        let splitStart = mainEnd + 45 * 60
        let splitEnd = splitStart + 2 * 3600 + 15 * 60
        // Afternoon nap 6 hours after waking
        let napStart = splitEnd + 6 * 3600
        let napEnd = napStart + 45 * 60

        let blocks = [
            (start: mainStart, end: mainEnd),
            (start: splitStart, end: splitEnd),
            (start: napStart, end: napEnd),
        ]
        XCTAssertEqual(Policy.effectiveWakeEndTs(mainEndTs: mainEnd, allTodayBlocks: blocks), splitEnd)
        XCTAssertEqual(Policy.effectiveWakeEndTs(mainEndTs: mainEnd, allTodayBlocks: [(mainStart, mainEnd)]), mainEnd)
    }

    func testPhysiologicalWakeConfirmationBlocksBriefMidnightAwakenings() {
        let end = 1_700_000_000
        // 25 min awake lying in bed: low HR (56 vs 52 RHR) and 0 steps -> DO NOT fire prematurely.
        XCTAssertFalse(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 25 * 60, latestSampleTs: end + 25 * 60,
            postSleepMinuteCount: 25, postSleepMedianHr: 56, nightRestingHr: 52,
            postSleepSteps: 0, appForegrounded: false, isImportedOrEdited: false))

        // 25 min awake with a quick bathroom trip (18 steps, still low HR) -> DO NOT fire prematurely.
        XCTAssertFalse(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 25 * 60, latestSampleTs: end + 25 * 60,
            postSleepMinuteCount: 25, postSleepMedianHr: 58, nightRestingHr: 52,
            postSleepSteps: 18, appForegrounded: false, isImportedOrEdited: false))

        // 25 min awake with real movement (40+ steps) -> CONFIRMED wake.
        XCTAssertTrue(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 25 * 60, latestSampleTs: end + 25 * 60,
            postSleepMinuteCount: 24, postSleepMedianHr: 58, nightRestingHr: 52,
            postSleepSteps: 45, appForegrounded: false, isImportedOrEdited: false))

        // 25 min awake with sustained HR lift (+10 bpm above overnight RHR) -> CONFIRMED wake.
        XCTAssertTrue(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 25 * 60, latestSampleTs: end + 25 * 60,
            postSleepMinuteCount: 24, postSleepMedianHr: 64, nightRestingHr: 52,
            postSleepSteps: 5, appForegrounded: false, isImportedOrEdited: false))

        // 20 min awake and user opened Band in foreground -> CONFIRMED wake.
        XCTAssertTrue(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 20 * 60, latestSampleTs: end + 20 * 60,
            postSleepMinuteCount: 18, postSleepMedianHr: 55, nightRestingHr: 52,
            postSleepSteps: 0, appForegrounded: true, isImportedOrEdited: false))

        // 60 min quiet wake with continuous HR coverage -> CONFIRMED wake.
        XCTAssertTrue(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 60 * 60, latestSampleTs: end + 60 * 60,
            postSleepMinuteCount: 50, postSleepMedianHr: 55, nightRestingHr: 52,
            postSleepSteps: 0, appForegrounded: false, isImportedOrEdited: false))

        // 60 min wall time with sparse HR coverage (<50%, e.g. strap gap) -> DO NOT fire.
        XCTAssertFalse(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 60 * 60, latestSampleTs: end + 60 * 60,
            postSleepMinuteCount: 10, postSleepMedianHr: 68, nightRestingHr: 52,
            postSleepSteps: 100, appForegrounded: false, isImportedOrEdited: false))

        // Imported/edited sleep confirms immediately past endTs.
        XCTAssertTrue(Policy.isWakeConfirmed(
            sleepEndTs: end, nowSec: end + 5, latestSampleTs: nil,
            postSleepMinuteCount: 0, postSleepMedianHr: nil, nightRestingHr: nil,
            postSleepSteps: 0, appForegrounded: false, isImportedOrEdited: true))
    }

    func testMorningCopyIncludesRecoveryAndSleepScore() {
        let combined = Policy.morningCopy(
            percent: 78, hrvZ: 0.1, sleepPerformance: 91.4, asleepMinutes: 452)
        XCTAssertEqual(combined.title, "Morning Recovery & Sleep")
        XCTAssertEqual(combined.body, "Recovery 78% (green) · Sleep 91% (7h 32m).")

        let lowHrv = Policy.morningCopy(
            percent: 31, hrvZ: -1.3, sleepPerformance: 64.6, asleepMinutes: 340)
        XCTAssertEqual(lowHrv.title, "Morning Recovery & Sleep")
        XCTAssertEqual(lowHrv.body, "Recovery 31% (red) · Sleep 65% (5h 40m). HRV well below your baseline.")

        let fallback = Policy.morningCopy(
            percent: 72, hrvZ: 0.2, sleepPerformance: nil, asleepMinutes: nil)
        XCTAssertEqual(fallback.title, "Your Recovery is ready.")
        XCTAssertEqual(fallback.body, "72% green.")
    }
}
