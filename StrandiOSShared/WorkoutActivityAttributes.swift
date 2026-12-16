#if os(iOS)
import Foundation
import ActivityKit

/// Live Activity attributes for an ongoing Band workout (Lock Screen + Dynamic Island).
///
/// Shared between `NOOPiOS` (which starts/updates/ends it) and `NOOPiOSWidgets` (which renders it).
/// The elapsed clock ticks natively client-side from `timerStart` via `Text(timerInterval:)` while
/// running, so the app never wakes or pushes once a second to animate the timer.
public struct WorkoutActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var sport: String
        public var symbol: String
        public var isPaused: Bool
        public var isRecovery: Bool
        /// Effective start date (`startedAt + pausedDuration`) so `Text(timerInterval:)` counts
        /// active elapsed time client-side without per-second pushes.
        public var timerStart: Date
        /// Pre-formatted frozen elapsed time shown while `isPaused` is true (e.g. "0:24:15").
        public var pausedElapsedText: String?
        public var bpm: Int?
        /// Current heart-rate zone (1–5), or 0 when HR / zones are unavailable.
        public var hrZone: Int
        public var strainText: String?
        public var distanceText: String?
        public var paceText: String?

        public init(
            sport: String,
            symbol: String,
            isPaused: Bool,
            isRecovery: Bool,
            timerStart: Date,
            pausedElapsedText: String? = nil,
            bpm: Int? = nil,
            hrZone: Int = 0,
            strainText: String? = nil,
            distanceText: String? = nil,
            paceText: String? = nil
        ) {
            self.sport = sport
            self.symbol = symbol
            self.isPaused = isPaused
            self.isRecovery = isRecovery
            self.timerStart = timerStart
            self.pausedElapsedText = pausedElapsedText
            self.bpm = bpm
            self.hrZone = hrZone
            self.strainText = strainText
            self.distanceText = distanceText
            self.paceText = paceText
        }
    }

    public var startTs: Int

    public init(startTs: Int) {
        self.startTs = startTs
    }
}
#endif
