import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情弹框中的原生定时任务区块
struct BotScheduleSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    /// 状态圆点直径
    private static let statusDotSize: CGFloat = DS.Bubble.typingDotSize

    var body: some View {
        let items = state.schedules(for: bot)
        let sessionStatus = state.scheduleSessionStatus(of: bot)
        let onlineSessionStatus = sessionStatus.flatMap { $0.state == .offline ? nil : $0 }
        if !items.isEmpty || onlineSessionStatus != nil {
            Divider()
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L("定时任务", "Scheduled Tasks"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)

                    Spacer(minLength: DS.Spacing.xs)

                    if let onlineSessionStatus {
                        scheduleSessionTerminalButton(status: onlineSessionStatus)
                    }
                }

                if items.contains(where: { $0.sessionMode == .isolated }) {
                    scheduleAgentRow
                }

                ForEach(items) { schedule in
                    scheduleRow(schedule)
                }
            }
        }
    }

    /// 后台定时会话的 Agent：默认跟随主会话，可单独换成其他 Agent（只保留核心通信工具）
    private var scheduleAgentRow: some View {
        let choices = state.mirror.switchableAgents(for: bot)
        let followTag = ""
        return HStack(spacing: DS.Spacing.md) {
            Text(L("后台会话 Agent", "Background Agent"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            Picker("", selection: Binding(
                get: { bot.scheduleAgentId ?? followTag },
                set: { nextId in
                    let next = nextId == followTag ? nil : nextId
                    guard next != bot.scheduleAgentId else { return }
                    var updated = bot
                    updated.scheduleAgentId = next
                    state.updateBot(updated)
                }
            )) {
                Text(L("跟随主会话", "Same as Chat")).tag(followTag)
                if let current = bot.scheduleAgentId, !choices.contains(where: { $0.id == current }) {
                    Text(state.agent(for: current)?.name ?? current).tag(current)
                }
                ForEach(choices) { agent in
                    Text(agent.name).tag(agent.id)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .disabled(state.isRemote && state.remoteConnected != true)
        }
        .help(L("独立后台跑的定时任务用这个 Agent，只提供核心通信工具", "Agent for background scheduled tasks; only core messaging tools are available"))
    }

    private func scheduleSessionTerminalButton(status: BotRuntimeStatus) -> some View {
        let badge = ScheduleSessionBadge.make(from: status)
        let entry = state.sessionTerminalEntry
        let buttonHelp: String
        let accessibilityLabel: String
        switch entry {
        case .rex:
            buttonHelp = badge == nil
                ? L("定时任务后台会话已就绪，点击在 Rex 中查看", "Background schedule session ready, click to open in Rex")
                : L("在 Rex 中查看后台定时会话", "Open Schedule Session in Rex")
            accessibilityLabel = L("在 Rex 中查看后台定时会话", "Open Schedule Session in Rex")
        case .terminal:
            buttonHelp = badge == nil
                ? L("定时任务后台会话已就绪，点击查看终端", "Background schedule session ready, click to open terminal")
                : L("在终端中查看后台定时会话", "Open Schedule Session in Terminal")
            accessibilityLabel = L("在终端中查看后台定时会话", "Open Schedule Session in Terminal")
        }
        return BotPopoverRowActionButton(
            systemName: SessionTerminalEntry.symbolName,
            accessibilityLabel: accessibilityLabel,
            help: buttonHelp
        ) {
            switch entry {
            case .rex: state.openScheduleSessionInRex(for: bot)
            case .terminal: state.openScheduleSessionInTerminal(for: bot)
            }
        }
    }

    private func sessionTooltipText(for status: BotRuntimeStatus, label: String) -> String {
        let sessionName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        var lines = [L("后台定时会话（\(sessionName)）：\(label)", "Schedule Session (\(sessionName)): \(label)")]
        if let detail = ScheduleSessionBadge.detailMessage(from: status) {
            lines.append(detail)
        }
        return lines.joined(separator: "\n")
    }

    private func scheduleRow(_ schedule: BotSchedule) -> some View {
        let failed = schedule.isFailed
        let activeStatus = state.activeScheduleStatus(for: schedule, of: bot)
        let activeBadge = activeStatus.flatMap(ScheduleSessionBadge.make(from:))
        return HStack(spacing: DS.Spacing.md) {
            Circle()
                .fill(schedule.statusColor)
                .frame(width: Self.statusDotSize, height: Self.statusDotSize)

            VStack(alignment: .leading, spacing: 1) {
                Text(schedule.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(schedule.enabled ? .primary : .secondary)
                    .lineLimit(1)

                Text(schedule.statusSubtitle)
                    .font(.caption2)
                    .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            .help(schedule.statusDetail)

            Spacer(minLength: DS.Spacing.xs)

            if let activeStatus, let activeBadge {
                ScheduleSessionStatusBadge(badge: activeBadge)
                    .fixedSize()
                    .help(sessionTooltipText(for: activeStatus, label: activeBadge.label))
            }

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
            .fixedSize()
        }
    }
}

/// 定时任务行尾操作按钮（固定等宽尺寸，确保图标中心点竖直对齐）
private struct BotPopoverRowActionButton: View {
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
