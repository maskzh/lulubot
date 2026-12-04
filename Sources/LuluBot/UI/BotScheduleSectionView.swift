import LuluBotCore
import SwiftUI

/// Bot 详情弹框中的原生定时任务区块（视觉对齐运行中子 Agent 区块）
struct BotScheduleSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    /// 状态圆点直径（与子 Agent 行状态点一致）
    private static let statusDotSize: CGFloat = 7
    /// 行尾操作图标按钮热区边长（与 SubagentActivityView 按钮一致）
    private static let actionButtonSize: CGFloat = 22

    var body: some View {
        let items = state.schedules(for: bot)
        if !items.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text(L("定时任务（\(items.count)）", "Scheduled Tasks (\(items.count))"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)

                ForEach(items) { schedule in
                    scheduleRow(schedule)
                }
            }
        }
    }

    private func scheduleRow(_ schedule: BotSchedule) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Circle()
                .fill(statusDotColor(for: schedule))
                .frame(width: Self.statusDotSize, height: Self.statusDotSize)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(schedule.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(schedule.enabled ? .primary : .secondary)
                    .lineLimit(1)

                Text(ruleLabel(for: schedule))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                let meta = runMetaLabel(for: schedule)
                Text(meta.text)
                    .font(.caption2)
                    .foregroundStyle(meta.isError ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                    .lineLimit(1)
                    .help(meta.help ?? meta.text)
            }

            Spacer(minLength: DS.Spacing.xs)

            HStack(spacing: DS.Spacing.sm) {
                actionButton(
                    systemName: schedule.enabled ? "pause.circle" : "play.circle",
                    accessibilityLabel: schedule.enabled ? L("暂停定时任务", "Pause Schedule") : L("启用定时任务", "Enable Schedule"),
                    help: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")
                ) {
                    state.toggleScheduleEnabled(schedule)
                }

                actionButton(
                    systemName: "bolt",
                    accessibilityLabel: L("立即执行", "Run Now"),
                    help: L("立即执行", "Run Now")
                ) {
                    state.runScheduleNow(schedule)
                }

                actionButton(
                    systemName: "trash",
                    accessibilityLabel: L("删除定时任务", "Delete Schedule"),
                    help: L("删除", "Delete")
                ) {
                    state.deleteSchedule(schedule)
                }
            }
        }
    }

    private func actionButton(
        systemName: String,
        accessibilityLabel: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.subheadline)
                .frame(width: Self.actionButtonSize, height: Self.actionButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }

    private func statusDotColor(for schedule: BotSchedule) -> Color {
        if case .failed = schedule.lastStatus {
            return .orange
        }
        return schedule.enabled ? BrandTheme.accent : Color.secondary.opacity(0.45)
    }

    private func ruleLabel(for schedule: BotSchedule) -> String {
        switch schedule.kind {
        case .cron(let expr):
            return expr
        case .once(let date):
            return L("单次 ", "Once ") + shortTime(date)
        }
    }

    private func nextFireLabel(for schedule: BotSchedule) -> String {
        guard schedule.enabled else { return L("已暂停", "Paused") }
        guard let next = schedule.nextFireAt else { return L("无下次", "No next run") }
        return L("下次 ", "Next ") + shortTime(next)
    }

    private func runMetaLabel(for schedule: BotSchedule) -> (text: String, isError: Bool, help: String?) {
        var parts: [String] = []
        var isError = false
        var errorHelp: String?

        if schedule.fireCount > 0 || schedule.maxRuns != nil {
            if let maxRuns = schedule.maxRuns {
                parts.append(L("已执行 \(schedule.fireCount)/\(maxRuns) 次", "\(schedule.fireCount)/\(maxRuns) runs"))
            } else {
                parts.append(L("已执行 \(schedule.fireCount) 次", "\(schedule.fireCount) runs"))
            }
        }
        if let lastFiredAt = schedule.lastFiredAt {
            switch schedule.lastStatus {
            case .failed(let message):
                parts.append(L("上次失败 \(shortTime(lastFiredAt))", "Failed \(shortTime(lastFiredAt))"))
                isError = true
                errorHelp = message
            case .triggered, nil:
                parts.append(L("上次 \(shortTime(lastFiredAt))", "Last \(shortTime(lastFiredAt))"))
            }
        }
        parts.append(nextFireLabel(for: schedule))
        return (parts.joined(separator: " · "), isError, errorHelp)
    }

    private func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if calendar.isDateInToday(date) {
            return time
        }
        if calendar.isDateInTomorrow(date) {
            return L("明天 \(time)", "Tomorrow \(time)")
        }
        if calendar.isDateInYesterday(date) {
            return L("昨天 \(time)", "Yesterday \(time)")
        }
        return date.formatted(Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour().minute().locale(locale))
    }
}
