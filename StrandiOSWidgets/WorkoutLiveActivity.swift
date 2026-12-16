import WidgetKit
import SwiftUI
import ActivityKit
import StrandDesign

/// WHOOP-style Lock Screen and Dynamic Island Live Activity for an ongoing Band workout.
///
/// The elapsed timer ticks natively client-side via `Text(timerInterval:)` while running, so the
/// Lock Screen updates every second without waking the app or burning battery. Tapping anywhere
/// opens Band directly back into the active workout via `noop://active-workout`.
struct WorkoutLiveActivity: Widget {
    private static let deepLinkURL = URL(string: "noop://active-workout")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkoutActivityAttributes.self) { context in
            lockScreen(context.state)
                .activityBackgroundTint(StrandPalette.surfaceBase)
                .activitySystemActionForegroundColor(StrandPalette.textPrimary)
                .widgetURL(Self.deepLinkURL)
        } dynamicIsland: { context in
            let accent = accentTint(context.state)
            let zoneTint = zoneColor(context.state)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.isPaused ? "pause.fill" : context.state.symbol)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accent)
                        Text(context.state.sport.uppercased())
                            .font(.caption.weight(.bold))
                            .tracking(0.5)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 5) {
                        if context.state.hrZone > 0 && !context.state.isRecovery {
                            Text("Z\(context.state.hrZone)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(zoneTint)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(zoneTint.opacity(0.2), in: Capsule())
                        }
                        HStack(spacing: 3) {
                            Image(systemName: "heart.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(zoneTint)
                            Text(context.state.bpm.map { "\($0)" } ?? "—")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .monospacedDigit()
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        HStack(spacing: 12) {
                            elapsedView(context.state, tint: accent)
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                            Spacer(minLength: 6)
                            if let strain = context.state.strainText, !context.state.isRecovery {
                                islandMetric(label: "STRAIN", value: strain, valueTint: NativeTokens.strain)
                            }
                            if let distance = context.state.distanceText {
                                islandMetric(label: "DIST", value: distance, valueTint: StrandPalette.textPrimary)
                            }
                            if let pace = context.state.paceText {
                                islandMetric(label: "PACE", value: pace, valueTint: StrandPalette.textPrimary)
                            }
                        }
                        if !context.state.isRecovery {
                            zoneBar(current: context.state.hrZone, compact: true)
                        }
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: context.state.isPaused ? "pause.fill" : context.state.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(context.state.bpm != nil ? zoneTint : accent)
                    if let bpm = context.state.bpm {
                        Text("\(bpm)")
                            .font(Self.compactClockFont)
                            .monospacedDigit()
                            .foregroundStyle(zoneTint)
                    }
                }
            } compactTrailing: {
                Text(verbatim: "00:00")
                    .font(Self.compactClockFont)
                    .monospacedDigit()
                    .hidden()
                    .overlay(alignment: .trailing) {
                        elapsedView(context.state, tint: accent)
                            .font(Self.compactClockFont)
                            .multilineTextAlignment(.trailing)
                    }
            } minimal: {
                if let bpm = context.state.bpm {
                    Text("\(bpm)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(zoneTint)
                        .minimumScaleFactor(0.75)
                } else {
                    Image(systemName: context.state.isPaused ? "pause.fill" : context.state.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
            .widgetURL(Self.deepLinkURL)
        }
    }

    private static let lockClockFont = Font.system(size: 20, weight: .bold, design: .rounded)
    private static let compactClockFont = Font.system(size: 13, weight: .semibold, design: .rounded)

    private func accentTint(_ state: WorkoutActivityAttributes.ContentState) -> Color {
        if state.isPaused { return StrandPalette.metricAmber }
        return state.isRecovery ? NativeTokens.sleep : NativeTokens.strain
    }

    private func zoneColor(_ state: WorkoutActivityAttributes.ContentState) -> Color {
        guard state.bpm != nil else { return StrandPalette.textTertiary }
        if state.hrZone >= 1 { return NativeTokens.hrZone(state.hrZone) }
        return StrandPalette.metricRose
    }

    private func lockScreen(_ state: WorkoutActivityAttributes.ContentState) -> some View {
        let accent = accentTint(state)
        let hrTint = zoneColor(state)

        return VStack(spacing: 10) {
            // Top bar: sport icon + uppercase name + paused badge | live ticking elapsed clock
            HStack(spacing: 8) {
                Image(systemName: state.isPaused ? "pause.fill" : state.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(accent)

                Text(state.sport.uppercased())
                    .font(.system(size: 12, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .lineLimit(1)

                if state.isPaused {
                    Text("PAUSED")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.4)
                        .foregroundStyle(StrandPalette.metricAmber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(StrandPalette.metricAmber.opacity(0.18), in: Capsule())
                }

                Spacer(minLength: 6)

                Text(verbatim: "0:00:00")
                    .font(Self.lockClockFont)
                    .monospacedDigit()
                    .hidden()
                    .overlay(alignment: .trailing) {
                        elapsedView(state, tint: StrandPalette.textPrimary)
                            .font(Self.lockClockFont)
                            .multilineTextAlignment(.trailing)
                    }
            }

            // Middle row: hero BPM + zone badge on left | Strain / Distance / Pace on right
            HStack(alignment: .bottom, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(hrTint)
                    Text(state.bpm.map { "\($0)" } ?? "—")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(state.bpm == nil ? StrandPalette.textTertiary : hrTint)
                    VStack(alignment: .leading, spacing: 2) {
                        if state.hrZone > 0 && !state.isRecovery {
                            Text("ZONE \(state.hrZone)")
                                .font(.system(size: 9, weight: .bold))
                                .tracking(0.4)
                                .foregroundStyle(hrTint)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(hrTint.opacity(0.18), in: Capsule())
                        }
                        Text("BPM")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 14) {
                    if let strain = state.strainText, !state.isRecovery {
                        lockStat(label: "STRAIN", value: strain, valueTint: NativeTokens.strain)
                    }
                    if let distance = state.distanceText {
                        lockStat(label: "DIST", value: distance, valueTint: StrandPalette.textPrimary)
                    }
                    if let pace = state.paceText {
                        lockStat(label: "PACE", value: pace, valueTint: StrandPalette.textPrimary)
                    }
                }
            }

            // Bottom 5-segment WHOOP HR zone bar (strain workouts only)
            if !state.isRecovery {
                zoneBar(current: state.hrZone, compact: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func zoneBar(current: Int, compact: Bool) -> some View {
        VStack(spacing: compact ? 0 : 4) {
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { zone in
                    let active = current == zone
                    let color = NativeTokens.hrZone(zone)
                    Capsule()
                        .fill(color.opacity(active ? 1.0 : 0.25))
                        .frame(height: active ? (compact ? 5 : 7) : (compact ? 3 : 4))
                }
            }
            .frame(height: compact ? 5 : 7, alignment: .center)

            if !compact {
                HStack(spacing: 4) {
                    ForEach(1...5, id: \.self) { zone in
                        let active = current == zone
                        Text("Z\(zone)")
                            .font(.system(size: 9, weight: active ? .bold : .medium, design: .rounded))
                            .foregroundStyle(active ? NativeTokens.hrZone(zone) : StrandPalette.textTertiary)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private func lockStat(label: String, value: String, valueTint: Color) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .tracking(0.4)
                .foregroundStyle(StrandPalette.textSecondary)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func islandMetric(label: String, value: String, valueTint: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueTint)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func elapsedView(_ state: WorkoutActivityAttributes.ContentState, tint: Color) -> some View {
        if state.isPaused {
            Text(state.pausedElapsedText ?? "0:00:00")
                .monospacedDigit()
                .foregroundStyle(tint)
        } else {
            Text(timerInterval: state.timerStart...state.timerStart.addingTimeInterval(86_400),
                 countsDown: false)
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }
}
