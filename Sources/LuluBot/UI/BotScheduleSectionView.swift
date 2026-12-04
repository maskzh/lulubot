import LuluBotCore
import SwiftUI

/// Bot 详情弹框中的原生定时任务区块（视觉对齐运行中子 Agent 区块）
struct BotScheduleSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    /// 状态圆点直径（与子 Agent 行状态点一致）
    private static let statusDotSize: CGFloat = 7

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
        let failed = isFailed(schedule)
        return HStack(spacing: DS.Spacing.md) {
            Circle()
                .fill(statusDotColor(for: schedule))
                .frame(width: Self.statusDotSize, height: Self.statusDotSize)

            VStack(alignment: .leading, spacing: 1) {
                Text(schedule.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(schedule.enabled ? .primary : .secondary)
                    .lineLimit(1)

                Text(subtitle(for: schedule))
                    .font(.caption2)
                    .foregroundStyle(failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            .help(tooltipText(for: schedule))

            Spacer(minLength: DS.Spacing.xs)

            HStack(spacing: BotPopoverRowActionButton.spacing) {
                BotPopoverRowActionButton(
                    systemName: schedule.enabled ? "pause.circle" : "play.circle",
                    accessibilityLabel: schedule.enabled ? L("暂停定时任务", "Pause Schedule") : L("启用定时任务", "Enable Schedule"),
                    help: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")
                ) {
                    state.toggleScheduleEnabled(schedule)
                }

                BotPopoverRowActionButton(
                    systemName: "bolt",
                    accessibilityLabel: L("立即执行", "Run Now"),
                    help: L("立即执行", "Run Now")
                ) {
                    state.runScheduleNow(schedule)
                }

                BotPopoverRowActionButton(
                    systemName: "trash",
                    accessibilityLabel: L("删除定时任务", "Delete Schedule"),
                    help: L("删除", "Delete")
                ) {
                    state.deleteSchedule(schedule)
                }
            }
        }
    }

    private func isFailed(_ schedule: BotSchedule) -> Bool {
        if case .failed = schedule.lastStatus {
            return true
        }
        return false
    }

    private func statusDotColor(for schedule: BotSchedule) -> Color {
        if isFailed(schedule) {
            return .orange
        }
        return schedule.enabled ? BrandTheme.accent : Color.secondary.opacity(0.45)
    }

    private func subtitle(for schedule: BotSchedule) -> String {
        var parts: [String] = []
        switch schedule.kind {
        case .cron(let expr):
            parts.append(expr)
            if !schedule.enabled {
                parts.append(L("已暂停", "Paused"))
            } else if let next = schedule.nextFireAt {
                parts.append(L("下次 ", "Next ") + shortTime(next))
            } else {
                parts.append(L("无下次", "No next run"))
            }
        case .once(let date):
            parts.append(L("单次 ", "Once ") + shortTime(date))
            if !schedule.enabled {
                parts.append(L("已暂停", "Paused"))
            }
        }
        if isFailed(schedule) {
            parts.append(L("失败", "Failed"))
        }
        return parts.joined(separator: " · ")
    }

    private func tooltipText(for schedule: BotSchedule) -> String {
        var lines: [String] = [schedule.name, subtitle(for: schedule)]
        if let maxRuns = schedule.maxRuns {
            lines.append(L("已执行 \(schedule.fireCount)/\(maxRuns) 次", "\(schedule.fireCount)/\(maxRuns) runs"))
        } else {
            lines.append(L("已执行 \(schedule.fireCount) 次", "\(schedule.fireCount) runs"))
        }
        if let lastFiredAt = schedule.lastFiredAt {
            switch schedule.lastStatus {
            case .failed(let message):
                lines.append(L("上次失败：\(shortTime(lastFiredAt))", "Last failed: \(shortTime(lastFiredAt))"))
                if !message.isEmpty {
                    lines.append(L("失败详情：\(message)", "Error: \(message)"))
                }
            case .triggered, nil:
                lines.append(L("上次执行：\(shortTime(lastFiredAt))", "Last run: \(shortTime(lastFiredAt))"))
            }
        } else if case .failed(let message) = schedule.lastStatus, !message.isEmpty {
            lines.append(L("失败详情：\(message)", "Error: \(message)"))
        }
        return lines.joined(separator: "\n")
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

/// Bot 详情弹框行尾操作按钮（固定等宽尺寸，保证定时任务与运行中子 Agent 等多区块竖直对齐）
struct BotPopoverRowActionButton: View {
    /// 操作按钮组内相邻按钮间距
    static let spacing: CGFloat = DS.Spacing.xs
    /// 单个操作按钮固定宽高（确保窄/宽 SF Symbol 中心点逐像素竖直对齐）
    static let size: CGFloat = 20

    let systemName: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.subheadline)
                .frame(width: Self.size, height: Self.size, alignment: .center)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .hoverTextButton()
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}
