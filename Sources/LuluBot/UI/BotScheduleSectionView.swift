import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情弹框中的原生定时任务区块（视觉对齐运行中子 Agent 区块）
struct BotScheduleSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    /// 状态圆点直径（与子 Agent 行状态点一致）
    private static let statusDotSize: CGFloat = 7
    /// 后台定时会话状态胶囊内的状态点直径
    private static let sessionBadgeDotSize: CGFloat = 6
    /// 后台定时会话状态胶囊浅底不透明度
    private static let sessionBadgeFillOpacity: Double = 0.14

    var body: some View {
        let items = state.schedules(for: bot)
        let sessionStatus = state.scheduleSessionStatus(of: bot)
        let onlineSessionStatus = sessionStatus.flatMap { $0.state == .offline ? nil : $0 }
        if !items.isEmpty || onlineSessionStatus != nil {
            Divider()
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(
                        items.isEmpty
                            ? L("定时任务", "Scheduled Tasks")
                            : L("定时任务（\(items.count)）", "Scheduled Tasks (\(items.count))")
                    )
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)

                    Spacer(minLength: DS.Spacing.xs)

                    if let onlineSessionStatus {
                        scheduleSessionStatusControl(status: onlineSessionStatus)
                    }
                }

                ForEach(items) { schedule in
                    scheduleRow(schedule)
                }
            }
        }
    }

    private func scheduleSessionStatusControl(status: BotRuntimeStatus) -> some View {
        let badge = sessionBadgePresentation(for: status)
        let terminalHelp = badge == nil
            ? L("定时任务后台会话已就绪，点击查看终端", "Background schedule session ready, click to open terminal")
            : L("在终端中查看后台定时会话", "Open Schedule Session in Terminal")
        return HStack(spacing: DS.Spacing.xs) {
            if let badge {
                HStack(spacing: DS.Spacing.xs) {
                    Circle()
                        .fill(badge.dotColor)
                        .frame(width: Self.sessionBadgeDotSize, height: Self.sessionBadgeDotSize)
                    Text(badge.label)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(badge.textColor)
                        .lineLimit(1)
                }
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 2)
                .background(badge.fillColor, in: Capsule())
                .help(sessionTooltipText(for: status, label: badge.label))
            }

            BotPopoverRowActionButton(
                systemName: "terminal",
                accessibilityLabel: L("在终端中查看后台定时会话", "Open Schedule Session in Terminal"),
                help: terminalHelp
            ) {
                state.openScheduleSessionInTerminal(for: bot)
            }
        }
    }

    private func sessionBadgePresentation(for status: BotRuntimeStatus) -> (label: String, dotColor: Color, textColor: Color, fillColor: AnyShapeStyle)? {
        if status.state == .blocked {
            return (
                label: L("需确认", "Needs Input"),
                dotColor: .orange,
                textColor: .orange,
                fillColor: AnyShapeStyle(Color.orange.opacity(Self.sessionBadgeFillOpacity))
            )
        }
        if ScheduleAlertTracker.normalizedErrorMessage(from: status) != nil {
            return (
                label: L("异常", "Error"),
                dotColor: .red,
                textColor: .red,
                fillColor: AnyShapeStyle(Color.red.opacity(Self.sessionBadgeFillOpacity))
            )
        }
        switch status.state {
        case .working, .running:
            return (
                label: L("执行中", "Running"),
                dotColor: BrandTheme.accent,
                textColor: BrandTheme.accent,
                fillColor: AnyShapeStyle(BrandTheme.subtleTintFill)
            )
        case .idle, .blocked, .offline:
            return nil
        }
    }

    private func sessionTooltipText(for status: BotRuntimeStatus, label: String) -> String {
        let sessionName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        var lines = [L("后台定时会话（\(sessionName)）：\(label)", "Schedule Session (\(sessionName)): \(label)")]
        if let blocked = status.blocked?.message?.trimmingCharacters(in: .whitespacesAndNewlines), !blocked.isEmpty {
            lines.append(blocked)
        } else if let error = ScheduleAlertTracker.normalizedErrorMessage(from: status) {
            lines.append(error)
        } else if let message = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            lines.append(message)
        }
        return lines.joined(separator: "\n")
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
        if isFailed(schedule) {
            parts.append(L("失败", "Failed"))
        }
        switch schedule.kind {
        case .cron(let expr):
            parts.append(expr)
            parts.append(sessionModeShortLabel(schedule.sessionMode))
            if !schedule.enabled {
                parts.append(L("已暂停", "Paused"))
            } else if let next = schedule.nextFireAt {
                parts.append(L("下次 ", "Next ") + shortTime(next))
            } else {
                parts.append(L("无下次", "No next run"))
            }
        case .once(let date):
            parts.append(L("单次 ", "Once ") + shortTime(date))
            parts.append(sessionModeShortLabel(schedule.sessionMode))
            if !schedule.enabled {
                parts.append(L("已暂停", "Paused"))
            }
        }
        return parts.joined(separator: " · ")
    }

    private func sessionModeShortLabel(_ mode: ScheduleSessionMode) -> String {
        switch mode {
        case .isolated: return L("独立会话", "Isolated")
        case .main: return L("主会话", "Main")
        }
    }

    private func tooltipText(for schedule: BotSchedule) -> String {
        let modeLine = schedule.sessionMode == .isolated
            ? L("会话模式：独立后台会话", "Session: Isolated Background")
            : L("会话模式：主会话", "Session: Main Conversation")
        var lines: [String] = [schedule.name, subtitle(for: schedule), modeLine]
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
    static let size: CGFloat = DS.Control.smallIconButtonSize

    let systemName: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.subheadline)
                .frame(width: Self.size, height: Self.size, alignment: .center)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}
