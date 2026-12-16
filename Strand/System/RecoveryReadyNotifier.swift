import Foundation
import UserNotifications

// MARK: - Daily "Your Recovery is ready." notification
//
// Once per local day, when today's recovery is first computed after the main sleep ends (the
// post-wake analysis pass). The percent and the green/yellow/red zone word are the SAME figures
// the Home ring shows: NativeBandScores recovery, rounded the way NativeScoreMath.percent rounds,
// then NativeChrome.recoveryBandIndex on that displayed integer. A second readout of the same
// fact must not be able to disagree.
//
// CLEAN-ROOM: behaviour only. Copy is NOOP's own.
//
// Gate: StrainTargetNotifier idiom — persisted day marker advances only after an authorized post,
// so a notifications-denied day still notifies once permission is granted while that day's
// recovery is still showing. Status-only check at fire time; requestAuthorization when the
// toggle is turned on.
enum RecoveryReadyNotifier {
    private static let lastDayKey = "behavior.recoveryReadyLastDay"

    /// Pure, testable policy + copy — no notification/UserDefaults runtime.
    enum RecoveryReadyPolicy {
        /// NapDetector's max nap is 90 minutes inclusive. A block longer than that is main sleep.
        static let napMaxMinutes = 90

        /// Confirmed post-sleep awake evidence required before treating a strap-detected sleep as
        /// ended. Prevents mid-sleep background syncs (where `endTs` is simply the latest synced
        /// sample) or brief awakenings from firing morning notifications hours before real wake.
        static let wakeConfirmSeconds = 20 * 60

        /// Active physiological wake window: 25 minutes of continuous post-sleep HR accompanied by
        /// either walking movement (`activeWakeMinSteps`) or sustained HR elevation above resting HR.
        static let activeWakeConfirmSeconds = 25 * 60

        /// Foreground confirmation window: user opened Band and at least 20 minutes of continuous
        /// post-sleep HR have elapsed since sleep ended.
        static let foregroundWakeConfirmSeconds = 20 * 60

        /// Quiet-wake fallback: 60 minutes of continuous post-sleep HR with no return to sleep,
        /// covering wearers who wake up and read quietly in bed without walking around.
        static let quietWakeConfirmSeconds = 60 * 60

        /// Minimum walking steps since sleep end that distinguish getting out of bed from a brief
        /// bathroom visit (~10–25 steps).
        static let activeWakeMinSteps = 40

        /// Minimum sustained median HR lift (bpm) above overnight resting HR indicating upright /
        /// awake activity rather than lying still trying to fall back asleep.
        static let activeWakeHrLiftBpm = 10.0

        /// Minimum fraction of 1-minute post-sleep HR buckets that must be present across the
        /// post-sleep span so a Bluetooth sync gap cannot masquerade as confirmed awake time.
        static let minPostSleepCoverageFraction = 0.5

        /// Maximum gap between the main sleep block and a subsequent sleep block to still treat
        /// them as one split night (woke briefly and went back to sleep) rather than a daytime nap.
        static let maxSplitSleepGapSeconds = 3 * 3600

        /// Median of finite values, or `nil` when empty.
        static func median(_ values: [Double]) -> Double? {
            let finite = values.filter(\.isFinite).sorted()
            guard !finite.isEmpty else { return nil }
            let mid = finite.count / 2
            return finite.count % 2 == 1
                ? finite[mid]
                : (finite[mid - 1] + finite[mid]) / 2.0
        }

        /// Resolve the true end of a potentially split night: if another sleep block started within
        /// `maxSplitSleepGapSeconds` of the previous end, extend wake-up to the end of the final block.
        static func effectiveWakeEndTs(mainEndTs: Int,
                                       allTodayBlocks: [(start: Int, end: Int)]) -> Int {
            let ordered = allTodayBlocks.sorted { $0.start < $1.start }
            var wakeEnd = mainEndTs
            for block in ordered {
                guard block.end > wakeEnd else { continue }
                if block.start - wakeEnd <= maxSplitSleepGapSeconds {
                    wakeEnd = block.end
                }
            }
            return wakeEnd
        }

