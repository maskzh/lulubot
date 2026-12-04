import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 思考加载指示器（流光状态文字 + 可选真实进度 + 耗时 + 下属子 Agent 面板）

/// 极简无框思考态：一行流光短文案 + 淡色耗时（固定 24pt 高度，零抖动）
/// - 文案来源优先级：OSC 7501 说明 → agy hook 活动 → herdr 前台子命令 → 「思考中」
/// - OSC 7501 授权 / 提问由输入框位置的浮动面板（BotInteractionDock）承载；blocking A2UI 卡片直接内联在「等待你确认」正下方
struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = state.status(of: bot)
        let blockingSurfaces = state.pendingBlockingSurfaces(for: bot)
        let isWaitingForUser = status.state == .blocked || !blockingSurfaces.isEmpty
        let label = isWaitingForUser ? L("等待你确认", "Waiting for you") : statusLabel(for: status)
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                if isWaitingForUser {
                    Text(label)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    ShimmeringStatusText(text: label)
                        .id(label)
                        .transition(.opacity)
                }
                if let progress = status.progress, !isWaitingForUser {
                    MiniProgressPill(progress: progress)
                }
                ElapsedTimerBadge(since: startedAt)
            }
            .frame(height: 24, alignment: .leading)
            .animation(.easeInOut(duration: 0.2), value: label)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(bot.name) \(label)")

            ForEach(blockingSurfaces) { surface in
                InlineA2UISurfaceCard(
                    surface: surface,
                    onDismiss: { state.dismissSurface(surface) }
                ) { actionName, context, data in
                    state.submitSurfaceAction(surface, actionName: actionName, context: context, data: data)
                }
                .id(surface.id)
            }

            SubagentActivityPanel(state: state, bot: bot)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusLabel(for status: BotRuntimeStatus) -> String {
        switch status.state {
        case .working:
            if let msg = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return Self.humanizedStatusMessage(msg)
            }
            if let cmd = status.foregroundCommand {
                return L("运行 \(cmd)", "Running \(cmd)")
            }
            return L("思考中", "Thinking")
        case .offline:
            return L("启动 \(state.agent(for: bot)?.name ?? "Agent")", "Starting \(state.agent(for: bot)?.name ?? "Agent")")
        case .running:
            if let cmd = status.foregroundCommand {
                return L("运行 \(cmd)", "Running \(cmd)")
            }
            return L("思考中", "Thinking")
        case .idle, .blocked:
            return L("思考中", "Thinking")
        }
    }

    /// 隐藏内部 inbox/context.json 路径实现细节，仅针对读上下文替换为自然提示
    private static func humanizedStatusMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("inbox/") && lower.contains("context.json") {
            return L("读取上下文", "Reading context")
        }
        return raw
    }
}

/// 极简扫光状态文字（浅色/深色模式自适应单色高光，完整尊重「减弱动态效果」）；扫光由 Core Animation 驱动，避免整窗逐帧更新
private struct ShimmeringStatusText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            // AppKit 视图没有文字基线，按字体下沉量对齐到同行文字的基线
            let descender = ShimmerLabel.font.descender
            ShimmerLabel(text: text)
                .alignmentGuide(.firstTextBaseline) { $0.height + descender }
        }
    }
}

/// 极简进度胶囊（仅在 Agent 通过 OSC 7501 主动上报 progress 0..100 时出现）
private struct MiniProgressPill: View {
    let progress: Int

    var body: some View {
        HStack(spacing: 5) {
            ProgressView(value: Double(progress), total: 100)
                .progressViewStyle(.linear)
                .frame(width: 44)
                .tint(BrandTheme.accent)
            Text("\(progress)%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// 独立 1 秒周期耗时计数（超过 3 秒后淡入，等宽数字零水平抖动）
private struct ElapsedTimerBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since)))
            if seconds >= 3 {
                ElapsedLabel(seconds: seconds)
            }
        }
    }

}

private struct ElapsedLabel: View {
    let seconds: Int

    var body: some View {
        Text(formatted)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    private var formatted: String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }
}

// MARK: - 子 Agent 实时进度面板

struct SubagentActivityPanel: View {
    @Bindable var state: AppState
    let bot: Bot

    var body: some View {
        let subagents = state.subagents(for: bot)
        if !subagents.isEmpty { panel(subagents) }
    }

