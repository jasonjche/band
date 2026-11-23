import XCTest
import StrandAnalytics
import WhoopProtocol
import WhoopStore
@testable import Strand

/// Pins the Workouts HR-zone card's parsing/aggregation to the real stored shapes:
/// the macOS importer/backfill write {"z1".."z5"}, the Android importer writes
/// {"zone1".."zone5"} for the same data — both must parse so a cache moved between
/// platforms still renders. Mirrors the Android WorkoutZonesTest case-for-case.
final class WorkoutZonesTests: XCTestCase {

    func testParsesMacKeyShape() {
        XCTAssertEqual(WorkoutZones.percents(#"{"z1":12.5,"z5":4.5}"#), [12.5, 0, 0, 0, 4.5])
    }

    func testParsesAndroidKeyShape() {
        XCTAssertEqual(WorkoutZones.percents(#"{"zone1":10,"zone2":20,"zone3":30,"zone4":25,"zone5":15}"#),
                       [10, 20, 30, 25, 15])
    }

    func testRejectsNilEmptyAndAllZero() {
        XCTAssertNil(WorkoutZones.percents(nil))
        XCTAssertNil(WorkoutZones.percents("{}"))
        XCTAssertNil(WorkoutZones.percents(#"{"z1":0}"#))
        XCTAssertNil(WorkoutZones.percents("not json"))
    }

    func testSummaryIsDurationWeighted() {
        func row(_ start: Int, _ durS: Double, _ zones: String?) -> WorkoutRow {
            WorkoutRow(startTs: start, endTs: start + Int(durS), sport: "Running", source: "whoop",
                       durationS: durS, energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil,
                       distanceM: nil, zonesJSON: zones, notes: nil, steps: nil)
        }
        let s = WorkoutZones.summary(from: [
            row(0, 3600, #"{"z1":100}"#),          // 60 min all Z1
            row(10_000, 1800, #"{"zone5":100}"#),  // 30 min all Z5 (Android key shape)
            row(20_000, 1800, nil),                // no zones — excluded from the count
        ])
        XCTAssertEqual(s?.sessionsWithZones, 2)
        XCTAssertEqual(s?.minutes[0] ?? 0, 60, accuracy: 1e-9)
        XCTAssertEqual(s?.minutes[4] ?? 0, 30, accuracy: 1e-9)
        XCTAssertEqual(s?.totalMinutes ?? 0, 90, accuracy: 1e-9)
    }

    func testEncodeFromSamplesRoundTripsAndFeedsZoneMinutes() throws {
        // Max 200, RHR 60 → HRR 140 → Z1 116+, Z2 145+, Z3 159+, Z4 173+, Z5 187+.
        let zoneSet = HRZones.zones(maxHR: 200, restingHR: 60)
        let t0 = 1_700_000_000
        // 10 samples at 1 s spacing: 6 in Z2 (150 bpm), 4 in Z4 (175 bpm) → 60% Z2, 40% Z4.
        let samples = (0..<6).map { HRSample(ts: t0 + $0, bpm: 150) }
            + (6..<10).map { HRSample(ts: t0 + $0, bpm: 175) }
        let json = try XCTUnwrap(WorkoutZones.encode(from: samples, zoneSet: zoneSet))
        let parsed = try XCTUnwrap(WorkoutZones.percents(json))
        XCTAssertEqual(parsed[1], 60, accuracy: 0.1)
        XCTAssertEqual(parsed[3], 40, accuracy: 0.1)

        let workout = WorkoutRow(
            startTs: t0, endTs: t0 + 600, sport: "Running", source: "manual",
            durationS: 600, energyKcal: nil, avgHr: 160, maxHr: 175, strain: 8,
            distanceM: nil, zonesJSON: json, notes: nil, steps: nil
        )
        XCTAssertEqual(NativeDay.zoneMinutes([workout], zones: 0..<3) ?? -1, 6.0, accuracy: 0.05)
        XCTAssertEqual(NativeDay.zoneMinutes([workout], zones: 3..<5) ?? -1, 4.0, accuracy: 0.05)

        // All samples below Zone 1 return nil instead of an empty JSON object.
        let belowZ1 = (0..<10).map { HRSample(ts: t0 + $0, bpm: 75) }
        XCTAssertNil(WorkoutZones.encode(from: belowZ1, zoneSet: zoneSet))
    }

    @MainActor
    func testRepositoryReconcilesMissingZonesFromStrapSamples() async throws {
        let store = try await WhoopStore.inMemory()
        let deviceId = "whoop-test"
        let now = Int(Date().timeIntervalSince1970)
        let start = now - 3600
        let end = start + 600

        // 10 minutes of 1 Hz HR in Zone 2 (150 bpm) for a manual workout saved with zonesJSON == nil.
        let samples = (0..<600).map { HRSample(ts: start + $0, bpm: 150) }
        try await store.insert(Streams(hr: samples), deviceId: deviceId)

        let cardio = WorkoutRow(
            startTs: start, endTs: end, sport: "Running", source: "manual",
            durationS: 600, energyKcal: 80, avgHr: 150, maxHr: 150, strain: 12,
            distanceM: nil, zonesJSON: nil, notes: nil, steps: nil
        )
        let recovery = WorkoutRow(
            startTs: end + 60, endTs: end + 660, sport: "Sauna", source: "manual",
            durationS: 600, energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil,
            distanceM: nil, zonesJSON: nil, notes: nil, steps: nil
        )
        let recoverySamples = (0..<600).map { HRSample(ts: end + 60 + $0, bpm: 130) }
        try await store.insert(Streams(hr: recoverySamples), deviceId: deviceId)

        let appleStart = end + 1200
        let appleEnd = appleStart + 600
        let appleSamples = (0..<600).map { HRSample(ts: appleStart + $0, bpm: 180) }
        try await store.insert(Streams(hr: appleSamples), deviceId: deviceId)
        let appleWorkout = WorkoutRow(
            startTs: appleStart, endTs: appleEnd, sport: "Cycling", source: "apple-health",
            durationS: 600, energyKcal: 120, avgHr: 180, maxHr: 180, strain: 18,
            distanceM: nil, zonesJSON: nil, notes: nil, steps: nil
        )

        _ = try await store.upsertWorkouts([cardio, recovery], deviceId: deviceId)
        _ = try await store.upsertWorkouts([appleWorkout], deviceId: "apple-health")

        let repo = Repository(deviceId: deviceId)
        repo.setStoreForTesting(store)
        repo.strainProfile = Repository.StrainProfile(hrMax: 200, sex: "male")

        let rows = await repo.workoutRows(days: 7)
        let run = try XCTUnwrap(rows.first { $0.sport == "Running" })
        let sauna = try XCTUnwrap(rows.first { $0.sport == "Sauna" })
        let cycle = try XCTUnwrap(rows.first { $0.sport == "Cycling" })

        XCTAssertNotNil(WorkoutZones.percents(run.zonesJSON))
        XCTAssertEqual(NativeDay.zoneMinutes([run], zones: 0..<3) ?? -1, 10.0, accuracy: 0.1)
        XCTAssertNil(sauna.zonesJSON, "recovery sports must not receive HR zone minutes")
        XCTAssertNotNil(WorkoutZones.percents(cycle.zonesJSON))
        XCTAssertEqual(NativeDay.zoneMinutes([cycle], zones: 3..<5) ?? -1, 10.0, accuracy: 0.1)
    }
}