        /// True only when the sleep block is confirmed finished — immediately for imported or
        /// user-edited sleep, and only after at least `wakeConfirmSeconds` of post-sleep data for
        /// strap-detected sleep.
        static func isSleepConfirmedEnded(sleepEndTs: Int?,
                                          nowSec: Int,
                                          latestSampleTs: Int?,
                                          isImportedOrEdited: Bool) -> Bool {
            guard let sleepEndTs, sleepEndTs <= nowSec else { return false }
            if isImportedOrEdited { return true }
            guard nowSec - sleepEndTs >= wakeConfirmSeconds else { return false }
            guard let latestSampleTs else { return false }
            return latestSampleTs - sleepEndTs >= wakeConfirmSeconds
        }

        /// Physiological wake-up confirmation that avoids premature morning notifications when a
        /// wearer wakes briefly mid-night and goes back to sleep:
        /// - Imported or user-edited sleep confirms immediately once `nowSec >= sleepEndTs`.
        /// - Requires continuous post-sleep HR coverage (`>= 50%` of 1-minute buckets) so disconnects
        ///   or missing data never spoof wake-up.
        /// - Confirms quickly (`20 min`) if the user explicitly opens Band in the foreground.
        /// - Confirms in the background after `25 min` ONLY when awake physiology is present:
        ///   either `>= 40` post-sleep steps OR median post-sleep HR lifted `>= 10 bpm` above resting HR.
        /// - Otherwise waits for `60 min` of continuous awake HR with no return to sleep.
        static func isWakeConfirmed(sleepEndTs: Int?,
                                    nowSec: Int,
                                    latestSampleTs: Int?,
                                    postSleepMinuteCount: Int,
                                    postSleepMedianHr: Double?,
                                    nightRestingHr: Double?,
                                    postSleepSteps: Int,
                                    appForegrounded: Bool,
                                    isImportedOrEdited: Bool) -> Bool {
            guard let sleepEndTs, sleepEndTs <= nowSec else { return false }
            if isImportedOrEdited { return true }
            guard let latestSampleTs, latestSampleTs > sleepEndTs else { return false }
            let wallSpan = nowSec - sleepEndTs
            let sampleSpan = latestSampleTs - sleepEndTs
            let confirmedSpan = min(wallSpan, sampleSpan)
            guard confirmedSpan >= foregroundWakeConfirmSeconds else { return false }

            let expectedMinutes = max(1, sampleSpan / 60)
            let coverage = Double(postSleepMinuteCount) / Double(expectedMinutes)
            guard coverage >= minPostSleepCoverageFraction else { return false }

            if appForegrounded && confirmedSpan >= foregroundWakeConfirmSeconds {
                return true
            }
            let hrElevated: Bool = {
                guard let med = postSleepMedianHr, let rhr = nightRestingHr,
                      med.isFinite, rhr.isFinite, rhr > 0 else { return false }
                return (med - rhr) >= activeWakeHrLiftBpm
            }()
            if confirmedSpan >= activeWakeConfirmSeconds
                && (postSleepSteps >= activeWakeMinSteps || hrElevated) {
                return true
            }
            return confirmedSpan >= quietWakeConfirmSeconds
        }

        /// Home ring bands via the same `NativeChrome.recoveryBandIndex` the ring tints with,
        /// applied to the DISPLAYED integer percent so the word and the color cannot disagree.
        static func zoneWord(percent: Int) -> String {
            switch NativeChrome.recoveryBandIndex(Double(percent)) {
            case 0: return String(localized: "red")
            case 1: return String(localized: "yellow")
            default: return String(localized: "green")
            }
        }

        /// One notable driver, only when HRV is at or below −1 vs baseline. Otherwise nothing.
        static func driverLine(hrvZ: Double?) -> String? {
            guard let hrvZ, hrvZ <= -1 else { return nil }
            return String(localized: "HRV well below your baseline")
        }