    private func panel(_ subagents: [SubagentTerminalInfo]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: "cpu")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BrandTheme.accent)
                Text(L("子 Agent", "Subagents"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                Text("\(subagents.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(BrandTheme.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(BrandTheme.subtleTintFill, in: Capsule())
                Spacer()
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.md)

            Divider()

            ForEach(Array(subagents.enumerated()), id: \.element.id) { index, subagent in
                SubagentActivityRow(state: state, subagent: subagent)
                if index < subagents.count - 1 {
                    Divider()
                        .padding(.leading, DS.Spacing.xl)
                }
            }
        }
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg)
    }
}

private struct SubagentActivityRow: View {
    /// 目录名胶囊最大宽度，防止超长 worktree 目录名挤占角色名或撑宽布局
    private static let repoBadgeMaxWidth: CGFloat = 180

    @Bindable var state: AppState
    let subagent: SubagentTerminalInfo

    private var matchedAgent: ExternalAgent {
        state.agent(for: subagent.agentId)
            ?? ExternalAgent(id: subagent.agentId, name: subagent.agentId, command: [subagent.agentId], integration: .claudeCode)
    }

    private var repoName: String {
        let name = URL(fileURLWithPath: subagent.cwd).lastPathComponent
        return name.isEmpty ? subagent.cwd : name
    }

    private var statusText: String {
        switch subagent.status.state {
        case .working:
            if let msg = subagent.status.message { return msg }
            if let cmd = subagent.status.foregroundCommand { return L("运行 \(cmd)", "Running \(cmd)") }
            return L("正在处理…", "Working…")
        case .blocked:
            return subagent.status.blocked?.message.map { L("等待处理：\($0)", "Needs attention: \($0)") } ?? L("等待处理", "Needs attention")
        case .idle:
            if let error = subagent.status.errorMessage { return L("出错：\(error)", "Error: \(error)") }
            return subagent.hasCompletedAnyTurn ? L("已完成", "Done") : L("启动中…", "Starting…")
        case .running:
            if let cmd = subagent.status.foregroundCommand { return L("运行 \(cmd)", "Running \(cmd)") }
            return L("运行中", "Running")
        case .offline:
            if let code = subagent.status.exitCode, code != 0 {
                return L("异常退出（退出码 \(code)）", "Exited abnormally (code \(code))")
            }
            if let reason = subagent.reason ?? subagent.status.exitReason {
                return L("已结束（\(reason)）", "Finished (\(reason))")
            }
            return L("已结束", "Finished")
        }
    }

    var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            AgentBrandIcon(agent: matchedAgent, size: 20)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: subagent.status.state, avatarSize: 20, showsIdleState: true)
                }

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(subagent.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Text(repoName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, DS.Spacing.sm)
                        .padding(.vertical, DS.Spacing.xxs)
                        .background(.fill.tertiary, in: Capsule())
                        .help(subagent.cwd)
                        .frame(maxWidth: Self.repoBadgeMaxWidth, alignment: .leading)
                }
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(subagent.status.state == .blocked || subagent.status.errorMessage != nil ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                    if let cmd = subagent.status.foregroundCommand, subagent.status.message != nil {
                        Text(cmd)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if let progress = subagent.status.progress {
                        MiniProgressPill(progress: progress)
                    }
                    switch subagent.elapsed {
                    case .working(let since):
                        ElapsedTimerBadge(since: since)
                    case .stopped(let seconds):
                        ElapsedLabel(seconds: seconds)
                    case nil:
                        EmptyView()
                    }
                }
            }
            Spacer(minLength: DS.Spacing.md)

            HStack(spacing: DS.Spacing.sm) {
                Button {
                    state.openSubagentInTerminal(subagent)
                } label: {
                    Image(systemName: "terminal")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("在终端中查看", "View in Terminal"))
                .help(L("在终端中接管/查看", "Inspect / Take Over in Terminal"))

                if state.isRexInstalled {
                    Button {
                        state.openSubagentInRex(subagent)
                    } label: {
                        Image(systemName: "apple.terminal.on.rectangle")
                            .font(.subheadline)
                            .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverIconButton()
                    .accessibilityLabel(L("在 Rex 中查看", "View in Rex"))
                    .help(L("在 Rex 中接管/查看", "Inspect / Take Over in Rex"))
                }

                Button {
                    state.stopSubagent(subagent)
                } label: {
                    Image(systemName: "stop.circle")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("停止子 Agent", "Stop Subagent"))
                .help(L("停止并清理子 Agent", "Stop and Clean Up Subagent"))
            }
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.md)
    }
}
