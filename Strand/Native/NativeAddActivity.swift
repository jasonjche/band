import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore

// Native add-activity flow: WHOOP's two actions (Start Activity / Add Past Activity),
// drawn with Apple List / Form / DatePicker. Sport names come only from WorkoutCatalog.

enum NativeAddActivityLogic {
    static let recentLimit = 5

    /// Catalogue keyed by `WorkoutSource.sportKey`, first match wins (same as `all.first(where:)`).
    static let sportsByKey: [String: WorkoutCatalog.Sport] = {
        var map: [String: WorkoutCatalog.Sport] = [:]
        map.reserveCapacity(WorkoutCatalog.all.count)
        for sport in WorkoutCatalog.all {
            let key = WorkoutSource.sportKey(sport.name)
            if map[key] == nil { map[key] = sport }
        }
        return map
    }()

    /// Most-used catalogue sports from stored workouts, top `limit`, count then recency.
    static func recentSports(from workouts: [WorkoutRow], limit: Int = recentLimit) -> [WorkoutCatalog.Sport] {
        var counts: [String: (count: Int, lastStart: Int)] = [:]
        for row in workouts {
            guard let sport = sportsByKey[WorkoutSource.sportKey(row.sport)] else {
                continue
            }
            let current = counts[sport.name] ?? (0, 0)
            counts[sport.name] = (current.count + 1, max(current.lastStart, row.startTs))
        }
        return counts
            .sorted { lhs, rhs in
                if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
                if lhs.value.lastStart != rhs.value.lastStart { return lhs.value.lastStart > rhs.value.lastStart }
                return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
            }
            .prefix(limit)
            .compactMap { WorkoutCatalog.sport(named: $0.key) }
    }

    /// Catalogue in A–Z order, optionally filtered by a case-insensitive name query.
    static func filteredSports(query: String, in sports: [WorkoutCatalog.Sport] = WorkoutCatalog.all) -> [WorkoutCatalog.Sport] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [WorkoutCatalog.Sport]
        if trimmed.isEmpty {
            base = sports
        } else {
            base = sports.filter { $0.name.range(of: trimmed, options: .caseInsensitive) != nil }
        }
        return base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Strain and Recovery groups, each A–Z, after the same search filter.
    static func groupedSports(query: String, in sports: [WorkoutCatalog.Sport] = WorkoutCatalog.all)
        -> (strain: [WorkoutCatalog.Sport], recovery: [WorkoutCatalog.Sport]) {
        let filtered = filteredSports(query: query, in: sports)
        return (
            filtered.filter { $0.category == .strain },
            filtered.filter { $0.category == .recovery }
        )
    }

    static func isSelected(_ sport: WorkoutCatalog.Sport, selected: String?) -> Bool {
        guard let selected, !selected.isEmpty else { return false }
        return WorkoutSource.sportKey(sport.name) == WorkoutSource.sportKey(selected)
    }

    static func durationLabel(from start: Date, to end: Date) -> String {
        let total = max(0, Int(end.timeIntervalSince(start)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return "\(hours) hr \(minutes) min"
        }
        return "\(minutes) min"
    }

    static func showsManualDistanceField(_ sport: String) -> Bool {
        NativeLiveActivityLogic.showsDistancePace(sport)
            || NativeLiveActivityLogic.usesPedometerDistance(sport)
    }

    static func formatEditableDistance(_ meters: Double?, imperial: Bool) -> String {
        guard let meters, meters.isFinite, meters > 0 else { return "" }
        let value = meters / (imperial ? 1609.344 : 1000.0)
        return String(format: "%.2f", value)
    }

    /// Parse optional manual distance input. Returns `(valid: true, meters: nil)` when empty,
    /// `(valid: true, meters: m)` for a valid positive distance, or `(valid: false, meters: nil)`
    /// for unparseable / out-of-range text so typos disable Save rather than silently dropping input.
    static func parseManualDistance(_ text: String, imperial: Bool) -> (valid: Bool, meters: Double?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if trimmed.isEmpty { return (true, nil) }
        guard let value = Double(trimmed), value.isFinite, value > 0 else { return (false, nil) }
        let meters = value * (imperial ? 1609.344 : 1000.0)
        guard meters <= 1_000_000 else { return (false, nil) }
        return (true, meters)
    }
}

enum NativeAddActivityRoute: Hashable {
    case startPicker
    case startSetup(String)
    case pastForm
}

/// Home + sheet: Start Activity, Add Past Activity, and a resume row when one is running.
struct NativeAddActivitySheet: View {
    var onSaved: () async -> Void

