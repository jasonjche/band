import SwiftUI
import Combine
import StrandDesign
import StrandAnalytics
import WhoopProtocol
import WhoopStore

struct NativeActiveWorkoutState: Codable, Equatable, Identifiable {
    var sport: String
    var startTs: Int
    var trackRoute: Bool
    var strainTargetEnabled: Bool
    var pausedAtTs: Int?
    var pausedDuration: TimeInterval
    var samples: [HRSample]

    var id: Int { startTs }
    var startedAt: Date { Date(timeIntervalSince1970: TimeInterval(startTs)) }
    var pausedAt: Date? { pausedAtTs.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var isPaused: Bool { pausedAtTs != nil }

    static let defaultsKey = "native.activeWorkout.v1"
    static let minimumDuration: TimeInterval = 60

    init(
        sport: String,
        startTs: Int,
        trackRoute: Bool = false,
        strainTargetEnabled: Bool = false,
        pausedAtTs: Int? = nil,
        pausedDuration: TimeInterval = 0,
        samples: [HRSample] = []
    ) {
        self.sport = sport
        self.startTs = startTs
        self.trackRoute = trackRoute
        self.strainTargetEnabled = strainTargetEnabled
        self.pausedAtTs = pausedAtTs
        self.pausedDuration = pausedDuration
        self.samples = samples
    }

    static func shouldDiscard(elapsed: TimeInterval) -> Bool {
        elapsed < minimumDuration
    }

    static func elapsedClock(
        from start: Date,
        to now: Date,
        pausedAt: Date? = nil,
        pausedDuration: TimeInterval = 0
    ) -> String {
        let total = Int(NativeLiveActivityLogic.elapsed(
            start: start, now: now, pausedAt: pausedAt, pausedDuration: pausedDuration
        ))
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static func load(_ defaults: UserDefaults = .standard) -> NativeActiveWorkoutState? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(NativeActiveWorkoutState.self, from: data)
    }

    static func persist(_ state: NativeActiveWorkoutState, in defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }

    enum CodingKeys: String, CodingKey {
        case sport, startTs, trackRoute, strainTargetEnabled, pausedAtTs, pausedDuration, samples
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sport = try c.decode(String.self, forKey: .sport)
        startTs = try c.decode(Int.self, forKey: .startTs)
        trackRoute = try c.decodeIfPresent(Bool.self, forKey: .trackRoute) ?? false
        strainTargetEnabled = try c.decodeIfPresent(Bool.self, forKey: .strainTargetEnabled) ?? false
        pausedAtTs = try c.decodeIfPresent(Int.self, forKey: .pausedAtTs)
        pausedDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .pausedDuration) ?? 0
        samples = try c.decodeIfPresent([HRSample].self, forKey: .samples) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sport, forKey: .sport)
        try c.encode(startTs, forKey: .startTs)
        try c.encode(trackRoute, forKey: .trackRoute)
        try c.encode(strainTargetEnabled, forKey: .strainTargetEnabled)
        try c.encodeIfPresent(pausedAtTs, forKey: .pausedAtTs)
        try c.encode(pausedDuration, forKey: .pausedDuration)
        try c.encode(samples, forKey: .samples)
    }
}

/// Snapshot-friendly live overview: strain ring, HR + zone bar, stats, pause/end.
struct NativeActiveWorkoutScreen: View {
    var snapshot: NativeActiveWorkoutSnapshot
    var clockAnchor: NativeWorkoutClockAnchor? = nil
    var onMinimize: (() -> Void)? = nil
    var onPause: () -> Void
    var onEnd: () -> Void
    @Binding var selectedTab: Int
    @Environment(\.nativeStyle) private var style
    @Environment(\.scenePhase) private var scenePhase

