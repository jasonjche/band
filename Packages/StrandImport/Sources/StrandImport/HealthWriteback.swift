import Foundation
import WhoopProtocol

/// Pure mapping from NOOP's persisted sleep-stage JSON to the interval list the iOS HealthKit
/// write-back turns into `sleepAnalysis` category samples. Lives here (not in the app target) so
/// the parsing/clamping logic is covered by `swift test` — HealthKit itself can't be unit-tested.
public enum HealthWriteback {

    /// A HealthKit-agnostic sleep stage. The bridge maps these onto `HKCategoryValueSleepAnalysis`
    /// (`awake → .awake`, `light → .asleepCore`, `deep → .asleepDeep`, `rem → .asleepREM`,
    /// `unspecified → .asleepUnspecified` — the honest block for a fragment whose `stagesJSON`
    /// carries no timing).
    public enum StageKind: String, Equatable {
        case awake, light, deep, rem, unspecified
    }

    public struct StageInterval: Equatable {
        public let start: Int   // unix seconds
        public let end: Int     // unix seconds, > start
        public let kind: StageKind
        public init(start: Int, end: Int, kind: StageKind) {
            self.start = start; self.end = end; self.kind = kind
        }
    }

    /// Decode a session's `stagesJSON` into clamped stage intervals for HealthKit.
    ///
    /// Only the on-device SleepStager segment shape (`[{"start","end","stage"}]`, unix seconds)
    /// carries timing, so only it yields intervals. The two aggregate shapes NOOP has also
    /// persisted (`{"deep":min,…}` and `[{"stage","min"}]` — see `WhoopCsvExporter.stageMinutes`)
    /// have no placement information; fabricating positions for them would write fiction into
    /// Health, so they return `[]` and the caller falls back to one `.asleepUnspecified` block.
    ///
    /// Normalization: the stager labels awake as `"wake"`, importers as `"awake"` — both map to
    /// `.awake`. Unknown labels are dropped. Segments are clamped to `[sessionStart, sessionEnd]`
    /// and zero/negative-length segments (before or after clamping) are dropped.
    public static func stageIntervals(stagesJSON: String?,
                                      sessionStart: Int,
                                      sessionEnd: Int) -> [StageInterval] {
        guard sessionEnd > sessionStart,
              let stagesJSON, let data = stagesJSON.data(using: .utf8),
              let segments = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return [] }
        var out: [StageInterval] = []
        for seg in segments {
            // Aggregate shape ([{"stage","min"}]) has no start/end — bail to the no-timing path
            // for the WHOLE session rather than emit a partial mix.
            guard let rawStart = intValue(seg["start"]), let rawEnd = intValue(seg["end"]) else {
                return []
            }
            guard let stage = (seg["stage"] as? String)?.lowercased() else { continue }
            let kind: StageKind?
            switch stage {
            case "wake", "awake": kind = .awake
            case "light":         kind = .light
            case "deep":          kind = .deep
            case "rem":           kind = .rem
            default:              kind = nil
            }
            guard let kind else { continue }
            let start = max(rawStart, sessionStart)
            let end = min(rawEnd, sessionEnd)
            guard end > start else { continue }
            out.append(StageInterval(start: start, end: end, kind: kind))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// JSON numbers arrive as Int, Double, or NSNumber depending on the writer; accept all.
    private static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let d as Double: return Int(d)
        default: return nil
        }
    }

    // MARK: - Merged nights (#364)

    /// One stored sleep fragment, as the write-back sees it: the immutable detected key (`startTs`),
    /// the edited onset when present (`effectiveStartTs` — drives the span, never the key, #318),
    /// the wake, and the persisted stage JSON.
    public struct SleepFragment: Equatable {
        public let startTs: Int
        public let effectiveStartTs: Int
        public let endTs: Int
        public let stagesJSON: String?
        public init(startTs: Int, effectiveStartTs: Int, endTs: Int, stagesJSON: String?) {
            self.startTs = startTs; self.effectiveStartTs = effectiveStartTs
            self.endTs = endTs; self.stagesJSON = stagesJSON
        }
    }

    /// One bridged night, folded for the write-back: the `.inBed` span, the merged stage timeline,
    /// the representative dedup key, and the COMPLETE per-fragment key set for deletion.
    public struct MergedSleepEntry: Equatable {
        /// The group's dedup key: the EARLIEST fragment's immutable detected `startTs` (a user edit
        /// moves the span via `effectiveStartTs`, never this key, so the entry keeps its identity).
        public let keyStartTs: Int
        /// Earliest edited onset → latest wake across the group: the one `.inBed` span.
        public let spanStart: Int
        public let spanEnd: Int
        /// The fragments' stage intervals in time order — a fragment with no decodable timing
        /// contributes one honest `.unspecified` block over its own window — with every
        /// inter-fragment seam as an explicit `.awake` interval.
        public let intervals: [StageInterval]
        /// EVERY fragment's immutable `startTs`, ascending. The delete predicate must carry all of
        /// them: a night previously exported as two entries would otherwise orphan the absorbed
        /// fragment's old entry when it becomes one.
        public let allKeyStartTs: [Int]
        public init(keyStartTs: Int, spanStart: Int, spanEnd: Int,
                    intervals: [StageInterval], allKeyStartTs: [Int]) {
            self.keyStartTs = keyStartTs; self.spanStart = spanStart; self.spanEnd = spanEnd
            self.intervals = intervals; self.allKeyStartTs = allKeyStartTs
        }
    }

    /// Fold bridged night groups (#364) into write-back entries — one `.inBed` span per night with
    /// the mid-night wake seams as explicit `.awake` intervals, matching what the daily totals
    /// already score (#561/#777) and what Oura / Apple Watch write into Health. `groups` comes from
    /// `SleepStageTotals.bridgedNightGroups` (this package deliberately doesn't depend on the
    /// analytics package, so the grouping happens in the caller). Fragments are re-sorted by
    /// effective onset defensively; a zero/negative-length fragment contributes no interval but
    /// keeps its key in the delete set; a group with no positive span is skipped entirely.
    public static func mergedSleepPlan(groups: [[SleepFragment]]) -> [MergedSleepEntry] {
        var out: [MergedSleepEntry] = []
        for group in groups where !group.isEmpty {
            let frags = group.sorted { $0.effectiveStartTs < $1.effectiveStartTs }
            var intervals: [StageInterval] = []
            var prevEnd: Int? = nil
            var spanStart: Int? = nil
            for f in frags {
                guard f.endTs > f.effectiveStartTs else { continue }
                if spanStart == nil { spanStart = f.effectiveStartTs }
                if let p = prevEnd, f.effectiveStartTs > p {
                    intervals.append(StageInterval(start: p, end: f.effectiveStartTs, kind: .awake))
                }
                let stages = stageIntervals(stagesJSON: f.stagesJSON,
                                            sessionStart: f.effectiveStartTs, sessionEnd: f.endTs)
                if stages.isEmpty {
                    intervals.append(StageInterval(start: f.effectiveStartTs, end: f.endTs,
                                                   kind: .unspecified))
                } else {
                    intervals.append(contentsOf: stages)
                }
                prevEnd = max(prevEnd ?? f.endTs, f.endTs)
            }
            guard let start = spanStart, let end = prevEnd, end > start else { continue }
            out.append(MergedSleepEntry(
                keyStartTs: frags.map(\.startTs).min() ?? 0,
                spanStart: start,
                spanEnd: end,
                intervals: intervals,
                allKeyStartTs: frags.map(\.startTs).sorted()))
        }
        return out
    }

    // MARK: - Apple Health external UUID keys (#1503)

    /// The deterministic `HKMetadataKeyExternalUUID` for a NOOP-written Apple Health record.
    ///
    /// The key is a natural key — `noop:<kind>:<identity>` — with NO device-id segment. The previous
    /// scheme embedded the active strap id (`noop:<deviceId>:<kind>:<identity>`), which is NOT durable:
    /// a re-pair or serial-based identification changes it, and every record written under the old id
    /// becomes unreachable to the delete-then-write reconciliation (the delete predicate is built from
    /// the id that is active NOW). The stranded records stay in Apple Health permanently as duplicates.
    ///
    /// Dropping the id segment matches the Android twin (`HealthConnectWriter.clientRecordId` carries
    /// no device id — `noop-workout-<startTs>`) and makes the key mean what it is: a natural key over
    /// the record's own identity, stable across strap lifecycle changes.
    ///
    /// `kind` is the metric's `HKQuantityTypeIdentifier.rawValue` for vitals, `"sleep"` for sleep
    /// sessions, or `"workout"` for workouts. `identity` is the day key ("yyyy-MM-dd") for vitals or
    /// the unix-second start timestamp for sleep/workout.
    public static func appleHealthExternalUUID(kind: String, identity: String) -> String {
        "noop:\(kind):\(identity)"
    }

    /// The vitals key: `noop:<metricId>:<day>`.
    public static func appleHealthVitalKey(metricId: String, day: String) -> String {
        appleHealthExternalUUID(kind: metricId, identity: day)
    }

    /// How close to the newest heart rate a night may end and still be read as unfinished.
    public static let openNightMarginSeconds = 20 * 60

    /// How long after its end a night is final even with no newer heart rate, so a strap taken off at
    /// wake (charging, say) does not hold the night back indefinitely.
    public static let openNightMaxHoldSeconds = 2 * 3_600

    /// Whether a detected night may still be growing: it ends where the synced heart rate ends.
    ///
    /// A night is detected from whatever has synced so far, so a pass during the night ends it at the
    /// newest sample. That truncated night used to reach Apple Health like a finished one, and a reader
    /// took its end as the wake: a field night slept to 09:36 was in Health as ending 06:53, with vitals
    /// scored from the first six hours, until a later write-back replaced it. Holding a night whose end
    /// sits within `openNightMarginSeconds` of the newest heart rate keeps it out until the strap has
    /// seen the wearer awake; after `openNightMaxHoldSeconds` it is written regardless.
    public static func nightIsStillOpen(endTs: Int, newestHeartRateTs: Int, now: Int) -> Bool {
        newestHeartRateTs - endTs < openNightMarginSeconds && now - endTs < openNightMaxHoldSeconds
    }

    /// The sleep key: `noop:sleep:<startTs>`.
    public static func appleHealthSleepKey(startTs: Int) -> String {
        appleHealthExternalUUID(kind: "sleep", identity: "\(startTs)")
    }

    /// The prefix every workout key carries, without the identity.
    ///
    /// Exists so a reader can recognise one of our workouts in Health without reconstructing a key it
    /// does not know the timestamp for: the orphan reconciliation in `HealthKitBridge` matches on this
    /// to tell a workout WE wrote from one another app wrote, before deciding anything about it. Kept
    /// beside the key builder so the two cannot drift. (#2210)
    public static let appleHealthWorkoutKeyPrefix = "noop:workout:"

    /// The workout key: `noop:workout:<startTs>`.
    public static func appleHealthWorkoutKey(startTs: Int) -> String {
        appleHealthExternalUUID(kind: "workout", identity: "\(startTs)")
    }

    // MARK: - Workout heart-rate write-back

    /// Apple Watch workout HR cadence: about one quantity sample per 5 seconds.
    public static let workoutHeartRateIntervalSeconds = 5

    /// Custom metadata on workout-attached HR samples. Value is the workout key
    /// (`noop:workout:<startTs>`). Lets the delete path remove those samples in one
    /// source-scoped query without sweeping the 1-minute HR stream.
    public static let appleHealthWorkoutHeartRateMetadataKey = "noop.workoutHeartRate"

    /// Strap HR to attach to a Health workout: samples strictly inside `[startTs, endTs]`,
    /// sorted by time, deduped by timestamp (first wins), then downsampled to about one
    /// reading per `intervalSeconds`.
    ///
    /// Beats outside the closed workout window are dropped. Invalid bpm (outside 25...240)
    /// is dropped, matching the HealthKit read path. An empty or inverted window yields `[]`.
    public static func workoutHeartRateSamples(
        _ samples: [HRSample],
        startTs: Int,
        endTs: Int,
        intervalSeconds: Int = workoutHeartRateIntervalSeconds
    ) -> [HRSample] {
        guard endTs > startTs else { return [] }
        let interval = max(1, intervalSeconds)
        var byTs: [Int: HRSample] = [:]
        byTs.reserveCapacity(samples.count)
        for sample in samples {
            guard sample.ts >= startTs, sample.ts <= endTs else { continue }
            guard sample.bpm >= 25, sample.bpm <= 240 else { continue }
            if byTs[sample.ts] == nil { byTs[sample.ts] = sample }
        }
        let sorted = byTs.keys.sorted().compactMap { byTs[$0] }
        var out: [HRSample] = []
        out.reserveCapacity(min(sorted.count, 1 + (endTs - startTs) / interval))
        var nextTs = startTs
        for sample in sorted where sample.ts >= nextTs {
            out.append(sample)
            nextTs = sample.ts + interval
        }
        return out
    }

    // MARK: - #1503 stranded-records sweep completion tracking
    //
    // The one-off sweep that clears Apple Health records written under the OLD device-id-keyed
    // scheme must be PER-TYPE, not a single boolean. A single flag set unconditionally loses the
    // migration permanently when authorization is partial (sleep granted, workouts declined) or
    // when a `deleteObjects` call fails — both of which read as "already done" and leave the
    // stranded records unreachable forever. Per-type tracking lets an install that could not
    // complete the sweep finish it later, once the missing authorization arrives or the failing
    // delete succeeds on a retry.
    //
    // These pure helpers model the decision so it is unit-testable without HealthKit (HealthKit
    // itself can't run under `swift test`). The app-target migration (`HealthKitBridge`) loads the
    // already-swept set from UserDefaults, computes the types to attempt, attempts each delete, and
    // records only the types whose delete SUCCEEDED back into the swept set.

    /// The type ids that should be attempted this run: authorized for sharing but not yet swept.
    /// A type that was declined (absent from `authorized`) is never attempted and never marked
    /// swept, so a later grant still gets swept. A type whose delete failed (not in `swept`) is
    /// retried on the next write-back run.
    public static func strandedSweepPending(swept: Set<String>, authorized: Set<String>) -> Set<String> {
        authorized.subtracting(swept)
    }

    /// The new swept set after this run: the union of previously swept types and the types whose
    /// delete SUCCEEDED this run. A type whose delete threw (absent from `succeededThisRun`) is NOT
    /// marked swept, so it is retried next run rather than silently abandoned.
    public static func strandedSweepResult(swept: Set<String>, succeededThisRun: Set<String>) -> Set<String> {
        swept.union(succeededThisRun)
    }

    // MARK: - Incremental write-back fingerprinting (prevents healthd & Watch nano-sync write storms)

    /// Deterministic 64-bit FNV-1a hex digest. Stable across app launches (unlike Swift's random
    /// `Hasher`), used to detect whether a HealthKit write-back batch or chunk actually changed
    /// before issuing destructive `deleteObjects` + `save` mutations into `healthd`.
    public static func stableDigest(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    /// Compare a current `[key: digest]` map against the previously persisted map.
    /// Returns keys that are new or modified (`changed`) and keys that disappeared (`removed`).
    public static func diffDigests(
        current: [String: String],
        previous: [String: String]
    ) -> (changed: Set<String>, removed: Set<String>) {
        var changed = Set<String>()
        for (key, digest) in current where previous[key] != digest {
            changed.insert(key)
        }
        var removed = Set<String>()
        for key in previous.keys where current[key] == nil {
            removed.insert(key)
        }
        return (changed, removed)
    }

    /// Chunk size (seconds) for incremental 1-minute heart-rate write-back. 15 minutes bounds each
    /// steady-state rewrite to at most 15 HR samples instead of deleting/rewriting 48 hours (~2,880
    /// samples) on every BLE offload, cutting `healthd` SQLite churn and Watch nano-sync traffic by >99%.
    public static let hrChunkSeconds = 15 * 60

    /// One contiguous dirty HR range to delete and rewrite in Apple Health.
    public struct HeartRateDirtyRange: Equatable {
        /// Inclusive chunk start timestamp (unix seconds, aligned to `hrChunkSeconds`).
        public let deleteStartTs: Int
        /// Exclusive chunk end timestamp (unix seconds).
        public let deleteEndTs: Int
        /// The buckets belonging to this contiguous dirty range, sorted ascending by `ts`.
        public let buckets: [(ts: Int, bpm: Double)]

        public static func == (lhs: HeartRateDirtyRange, rhs: HeartRateDirtyRange) -> Bool {
            guard lhs.deleteStartTs == rhs.deleteStartTs,
                  lhs.deleteEndTs == rhs.deleteEndTs,
                  lhs.buckets.count == rhs.buckets.count else { return false }
            for i in lhs.buckets.indices {
                if lhs.buckets[i].ts != rhs.buckets[i].ts || lhs.buckets[i].bpm != rhs.buckets[i].bpm {
                    return false
                }
            }
            return true
        }
    }

    /// Result of diffing the current HR buckets against previously written 15-minute chunk digests.
    public struct HeartRateIncrementalPlan {
        /// Contiguous dirty ranges that actually changed and must be deleted + saved. Empty when no
        /// new or modified HR minutes landed (zero `healthd` writes).
        public let dirtyRanges: [HeartRateDirtyRange]
        /// Updated per-chunk digests (`"\(chunkStart)" -> digest`) to persist after saves succeed,
        /// pruned to chunks within `[retainFromTs, ∞)`.
        public let updatedDigests: [String: String]
    }

    /// Partition 1-minute HR buckets into fixed 15-minute chunks, compare each chunk's deterministic
    /// digest against `previousDigests`, and coalesce adjacent changed chunks into contiguous ranges.
    ///
    /// Handles both steady-state live streaming (only the active 15-minute chunk changes) and
    /// retroactive historical backfills (only the newly filled gap chunks change) without ever
    /// rewriting untouched hours or suffering sliding-window boundary churn.
    public static func planIncrementalHeartRateWrite(
        buckets: [(ts: Int, bpm: Double)],
        previousDigests: [String: String],
        retainFromTs: Int,
        chunkSeconds: Int = hrChunkSeconds
    ) -> HeartRateIncrementalPlan {
        let size = max(60, chunkSeconds)
        var byChunk: [Int: [(ts: Int, bpm: Double)]] = [:]
        for b in buckets {
            let chunkStart = (b.ts / size) * size
            byChunk[chunkStart, default: []].append(b)
        }
        var currentDigests: [String: String] = [:]
        currentDigests.reserveCapacity(byChunk.count)
        for (chunkStart, list) in byChunk {
            let sorted = list.sorted { $0.ts < $1.ts }
            byChunk[chunkStart] = sorted
            var raw = ""
            raw.reserveCapacity(sorted.count * 16)
            for item in sorted {
                let bpm10 = Int((item.bpm * 10.0).rounded())
                raw += "\(item.ts):\(bpm10);"
            }
            currentDigests[String(chunkStart)] = stableDigest(raw)
        }

        let dirtyChunkStarts = byChunk.keys.sorted().filter { chunkStart in
            let key = String(chunkStart)
            return previousDigests[key] != currentDigests[key]
        }

        var ranges: [HeartRateDirtyRange] = []
        for chunkStart in dirtyChunkStarts {
            guard let chunkBuckets = byChunk[chunkStart], !chunkBuckets.isEmpty else { continue }
            let chunkEnd = chunkStart + size
            if let last = ranges.last, last.deleteEndTs == chunkStart {
                ranges[ranges.count - 1] = HeartRateDirtyRange(
                    deleteStartTs: last.deleteStartTs,
                    deleteEndTs: chunkEnd,
                    buckets: last.buckets + chunkBuckets)
            } else {
                ranges.append(HeartRateDirtyRange(
                    deleteStartTs: chunkStart,
                    deleteEndTs: chunkEnd,
                    buckets: chunkBuckets))
            }
        }

        // Retain digests for chunks still inside the lookback window plus newly written chunks so
        // the dictionary stays bounded (~200 entries for 48h).
        var merged = previousDigests.filter { key, _ in
            guard let ts = Int(key) else { return false }
            return ts + size >= retainFromTs
        }
        for (k, v) in currentDigests {
            merged[k] = v
        }
        return HeartRateIncrementalPlan(dirtyRanges: ranges, updatedDigests: merged)
    }
}