    @EnvironmentObject private var repo: Repository
    @EnvironmentObject private var intelligence: IntelligenceEngine
    @EnvironmentObject private var profile: ProfileStore
    @EnvironmentObject private var workoutSession: NativeWorkoutSessionController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nativeNavigationPath) private var homePath

    @State private var path = NavigationPath()
    @State private var workouts: [WorkoutRow] = []

    var body: some View {
        NavigationStack(path: $path) {
            menu
                .navigationTitle("Add Activity")
                .modifier(NativeInlineTitle())
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                .navigationDestination(for: NativeAddActivityRoute.self) { route in
                    switch route {
                    case .startPicker:
                        NativeSportPicker(
                            workouts: workouts,
                            selected: nil,
                            title: "Start Activity"
                        ) { sport in
                            path.append(NativeAddActivityRoute.startSetup(sport.name))
                        }
                    case .startSetup(let sport):
                        NativeStartActivityView(sport: sport, workouts: workouts) { trackRoute, strainTarget in
                            startLive(sport, trackRoute: trackRoute, strainTargetEnabled: strainTarget)
                        }
                    case .pastForm:
                        NativeAddPastActivityForm(
                            editing: nil,
                            workouts: workouts,
                            embedded: true,
                            onSave: { row, replacing in
                                Task { await persist(row, replacing: replacing) }
                            }
                        )
                    }
                }
        }
        .nativeStyleBridge()
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
        .task {
            workouts = await repo.workoutRows(days: 120)
        }
    }

