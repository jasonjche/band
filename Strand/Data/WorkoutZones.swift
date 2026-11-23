import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore

// MARK: - Per-workout HR zones
//
// `zonesJSON` is the HR-zone-percentage object from either WHOOP CSV import or on-device
// time-in-zone binning (WhoopImporter and on-device encoders write "z1"…"z5"; the Android
// importer writes "zone1"…"zone5" for the same data — tolerate both so a cache moved between
// platforms still renders). Values are 0–100 percent of the workout's duration and may sum
// to less than 100 (time below zone 1 is not exported).
enum WorkoutZones {

    /// Z1…Z5 percentages (0–100) for one workout, or nil when the row carries no usable zone data.
    static func percents(_ zonesJSON: String?) -> [Double]? {
        guard let zonesJSON,
              let data = zonesJSON.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let p = (1...5).map { i -> Double in
            let v = (obj["z\(i)"] ?? obj["zone\(i)"]) as? NSNumber
            return min(max(v?.doubleValue ?? 0, 0), 100)
        }
        return p.contains(where: { $0 > 0 }) ? p : nil
    }

    /// Z1…Z5 percentages (0–100) computed from an HR sample stream against `zoneSet`.
    /// Returns nil when there are no samples or total counted duration is non-positive.
    static func percents(from samples: [HRSample], zoneSet: HRZoneSet) -> [Double]? {
        guard !samples.isEmpty else { return nil }
        let tiz = HRZones.timeInZone(samples, zoneSet: zoneSet)
        let total = tiz.total
        guard total > 0 else { return nil }
        return tiz.seconds.map { $0 / total * 100.0 }
    }

    /// Encode Z1…Z5 percentages as `{"z1":…,"z5":…}` JSON, or nil when all zones are 0.
    static func encode(percents: [Double]) -> String? {
        guard percents.count == 5 else { return nil }
        var dict: [String: Double] = [:]
        for i in 0..<5 {
            let clamped = min(max(percents[i], 0), 100)
            let rounded = (clamped * 100).rounded() / 100
            if rounded > 0 { dict["z\(i + 1)"] = rounded }
        }
        guard !dict.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return json
    }

    /// Bin HR samples against `zoneSet` and encode Z1…Z5 percentages as `zonesJSON`.
    /// Returns nil when no usable samples exist or all samples sit below Zone 1.
    static func encode(from samples: [HRSample], zoneSet: HRZoneSet) -> String? {
        guard let pcts = percents(from: samples, zoneSet: zoneSet) else { return nil }
        return encode(percents: pcts)
    }

    /// Encode SQLite-aggregated zone sample counts as `zonesJSON`, or nil when empty/all-Zone-0.
    static func encode(counts: HRZoneCounts) -> String? {
        guard counts.n > 0 else { return nil }
        let total = Double(counts.n)
        let pcts = [counts.z1, counts.z2, counts.z3, counts.z4, counts.z5].map {
            Double($0) / total * 100.0
        }
        return encode(percents: pcts)
    }

    /// Duration-weighted zone minutes across rows. Mirrors the daily-metric derivation in
    /// WhoopImporter (duration-minutes × pct ÷ 100). APPROXIMATE: an on-device aggregate of
    /// the imported per-workout percentages, not a WHOOP-computed figure.
    struct Summary {
        let minutes: [Double]          // index 0 = Z1 … 4 = Z5
        let sessionsWithZones: Int
        var totalMinutes: Double { minutes.reduce(0, +) }
    }

    static func summary(from rows: [WorkoutRow]) -> Summary? {
        var mins = [Double](repeating: 0, count: 5)
        var n = 0
        for r in rows {
            guard let p = percents(r.zonesJSON) else { continue }
            let durMin = (r.durationS ?? Double(r.endTs - r.startTs)) / 60.0
            guard durMin > 0 else { continue }
            for i in 0..<5 { mins[i] += durMin * p[i] / 100.0 }
            n += 1
        }
        guard n > 0, mins.reduce(0, +) > 0 else { return nil }
        return Summary(minutes: mins, sessionsWithZones: n)
    }
}
