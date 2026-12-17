import TexoCore
import SwiftUI

struct AgentUsagePopover: View {
    let usage: AgentUsage
    let style: AgentPaneStyle
    var refresh: (() -> Void)? = nil

    var body: some View {
        // Only an open popover ticks, once a minute; hidden conversation panes do no timer work.
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L10n.tr("Context window")).font(style.font(style.smallSize, .medium))
                        Spacer(minLength: 8)
                        Group {
                            if let context = usage.context {
                                Text(contextLabel(context)).monospacedDigit()
                            } else {
                                Text(L10n.tr("Unavailable"))
                            }
                        }
                        .font(style.tiny)
                    }
                    .foregroundStyle(style.muted)
                    if let fraction = usage.context?.fraction {
                        bar(fraction, color: AppTheme.accent)
                    }
                }
                Rectangle().fill(style.border).frame(height: 1)
                HStack(alignment: .firstTextBaseline) {
                    Text(L10n.tr("Plan usage%@", usage.plan.map { " · \(planName($0))" } ?? ""))
                        .font(style.font(style.smallSize, .medium))
                    Spacer(minLength: 8)
                    Text("Used").font(style.tiny)
                }
                .foregroundStyle(style.muted)
                if usage.windows.isEmpty {
                    Text(usage.supported == false ? L10n.tr("This service does not provide plan usage.") : usage.loading == true ? L10n.tr("Checking usage…") : L10n.tr("No usage data yet."))
                        .font(style.tiny).foregroundStyle(style.muted)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                        ForEach(usage.windows) { window in
                            VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.small) {
                                    Text(window.localizedLabel).foregroundStyle(style.muted)
                                    Spacer(minLength: 4)
                                    Text(resetLabel(window.resetsAt, now: timeline.date))
                                        .font(.init(MetricTypography.font(size: style.tinySize))).foregroundStyle(style.muted)
                                    Text(window.percent)
                                        .font(style.font(style.smallSize, .medium))
                                        .foregroundStyle(style.foreground).monospacedDigit()
                                }
                                bar(window.fraction, color: window.fraction >= 0.95 ? AppTheme.stateFailed : window.fraction >= 0.8 ? AppTheme.stateWaiting : AppTheme.accent)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if let message = usage.message, !message.isEmpty {
                    Text(message).font(style.tiny).foregroundStyle(AppTheme.stateWaiting)
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
                if let checked = usage.checkedAt {
                    Text(L10n.tr("Updated at %@", checked.formatted(date: .omitted, time: .shortened)))
                        .font(.init(MetricTypography.font(size: style.tinySize))).foregroundStyle(style.muted)
                }
                if let refresh {
                    Button(usage.loading == true ? "Refreshing…" : L10n.tr("Refresh usage"), action: refresh)
                        .disabled(usage.loading == true).font(style.small)
                }
            }
            .font(style.small)
            .lineLimit(1)
            .padding(12)
            .frame(width: 256)
            .background(style.card)
        }
    }

    private func bar(_ fraction: Double?, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppTheme.text.opacity(0.08))
                if let fraction {
                    Capsule().fill(color).frame(width: proxy.size.width * fraction)
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private func contextLabel(_ context: AgentUsage.Context) -> String {
        let used = context.used.formatted(.number.precision(.fractionLength(0)))
        guard let capacity = context.capacity, let fraction = context.fraction else { return "\(used) tokens" }
        return "\(used) / \(capacity.formatted(.number.precision(.fractionLength(0)))) · \(Int((fraction * 100).rounded()))%"
    }

    private func resetLabel(_ date: Date?, now: Date) -> String {
        guard let date else { return "Reset time unknown" }
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "Reset; refresh pending" }
        if seconds < 3600 { return L10n.tr("Resets in %lld min", Int(ceil(seconds / 60))) }
        if seconds < 86400 {
            let minutes = Int(ceil(seconds / 60))
            return L10n.tr("Resets in %lld hr %lld min", minutes / 60, minutes % 60)
        }
        let formatter = DateFormatter()
        formatter.locale = L10n.locale
        formatter.setLocalizedDateFormatFromTemplate("EEEjm")
        return L10n.tr("Resets %@", formatter.string(from: date))
    }

    private func planName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "max": "Max"
        case "pro": "Pro"
        case "plus": "Plus"
        case "team": "Team"
        case "enterprise": "Enterprise"
        case "free": "Free"
        default: raw
        }
    }
}
