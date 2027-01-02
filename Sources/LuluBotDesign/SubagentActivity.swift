import LuluBotCore
import SwiftUI

// Agent 品牌图标来自 LobeHub Icons（MIT License）：https://github.com/lobehub/lobe-icons
// 使用 claudecode-color / antigravity-color / codex-color 彩色 SVG 转出的矢量 PDF（codex 去掉了白色底板，与另两个一致）；
// Pi 在 lobehub 只有单色版，按其几何用 Pi 官方三色（珊瑚、蓝、黄）绘制。

/// 外部 Agent 品牌图标（LobeHub Icons 官方矢量标识）；未传 `size` 时作为行内图标，与 `ModelProviderIcon` 同一套尺寸规则：跟随环境 `modelIndicatorTextStyle` 与动态字号
public struct AgentBrandIcon: View {
    let agent: ExternalAgent
    private let sizeOverride: CGFloat?

    /// 行内光学补偿：Agent 图标主体约占画布 80%，按 1 / 0.8 放大后与满幅的模型厂商图标视觉等大
    private static let inlineOpticalScale: CGFloat = 1.25

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelIndicatorTextStyle) private var environmentTextStyle

    public init(agent: ExternalAgent, size: CGFloat? = nil) {
        self.agent = agent
        self.sizeOverride = size
    }

    private var size: CGFloat {
        sizeOverride
            ?? ModelTagTypography.iconSize(for: environmentTextStyle, dynamicTypeSize: dynamicTypeSize)
            * Self.inlineOpticalScale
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

// MARK: - 子代理实时进度面板

/// 子代理面板统一几何度量（保证顶栏与列表行左右边缘严格竖直对齐，Mac 与 iOS 共用）
public enum SubagentPanelMetrics {
    /// 面板顶栏与列表行共用的左右内边距
    public static let horizontalPadding: CGFloat = DS.Spacing.xl
    /// 面板顶栏与列表行共用的上下内边距
    public static let verticalPadding: CGFloat = DS.Spacing.md
    /// 左侧图标列固定宽度（顶栏 CPU 图标与列表行 Agent 图标共用，使双端左侧锚点与文字起点竖直对齐）
    public static let leadingIconSize: CGFloat = DS.Avatar.sm
    /// 左侧图标列与文字区之间的统一间距
    public static let leadingColumnSpacing: CGFloat = DS.Spacing.lg
    /// 顶栏 CPU 图标字号（与左侧图标列体量协调）
    public static let headerIconFontSize: CGFloat = DS.FontSize.lg
    /// 顶栏计数胶囊最小宽高（与行尾停止圆钮图标本体视觉直径一致，单位数呈圆形、多位数向左侧延展）
    public static let countBadgeSize: CGFloat = DS.FontSize.lg
    /// 顶栏计数胶囊多位数时的水平内边距
    public static let countBadgeHorizontalPadding: CGFloat = DS.Spacing.xs
    /// 行尾操作图标（终端 / Rex / 停止）统一字号
    public static let actionIconFontSize: CGFloat = DS.FontSize.lg
    /// 行尾操作按钮圆形热区直径
    public static let actionButtonSize: CGFloat = DS.Control.smallIconButtonSize
    /// 行尾操作按钮组相对右缘的光学补偿（抵消圆形热区相对图标本体的右侧透明留白，使停止圆钮视觉右缘与顶栏计数胶囊右缘对齐）
    public static let trailingActionOpticalInset: CGFloat = (actionButtonSize - actionIconFontSize) / 2
}

/// 子代理列表行尾操作按钮（固定圆形热区与统一图标字号，保证双端终端 / Rex / 停止按钮视觉一致且右缘精准对齐）
public struct SubagentPanelActionButton: View {
    let systemName: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    public init(
        systemName: String,
        accessibilityLabel: String,
        help: String,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.accessibilityLabel = accessibilityLabel
        self.help = help
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: SubagentPanelMetrics.actionIconFontSize))
                .frame(
                    width: SubagentPanelMetrics.actionButtonSize,
                    height: SubagentPanelMetrics.actionButtonSize
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}

/// 子代理实时进度面板（Mac 与 iOS 共用）：每行显示 Agent、名称、状态与耗时，可停止；各端可追加自己的操作（如终端 / Rex 接管）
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
            HStack(spacing: SubagentPanelMetrics.leadingColumnSpacing) {
                Image(systemName: "cpu")
                    .font(.system(size: SubagentPanelMetrics.headerIconFontSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: SubagentPanelMetrics.leadingIconSize, alignment: .center)
                Text(L("子代理", "Subagents"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("\(subagents.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, subagents.count < 10 ? 0 : SubagentPanelMetrics.countBadgeHorizontalPadding)
                    .frame(
                        minWidth: SubagentPanelMetrics.countBadgeSize,
                        minHeight: SubagentPanelMetrics.countBadgeSize
                    )
                    .background(DS.Surface.infoBadgeFill, in: Capsule())
                    .fixedSize()
            }
            .padding(.horizontal, SubagentPanelMetrics.horizontalPadding)
            .padding(.vertical, SubagentPanelMetrics.verticalPadding)

            Divider()

            ForEach(Array(subagents.enumerated()), id: \.element.id) { index, subagent in
                // 行与条件分隔线包进固定容器，避免列表刷新时第一处条件分隔线被吞
                VStack(spacing: 0) {
                    SubagentActivityRow(subagent: subagent, agent: agent(subagent.agentId), onStop: { onStop(subagent) }, actions: actions(subagent))
                    if index < subagents.count - 1 {
                        Divider()
                            .padding(.leading, SubagentPanelMetrics.horizontalPadding)
                    }
                }
            }
        }
        .background(DS.Surface.subtleFill, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg)
    }
}

private struct SubagentActivityRow<Actions: View>: View {
    let subagent: SubagentTerminalInfo
    let agent: ExternalAgent?
    let onStop: () -> Void
    let actions: Actions

    private var matchedAgent: ExternalAgent {
        agent
            ?? ExternalAgent(id: subagent.agentId, name: subagent.agentId, command: [subagent.agentId], integration: .claudeCode)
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
        HStack(spacing: SubagentPanelMetrics.leadingColumnSpacing) {
            AgentBrandIcon(agent: matchedAgent, size: SubagentPanelMetrics.leadingIconSize)
                .botStatusBadge(
                    state: subagent.badgeState,
                    avatarSize: SubagentPanelMetrics.leadingIconSize,
                    showsIdleState: true
                )

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(subagent.name)
                    .font(DS.Typography.compactTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .help(subagent.cwd)
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                    Text(statusText)
                        .font(DS.Typography.compactMeta)
                        .foregroundStyle(subagent.status.state == .blocked || subagent.status.errorMessage != nil ? AnyShapeStyle(DS.StatusColor.blocked) : AnyShapeStyle(.secondary))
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
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: DS.Spacing.sm) {
                actions

                SubagentPanelActionButton(
                    systemName: "stop.circle",
                    accessibilityLabel: L("停止子代理", "Stop Subagent"),
                    help: L("停止并清理子代理", "Stop and Clean Up Subagent"),
                    action: onStop
                )
            }
            .fixedSize()
            .padding(.trailing, -SubagentPanelMetrics.trailingActionOpticalInset)
        }
        .padding(.horizontal, SubagentPanelMetrics.horizontalPadding)
        .padding(.vertical, SubagentPanelMetrics.verticalPadding)
    }
}
