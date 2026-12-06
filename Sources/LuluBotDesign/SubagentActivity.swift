import LuluBotCore
import SwiftUI

// Agent 品牌图标来自 LobeHub Icons（MIT License）：https://github.com/lobehub/lobe-icons
// 使用 claudecode-color / antigravity-color / codex-color 彩色 SVG 转出的矢量 PDF（codex 去掉了白色底板，与另两个一致）；
// Pi 在 lobehub 只有单色版，按其几何用 Pi 官方三色（珊瑚、蓝、黄）绘制。

/// 外部 Agent 品牌图标（LobeHub Icons 官方矢量标识）
public struct AgentBrandIcon: View {
    let agent: ExternalAgent
    var size: CGFloat = 22

    public init(agent: ExternalAgent, size: CGFloat = 22) {
        self.agent = agent
        self.size = size
    }

    public var body: some View {
        Image(Self.imageName(for: agent))
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
    }

    /// 品牌图标在资源目录里的图片名（两端各自的 Assets 里放同一份）；菜单等只能用图片的地方直接取它
    public static func imageName(for agent: ExternalAgent) -> String {
        let key = "\(agent.id) \(agent.name)".lowercased()
        if key.contains("claude") { return "AgentClaudeCode" }
        if key.contains("codex") || key.contains("openai") { return "AgentCodex" }
        if key.contains("agy") || key.contains("antigravity") { return "AgentAntigravity" }
        switch agent.integration {
        case .claudeCode: return "AgentClaudeCode"
        case .codex: return "AgentCodex"
        case .agy: return "AgentAntigravity"
        case .pi: return "AgentPi"
        }
    }
}

// MARK: - 子 Agent 实时进度面板

/// 子 Agent 实时进度面板（Mac 与 iOS 共用）：每行显示 Agent、目录、状态与耗时，可停止；各端可追加自己的操作（如 Mac 在终端中接管）
public struct SubagentActivityPanel<Actions: View>: View {
    let subagents: [SubagentTerminalInfo]
    let agent: (String) -> ExternalAgent?
    let onStop: (SubagentTerminalInfo) -> Void
    let actions: (SubagentTerminalInfo) -> Actions

    public init(
        subagents: [SubagentTerminalInfo],
        agent: @escaping (String) -> ExternalAgent?,
        onStop: @escaping (SubagentTerminalInfo) -> Void,
        @ViewBuilder actions: @escaping (SubagentTerminalInfo) -> Actions
    ) {
        self.subagents = subagents
        self.agent = agent
        self.onStop = onStop
        self.actions = actions
    }

    public var body: some View {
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
                SubagentActivityRow(subagent: subagent, agent: agent(subagent.agentId), onStop: { onStop(subagent) }, actions: actions(subagent))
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

/// 目录名胶囊最大宽度，防止超长 worktree 目录名挤占角色名或撑宽布局
private let subagentRepoBadgeMaxWidth: CGFloat = 180

private struct SubagentActivityRow<Actions: View>: View {
    let subagent: SubagentTerminalInfo
    let agent: ExternalAgent?
    let onStop: () -> Void
    let actions: Actions

    private var matchedAgent: ExternalAgent {
        agent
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
                .botStatusBadge(state: subagent.status.state, avatarSize: 20, showsIdleState: true)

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
                        .frame(maxWidth: subagentRepoBadgeMaxWidth, alignment: .leading)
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
                actions

                Button {
                    onStop()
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