    private var menu: some View {
        List {
            if let live = workoutSession.session {
                Section {
                    Button {
                        dismiss()
                        DispatchQueue.main.async { workoutSession.open() }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: live.isPaused ? "pause.circle.fill" : "timer")
                                .foregroundStyle(live.isPaused ? StrandPalette.metricAmber : NativeChrome.strain)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(live.isPaused ? "Activity paused" : "Ongoing activity")
                                Text(live.sport)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityLabel("Ongoing activity, \(live.sport)")
                }
            }
            Section {
                Button {
                    path.append(NativeAddActivityRoute.startPicker)
                } label: {
                    Label("Start Activity", systemImage: "play.circle.fill")
                }
                Button {
                    path.append(NativeAddActivityRoute.pastForm)
                } label: {
                    Label("Add Past Activity", systemImage: "clock")
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(NativePageFill())
        #endif
    }

    private func startLive(_ sport: String, trackRoute: Bool, strainTargetEnabled: Bool) {
        dismiss()
        // Start on the app-root controller after the Add sheet begins dismissing so the root
        // shell presents the full-screen workout cover cleanly without nested modal fragility.
        DispatchQueue.main.async {
            workoutSession.start(
                sport: sport,
                trackRoute: trackRoute,
                strainTargetEnabled: strainTargetEnabled
            )
        }
    }

    @MainActor
    private func persist(_ row: WorkoutRow, replacing: WorkoutRow?) async {
        await repo.saveManualWorkout(row, replacing: replacing)
        await intelligence.analyzeRecent()
        await onSaved()
        dismiss()
        homePath.wrappedValue.append(NativeActivityRoute(startTs: row.startTs))
    }
}

struct NativeSportPicker: View {
    var workouts: [WorkoutRow]
    var selected: String?
    var title: String = "Sport"
    var popsOnSelect: Bool = false
    var onSelect: (WorkoutCatalog.Sport) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var recents: [WorkoutCatalog.Sport]

    init(
        workouts: [WorkoutRow],
        selected: String?,
        title: String = "Sport",
        popsOnSelect: Bool = false,
        onSelect: @escaping (WorkoutCatalog.Sport) -> Void
    ) {
        self.workouts = workouts
        self.selected = selected
        self.title = title
        self.popsOnSelect = popsOnSelect
        self.onSelect = onSelect
        _recents = State(initialValue: NativeAddActivityLogic.recentSports(from: workouts))
    }

    private var groupedSports: (strain: [WorkoutCatalog.Sport], recovery: [WorkoutCatalog.Sport]) {
        NativeAddActivityLogic.groupedSports(query: query)
    }

    private var showRecent: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !recents.isEmpty
    }

    var body: some View {
        List {
            if showRecent {
                Section("Recent") {
                    ForEach(recents) { sport in
                        sportRow(sport)
                    }
                }
            }
            if !groupedSports.strain.isEmpty {
                Section("Activities") {
                    ForEach(groupedSports.strain) { sport in
                        sportRow(sport)
                    }
                }
            }
            if !groupedSports.recovery.isEmpty {
                Section("Recovery") {
                    ForEach(groupedSports.recovery) { sport in
                        sportRow(sport)
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationTitle(title)
        .modifier(NativeInlineTitle())
        .onChangeCompat(of: workouts) { rows in
            recents = NativeAddActivityLogic.recentSports(from: rows)
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(NativePageFill())
        #endif
    }

    private func sportRow(_ sport: WorkoutCatalog.Sport) -> some View {
        Button {
            onSelect(sport)
            if popsOnSelect { dismiss() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: sportSymbol(sport.name))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(sport.category == .recovery ? NativeChrome.sleep : NativeChrome.strain)
                    .frame(width: 28)
                Text(sport.name)
                    .foregroundStyle(.primary)
                Spacer()
                if NativeAddActivityLogic.isSelected(sport, selected: selected) {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sport.name)
        .accessibilityAddTraits(NativeAddActivityLogic.isSelected(sport, selected: selected) ? .isSelected : [])
    }
}

struct NativeAddPastActivityForm: View {
    var editing: WorkoutRow? = nil
    var workouts: [WorkoutRow] = []
    var onSave: (_ row: WorkoutRow, _ replacing: WorkoutRow?) -> Void
    var onDelete: (() -> Void)? = nil
    var embedded: Bool = false

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var repo: Repository
    @AppStorage(UnitPrefs.distanceSystemKey) private var distanceSystemRaw = UnitSystem.metric.rawValue
    @State private var sport: String
    @State private var start: Date
    @State private var end: Date
    @State private var distanceText: String
    @State private var hrSamples: [NativeAddActivityChartLogic.Sample] = []
    @State private var storedWorkouts: [WorkoutRow]
    @State private var hrLoadedDay: Int?
    @State private var confirmingDelete = false

    init(
        editing: WorkoutRow? = nil,
        workouts: [WorkoutRow] = [],
        embedded: Bool = false,
        onSave: @escaping (_ row: WorkoutRow, _ replacing: WorkoutRow?) -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        self.editing = editing
        self.workouts = workouts
        self.embedded = embedded
        self.onSave = onSave
        self.onDelete = onDelete
        let defaultEnd = Date()
        _start = State(initialValue: editing.map { Date(timeIntervalSince1970: TimeInterval($0.startTs)) }
                       ?? defaultEnd.addingTimeInterval(-45 * 60))
        _end = State(initialValue: editing.map { Date(timeIntervalSince1970: TimeInterval($0.endTs)) }
                     ?? defaultEnd)
        _sport = State(initialValue: editing.map { WorkoutSource.editableSport($0.sport) } ?? "")
        let isImperial = UserDefaults.standard.string(forKey: UnitPrefs.distanceSystemKey) != UnitSystem.metric.rawValue
        _distanceText = State(initialValue: NativeAddActivityLogic.formatEditableDistance(editing?.distanceM, imperial: isImperial))
        _storedWorkouts = State(initialValue: workouts)
    }

    var body: some View {
        Group {
            if embedded {
                form
            } else {
                NavigationStack { form }
            }
        }
        .nativeStyleBridge()
    }

    private var form: some View {
        Form {
            Section {
                NavigationLink {
                    NativeSportPicker(
                        workouts: workouts,
                        selected: sport,
                        title: "Sport",
                        popsOnSelect: true
                    ) { picked in
                        sport = picked.name
                    }
                } label: {
                    HStack {
                        Text("Sport")
                        Spacer()
                        if sport.isEmpty {
                            Text("Select")
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: sportSymbol(sport))
                                    .foregroundStyle(NativeChrome.strain)
                                Text(sport)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section {
                heartRateSection
            }
            Section {
                DatePicker("Start", selection: $start, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                NativeTimeWindowNudgeRow { minutes in
                    applyIndependent(start: start.addingTimeInterval(TimeInterval(minutes * 60)), end: end)
                }
                DatePicker("End", selection: $end, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                NativeTimeWindowNudgeRow { minutes in
                    applyIndependent(start: start, end: end.addingTimeInterval(TimeInterval(minutes * 60)))
                }
                HStack {
                    Text("Duration")
                    Spacer()
                    Text(NativeAddActivityLogic.durationLabel(from: start, to: end))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if NativeAddActivityLogic.showsManualDistanceField(sport) {
                    HStack {
                        Text("Distance")
                        Spacer()
                        TextField("Optional", text: $distanceText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(maxWidth: 110)
                        Text(isImperialDistance ? "mi" : "km")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if onDelete != nil {
                Section {
                    Button("Delete this activity", role: .destructive) { confirmingDelete = true }
                }
            }
        }
        .navigationTitle(editing == nil ? "Add Past Activity" : "Edit Activity")
        .modifier(NativeInlineTitle())
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(builtRow == nil)
            }
        }
        .task(id: dayKey) {
            await loadHeartRate(for: dayKey)
        }
        .alert("Delete this activity?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                onDelete?()
                dismiss()
            }
        } message: {
            Text("Removes this workout from your history.")
        }
        #if os(iOS)
        .scrollContentBackground(.hidden)
        .background(NativePageFill())
        #endif
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
    }

    @ViewBuilder private var heartRateSection: some View {
        if hrLoadedDay != dayKey {
            ProgressView()
                .frame(maxWidth: .infinity)
        } else if hrSamples.isEmpty {
            Text(NativeAddActivityChartLogic.emptyDayMessage)
                .foregroundStyle(.secondary)
        } else {
            NativeAddActivityDayChart(
                samples: hrSamples,
                windowStart: start,
                windowEnd: end,
                dayStart: dayStart,
                dayEnd: dayEnd,
                otherWorkouts: otherWorkouts,
                onMoveWindow: { proposedStart, proposedEnd in
                    start = proposedStart
                    end = proposedEnd
                }
            )
        }
    }

    private var dayStart: Date {
        NativeAddActivityChartLogic.dayBounds(for: start).start
    }

    private var dayEnd: Date {
        NativeAddActivityChartLogic.dayBounds(for: start).end
    }

    private var dayKey: Int {
        Int(dayStart.timeIntervalSince1970)
    }

    private var otherWorkouts: [NativeAddActivityChartLogic.WorkoutBand] {
        NativeAddActivityChartLogic.overlappingWorkouts(
            workouts: storedWorkouts,
            dayStart: dayKey,
            dayEnd: Int(dayEnd.timeIntervalSince1970),
            excludingStartTs: editing?.startTs
        )
    }

    @MainActor
    private func loadHeartRate(for key: Int) async {
        let from = key
        let to = Int(NativeAddActivityChartLogic.dayBounds(
            for: Date(timeIntervalSince1970: TimeInterval(key))
        ).end.timeIntervalSince1970)
        let buckets = await repo.hrSamples(
            from: from, to: to,
            bucketSeconds: NativeAddActivityChartLogic.bucketSeconds
        )
        let rows = await repo.workoutRows(days: 120)
        guard !Task.isCancelled else { return }
        hrSamples = buckets.map(NativeAddActivityChartLogic.Sample.init)
        storedWorkouts = rows
        hrLoadedDay = key
    }

    private func applyIndependent(start proposedStart: Date, end proposedEnd: Date) {
        let clamped = NativeAddActivityChartLogic.clampedIndependent(
            start: proposedStart,
            end: proposedEnd,
            dayStart: dayStart,
            now: Date()
        )
        start = clamped.start
        end = clamped.end
    }

    private var isImperialDistance: Bool {
        distanceSystemRaw != UnitSystem.metric.rawValue
    }

    private var builtRow: WorkoutRow? {
        let distanceM: Double?
        if NativeAddActivityLogic.showsManualDistanceField(sport) {
            let parsed = NativeAddActivityLogic.parseManualDistance(distanceText, imperial: isImperialDistance)
            guard parsed.valid else { return nil }
            distanceM = parsed.meters
        } else {
            distanceM = editing?.distanceM
        }
        guard let base = WorkoutSource.buildManualRowFromSpan(
            start: start, end: end, sport: sport, avgHr: nil, energyKcal: nil, distanceM: distanceM
        ) else { return nil }
        return WorkoutSource.preservingCaptured(base, from: editing)
    }

    private func save() {
        guard let row = builtRow else { return }
        onSave(row, editing)
        dismiss()
    }
}