        /// Displayed percent: same rounding as `NativeScoreMath.percent`.
        static func displayedPercent(_ recovery: Double) -> Int {
            Int(recovery.rounded())
        }

        static func isMainSleep(durationMinutes: Double) -> Bool {
            durationMinutes > Double(napMaxMinutes)
        }

        /// Fire at most once per local day, only when enabled, today's own recovery is known,
        /// the main sleep (not a nap) has ended, and we have not already posted for `today`.
        /// Carried / stale prior-day values are excluded by the caller passing only today's score.
        static func shouldNotify(enabled: Bool,
                                 recovery: Double?,
                                 isMainSleep: Bool,
                                 sleepEnded: Bool,
                                 lastNotifiedDay: String?,
                                 today: String) -> Bool {
            guard enabled, recovery != nil, isMainSleep, sleepEnded else { return false }
            return lastNotifiedDay != today
        }

        static func copy(percent: Int, hrvZ: Double?) -> (title: String, body: String) {
            let zone = zoneWord(percent: percent)
            var body = "\(percent)% \(zone)."
            if let driver = driverLine(hrvZ: hrvZ) {
                body += " \(driver)."
            }
            return (String(localized: "Your Recovery is ready."), body)
        }

        /// Combined morning wake-up notification carrying BOTH Recovery and Sleep Score from the
        /// same `NativeBandScores` snapshot the Home rings render. Falls back to `copy(percent:hrvZ:)`
        /// when sleep performance is unavailable.
        static func morningCopy(percent: Int,
                                hrvZ: Double?,
                                sleepPerformance: Double?,
                                asleepMinutes: Double?) -> (title: String, body: String) {
            guard let sleepPerformance, sleepPerformance.isFinite, sleepPerformance > 0 else {
                return copy(percent: percent, hrvZ: hrvZ)
            }
            let zone = zoneWord(percent: percent)
            let sleepPct = displayedPercent(sleepPerformance)
            var sleepPart = "Sleep \(sleepPct)%"
            if let asleepMinutes, asleepMinutes.isFinite, asleepMinutes > 0 {
                let total = Int(asleepMinutes.rounded())
                let h = total / 60
                let m = total % 60
                let dur = h > 0 ? "\(h)h \(m)m" : "\(m)m"
                sleepPart += " (\(dur))"
            }
            var body = "Recovery \(percent)% (\(zone)) · \(sleepPart)."
            if let driver = driverLine(hrvZ: hrvZ) {
                body += " \(driver)."
            }
            return (String(localized: "Morning Recovery & Sleep"), body)
        }
    }

    /// Ask up front (called when the user enables the toggle) so the system dialog appears at a
    /// predictable moment, not on the first post-wake analysis pass. BatteryNotifier idiom.
    static func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Run the policy against today's NativeBandScores recovery + sleep performance and post at most
    /// once per day. All figures come from the same NativeBandScores snapshot the Home rings read —
    /// never a carried prior-day row. The persisted day marker advances only after an authorized post.
    static func onDayUpdate(day: String,
                            recovery: Double?,
                            hrvZ: Double?,
                            sleepPerformance: Double? = nil,
                            asleepMinutes: Double? = nil,
                            isMainSleep: Bool,
                            sleepEnded: Bool,
                            enabled: Bool) {
        let d = UserDefaults.standard
        guard RecoveryReadyPolicy.shouldNotify(enabled: enabled,
                                               recovery: recovery,
                                               isMainSleep: isMainSleep,
                                               sleepEnded: sleepEnded,
                                               lastNotifiedDay: d.string(forKey: lastDayKey),
                                               today: day),
              let recovery else { return }
        let percent = RecoveryReadyPolicy.displayedPercent(recovery)
        let copy = RecoveryReadyPolicy.morningCopy(
            percent: percent,
            hrvZ: hrvZ,
            sleepPerformance: sleepPerformance,
            asleepMinutes: asleepMinutes)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = copy.title
            content.body = copy.body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "recovery-ready", content: content, trigger: nil))
            UserDefaults.standard.set(day, forKey: lastDayKey)
        }
    }
}
