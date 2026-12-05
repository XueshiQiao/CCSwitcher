import SwiftUI

/// Renders one configured menu-bar module in the iStats-style two-line layout:
/// a short uppercase label on top and either a horizontal bar (for utilization
/// percentages) or a value text (for absolute numbers / times) on the bottom.
struct MenuBarModuleView: View {
    let module: MenuBarModule
    let appState: AppState
    let config: MenuBarConfig
    let showFullEmail: Bool
    /// A fresh value on every strip rebuild (each state change, plus
    /// StatusItemController's once-a-minute timer). Every module needs it,
    /// not just the countdowns: `appState` and `config` are the same object
    /// references between rebuilds, so without a changed `tick` SwiftUI
    /// would skip this view and keep showing the data from its first render.
    let tick: Date

    // Fixed row geometry so every module shares the same baseline grid: the
    // label row and the value/bar row line up across all modules regardless of
    // whether the bottom row is text (taller) or a bar (shorter).
    private let labelRowHeight: CGFloat = 9
    private let valueRowHeight: CGFloat = 13

    var body: some View {
        if module == .account {
            // Account is shown as a single line (no label) — the name is
            // self-identifying and the `@` label added noise. No height frame:
            // wrapping the Text in a fixed-height frame truncated it.
            Text(accountText)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .fixedSize()
        } else {
            VStack(alignment: .center, spacing: 0) {
                Text(module.compactLabel(modelName: modelWeeklyName))
                    .font(.system(size: 8, weight: .semibold))
                    .kerning(0.2)
                    .foregroundStyle(.primary)
                    .fixedSize()
                    .frame(height: labelRowHeight)

                valueRow
                    .frame(height: valueRowHeight)
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var valueRow: some View {
        switch module {
        case .account:
            Text(accountText)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .fixedSize()

        case .sessionBar:
            UtilizationBar(
                utilization: sessionUtilization,
                markerPercent: sessionTimeElapsed,
                fillColor: config.limitBarColor(for: .session, utilization: sessionUtilization, context: .menuBar)
            )

        case .weeklyBar:
            UtilizationBar(
                utilization: weeklyUtilization,
                markerPercent: weeklyTimeElapsed,
                fillColor: config.limitBarColor(for: .weekly, utilization: weeklyUtilization, context: .menuBar)
            )

        case .sessionBarPlain:
            UtilizationBar(
                utilization: sessionUtilization,
                fillColor: config.limitBarColor(for: .session, utilization: sessionUtilization, context: .menuBar)
            )

        case .weeklyBarPlain:
            UtilizationBar(
                utilization: weeklyUtilization,
                fillColor: config.limitBarColor(for: .weekly, utilization: weeklyUtilization, context: .menuBar)
            )

        case .modelWeeklyBar:
            UtilizationBar(
                utilization: modelWeeklyUtilization,
                markerPercent: modelWeeklyTimeElapsed,
                fillColor: config.limitBarColor(for: .modelWeekly, utilization: modelWeeklyUtilization, context: .menuBar)
            )

        case .modelWeeklyBarPlain:
            UtilizationBar(
                utilization: modelWeeklyUtilization,
                fillColor: config.limitBarColor(for: .modelWeekly, utilization: modelWeeklyUtilization, context: .menuBar)
            )

        case .dailyCost:
            Text(dailyCostText)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize()

        case .sessionReset:
            Text(sessionResetText)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize()

        case .weeklyReset:
            Text(weeklyResetText)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize()

        case .modelWeeklyReset:
            Text(modelWeeklyResetText)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize()
        }
    }

    // MARK: - Data accessors

    private var accountText: String {
        guard let account = appState.activeAccount else { return "—" }
        let name = account.effectiveDisplayName(obfuscated: !showFullEmail)
        return name.isEmpty ? "—" : name
    }

    private var sessionUtilization: Double? {
        guard let id = appState.activeAccount?.id else { return nil }
        return appState.accountUsage[id]?.fiveHour?.utilization
    }

    private var weeklyUtilization: Double? {
        guard let id = appState.activeAccount?.id else { return nil }
        return appState.accountUsage[id]?.sevenDay?.utilization
    }

    /// The whole model-scoped weekly window for the active account, resolved
    /// once so label, bar and countdown always describe the same limit.
    private var modelWeekly: ModelScopedWeekly? {
        guard let id = appState.activeAccount?.id else { return nil }
        return appState.accountUsage[id]?.modelScopedWeekly
    }

    private var modelWeeklyName: String? { modelWeekly?.modelName }

    private var modelWeeklyUtilization: Double? { modelWeekly?.window.utilization }

    private var modelWeeklyTimeElapsed: Double? {
        _ = tick
        return modelWeekly?.window.elapsedPercent(windowSeconds: RateLimitWindow.sevenDaySeconds)
    }

    private var sessionTimeElapsed: Double? {
        _ = tick // recompute as the window progresses
        guard let id = appState.activeAccount?.id else { return nil }
        return appState.accountUsage[id]?.fiveHour?
            .elapsedPercent(windowSeconds: RateLimitWindow.fiveHourSeconds)
    }

    private var weeklyTimeElapsed: Double? {
        _ = tick
        guard let id = appState.activeAccount?.id else { return nil }
        return appState.accountUsage[id]?.sevenDay?
            .elapsedPercent(windowSeconds: RateLimitWindow.sevenDaySeconds)
    }

    private var dailyCostText: String {
        let cost = appState.costSummary.todayCost
        guard cost > 0 else { return "—" }
        return cost.formatted(.currency(code: "USD").precision(.fractionLength(2)).locale(L10n.locale))
    }

    private var sessionResetText: String {
        // `tick` is read so SwiftUI recomputes on each timer fire.
        _ = tick
        guard let id = appState.activeAccount?.id,
              let s = appState.accountUsage[id]?.fiveHour?.compactResetString else {
            return "—"
        }
        return s
    }

    private var weeklyResetText: String {
        _ = tick
        guard let id = appState.activeAccount?.id,
              let s = appState.accountUsage[id]?.sevenDay?.compactResetString else {
            return "—"
        }
        return s
    }

    private var modelWeeklyResetText: String {
        _ = tick
        return modelWeekly?.window.compactResetString ?? "—"
    }
}

/// Hollow rounded capsule with an inner filled pill whose width reflects
/// `utilization` (a 0–100 percentage, normalized to 0–1). `fillColor` comes from
/// `MenuBarConfig.limitBarColor(for:utilization:context:)`, which by default
/// keeps the fill monochrome so it adapts to the light/dark menu bar and turns
/// red only above 90% (staying red on overage, clamped at 100%).
///
/// `markerPercent` (0–100, optional) draws a thin vertical "pace" tick at the
/// fraction of the rate-limit window already elapsed. Compare the fill to the
/// tick: fill past the tick = burning faster than the clock; behind = slower.
private struct UtilizationBar: View {
    /// 0–100 percentage (as returned by the usage API), or nil if unavailable.
    let utilization: Double?
    /// 0–100 time-elapsed percentage for the pace tick, or nil to hide it.
    var markerPercent: Double? = nil
    let fillColor: Color

    private let trackWidth: CGFloat = 26
    private let trackHeight: CGFloat = 8
    private let strokeWidth: CGFloat = 1
    private let innerInset: CGFloat = 1.5

    private var clamped: Double { min(max((utilization ?? 0) / 100.0, 0), 1) }

    /// X offset (within the inset interior) of the pace tick, if shown.
    /// Suppressed when there's no usage data so a dashed "no data" bar can't
    /// sprout a stray tick.
    private var markerX: CGFloat? {
        guard utilization != nil, let m = markerPercent else { return nil }
        let frac = min(max(m / 100.0, 0), 1)
        return innerInset + (trackWidth - innerInset * 2) * frac
    }

    // Restored verbatim from the original (commit b012f0d): a left-anchored
    // inset Capsule fill. Plus one optional vertical pace tick. No clip /
    // compositingGroup / blend — those are what broke it.
    var body: some View {
        ZStack(alignment: .leading) {
            // Track — hollow capsule outline.
            Capsule()
                .stroke(
                    Color.primary.opacity(utilization == nil ? 0.25 : 0.55),
                    style: StrokeStyle(
                        lineWidth: strokeWidth,
                        dash: utilization == nil ? [2, 2] : []
                    )
                )
                .frame(width: trackWidth, height: trackHeight)

            // Fill — inset pill scaled to utilization. Omitted entirely when
            // no data so a missing value is visually distinct from 0%.
            if utilization != nil {
                Capsule()
                    .fill(fillColor)
                    .frame(
                        width: max(
                            0,
                            (trackWidth - innerInset * 2) * clamped
                        ),
                        height: trackHeight - innerInset * 2
                    )
                    .padding(.leading, innerInset)
            }

            // Pace tick — time elapsed in the window. Brand color so it stays
            // visible over both the monochrome fill and the empty track.
            if let x = markerX {
                Rectangle()
                    .fill(Color.brand)
                    .frame(width: 1.5, height: trackHeight - strokeWidth)
                    .offset(x: x - 0.75)
            }
        }
        .frame(width: trackWidth, height: trackHeight)
    }
}