    init(
        snapshot: NativeActiveWorkoutSnapshot,
        clockAnchor: NativeWorkoutClockAnchor? = nil,
        selectedTab: Binding<Int> = .constant(0),
        onMinimize: (() -> Void)? = nil,
        onPause: @escaping () -> Void,
        onEnd: @escaping () -> Void
    ) {
        self.snapshot = snapshot
        self.clockAnchor = clockAnchor
        self._selectedTab = selectedTab
        self.onMinimize = onMinimize
        self.onPause = onPause
        self.onEnd = onEnd
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if snapshot.isRecovery && !snapshot.showsMap {
                overview
            } else {
                TabView(selection: $selectedTab) {
                    overview
                        .tabItem { Text("Overview") }
                        .tag(0)
                    if !snapshot.isRecovery {
                        heartPage
                            .tabItem { Text("Heart rate") }
                            .tag(1)
                    }
                    if snapshot.showsMap {
                        mapPage
                            .tabItem { Text("Map") }
                            .tag(2)
                    }
                }
                #if os(iOS)
                .tabViewStyle(.page(indexDisplayMode: .automatic))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
                #endif
            }
            controls
        }
        .background(NativePageFill().ignoresSafeArea())
        .navigationTitle(snapshot.sport)
        .modifier(NativeInlineTitle())
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let onMinimize {
                Button(action: onMinimize) {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Minimize activity")
            }
            Text(snapshot.sport.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if let clockAnchor {
                NativeWorkoutClockText(anchor: clockAnchor, fallbackText: snapshot.elapsed)
                    .font(NativePaint.number(22, style: style))
                    .accessibilityLabel("Elapsed time")
            } else {
                Text(snapshot.elapsed)
                    .font(NativePaint.number(22, style: style))
                    .monospacedDigit()
                    .accessibilityLabel("Elapsed time")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var overview: some View {
        NativeActiveWorkoutOverview(snapshot: snapshot, clockAnchor: clockAnchor)
    }

    private var heartPage: some View {
        NativeActiveWorkoutHeartPage(points: snapshot.hrPoints, zoneSet: snapshot.zoneSet)
            .padding(16)
    }

    private var mapPage: some View {
        NativeActiveWorkoutMapPage(
            points: snapshot.route,
            distanceText: snapshot.distanceText,
            paceText: snapshot.paceText,
            renderMap: selectedTab == 2 && scenePhase == .active
        )
        .padding(16)
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Button(snapshot.isPaused ? "Resume" : "Pause", action: onPause)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
            Button("End", action: onEnd)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
        }
        .padding(20)
    }
}

struct NativeActiveWorkoutOverview: View {
    var snapshot: NativeActiveWorkoutSnapshot
    var clockAnchor: NativeWorkoutClockAnchor? = nil
    @Environment(\.nativeStyle) private var style

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                if snapshot.isRecovery {
                    recoveryHero
                } else {
                    strainRing
                }
                hrBlock
                if !snapshot.isRecovery {
                    statsRow
                }
                if snapshot.showsDistancePace, let distance = snapshot.distanceText {
                    distanceRow(distance)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
        }
    }

    private var strainRing: some View {
        VStack(spacing: 8) {
            NativeRing(
                fraction: snapshot.strainFraction,
                tint: NativePaint.strain(style),
                value: snapshot.strainText,
                caption: "Activity Strain",
                diameter: 196,
                targetFraction: snapshot.targetFraction
            )
            Text(snapshot.strainBand.uppercased())
                .font(style == .whoop ? NativeTokens.whoopCaps(11) : .subheadline.weight(.semibold))
                .tracking(style == .whoop ? NativeTokens.whoopCapsTracking : 0.4)
                .foregroundStyle(style == .whoop ? NativeTokens.whoopLabel : Color.secondary)
                .accessibilityLabel(snapshot.strainBand)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Activity strain \(snapshot.strainText), \(snapshot.strainBand)"
        )
    }

    private var recoveryHero: some View {
        VStack(spacing: 4) {
            if let clockAnchor {
                NativeWorkoutClockText(anchor: clockAnchor, fallbackText: snapshot.elapsed)
                    .font(NativePaint.number(56, style: style))
            } else {
                Text(snapshot.elapsed)
                    .font(NativePaint.number(56, style: style))
                    .monospacedDigit()
            }
            Text("Duration")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    private var hrBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Heart Rate")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(snapshot.bpm.map { "\($0)" } ?? "—")
                    .font(NativePaint.number(44, style: style))
                    .monospacedDigit()
                    .foregroundStyle(NativeTokens.hrZone(snapshot.zone))
                Text("BPM")
                    .font(.headline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            if let zones = snapshot.zoneSet?.zones, zones.count >= 5 {
                NativeHRZoneBar(zones: zones, current: snapshot.zone)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            snapshot.bpm.map { "Heart rate \($0) BPM, Zone \(snapshot.zone)" } ?? "No heart rate"
        )
    }

    private var statsRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                NativeLiveStat(
                    symbol: "heart.fill",
                    title: "Avg HR",
                    value: snapshot.avgHr.map { "\($0)" } ?? "—"
                )
                NativeLiveStat(
                    symbol: "heart",
                    title: "Max HR",
                    value: snapshot.maxHr.map { "\($0)" } ?? "—"
                )
                NativeLiveStat(
                    symbol: "flame.fill",
                    title: "Calories",
                    value: snapshot.caloriesText
                )
            }
            .frame(maxWidth: .infinity)
            if let hint = snapshot.caloriesHint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func distanceRow(_ distance: String) -> some View {
        HStack(spacing: 12) {
            NativeLiveStat(
                symbol: "point.topleft.down.to.point.bottomright.curvepath",
                title: "Distance",
                value: distance
            )
            NativeLiveStat(
                symbol: "speedometer",
                title: "Pace",
                value: snapshot.paceText ?? "—"
            )
        }
        .frame(maxWidth: .infinity)
    }
}

struct NativeHRZoneBar: View {
    var zones: [HRZone]
    var current: Int

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(zones, id: \.number) { zone in
                    Capsule()
                        .fill(NativeTokens.hrZone(zone.number).opacity(current == zone.number ? 1 : 0.35))
                        .frame(height: 6)
                        .overlay(alignment: .leading) {
                            if current == zone.number {
                                Circle()
                                    .fill(Color.primary)
                                    .frame(width: 10, height: 10)
                                    .offset(x: -2)
                            }
                        }
                }
            }
            HStack {
                ForEach(zones, id: \.number) { zone in
                    Text(NativeLiveActivityLogic.zoneBarLabel(zone))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct NativeLiveStat: View {
    var symbol: String
    var title: String
    var value: String
    @Environment(\.nativeStyle) private var style

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(value)
                .font(NativePaint.number(22, style: style))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(value)")
    }
}

struct NativeActiveWorkoutHeartPage: View {
    var points: [NativeHourPoint]
    var zoneSet: HRZoneSet?

    var body: some View {
        Group {
            if points.count >= 2 {
                NativeActivityHRChart(points: points, zoneSet: zoneSet)
            } else {
                NativeEmptyState(text: "Heart rate builds as you go", symbol: "heart")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NativeActiveWorkoutMapPage: View {
    var points: [RouteMath.LatLng]
    var distanceText: String?
    var paceText: String?
    /// True only when the Map tab is selected AND the app is foregrounded, so Metal MapKit never
    /// renders in the background or while the wearer is on Overview / Heart Rate.
    var renderMap: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let distanceText {
                HStack {
                    Text(distanceText)
                        .font(.headline.monospacedDigit())
                    Spacer()
                    if let paceText {
                        Text(paceText)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !renderMap {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if points.count >= 2 {
                NativeActivityRouteMap(points: points, isLive: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: NativeChrome.cardRadius, style: .continuous))
            } else {
                NativeEmptyState(text: "Waiting for GPS", symbol: "location")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Live workout screen backed by the app-root `NativeWorkoutSessionController`.
///
/// The elapsed clock ticks inside a tiny `NativeWorkoutClockText` leaf rather than wrapping the
/// whole screen in a 1-second `TimelineView`, and the MapKit view mounts only while the Map tab
/// is selected in the foreground. Minimizing keeps the workout, GPS, lightweight HR, and Lock
/// Screen Live Activity running seamlessly.
struct NativeActiveWorkoutView: View {
    @EnvironmentObject private var workoutSession: NativeWorkoutSessionController
    @State private var confirmingEnd = false
    @State private var selectedTab = 0

    var body: some View {
        Group {
            if let snap = workoutSession.makeSnapshot(includeRoute: selectedTab == 2),
               let anchor = workoutSession.clockAnchor {
                NativeActiveWorkoutScreen(
                    snapshot: snap,
                    clockAnchor: anchor,
                    selectedTab: $selectedTab,
                    onMinimize: { workoutSession.minimize() },
                    onPause: { workoutSession.togglePause() },
                    onEnd: { confirmingEnd = true }
                )
            } else {
                Color.clear
            }
        }
        .confirmationDialog("End activity?", isPresented: $confirmingEnd, titleVisibility: .visible) {
            Button("Save") { Task { await workoutSession.finish(discard: false) } }
            Button("Discard", role: .destructive) { Task { await workoutSession.finish(discard: true) } }
            Button("Resume", role: .cancel) {}
        }
        .nativeStyleBridge()
        .interactiveDismissDisabled()
        .modifier(NativeTargetHaptic(trigger: workoutSession.targetHapticCount))
    }
}

private struct NativeTargetHaptic: ViewModifier {
    var trigger: Int
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content.sensoryFeedback(.success, trigger: trigger)
        } else {
            content
        }
    }
}
