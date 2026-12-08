import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 思考加载指示器（流光状态文字 + 可选真实进度 + 耗时 + 下属子 Agent 面板）

/// 极简无框思考态：一行流光短文案 + 淡色耗时（固定 24pt 高度，零抖动）
/// - 文案来源优先级：OSC 7501 说明 → agy hook 活动 → herdr 前台子命令 → 「思考中」
/// - OSC 7501 授权 / 提问与 blocking A2UI 卡片都由覆盖输入框的玻璃浮层承载，这里只显示「等待你确认」
struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = state.status(of: bot)
        let isWaitingForUser = state.mirror.isWaitingForUser(bot)
        let label = status.thinkingLabel(agentName: state.agent(for: bot)?.name, isWaitingForUser: isWaitingForUser)
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(bot.name) \(label)")

            SubagentPanel(state: state, bot: bot)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Mac 的子 Agent 面板：共用面板 + 在终端 / Rex 中接管
struct SubagentPanel: View {
    @Bindable var state: AppState
    let bot: Bot

    var body: some View {
        SubagentActivityPanel(
            subagents: state.subagents(for: bot),
            agent: { state.agent(for: $0) },
            onStop: { state.stopSubagent($0) }
        ) { subagent in
            switch state.sessionTerminalEntry {
            case .rex:
                Button {
                    state.openSubagentInRex(subagent)
                } label: {
                    Image(systemName: SessionTerminalEntry.symbolName)
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("在 Rex 中查看", "View in Rex"))
                .help(L("在 Rex 中接管/查看", "Inspect / Take Over in Rex"))
            case .terminal:
                Button {
                    state.openSubagentInTerminal(subagent)
                } label: {
                    Image(systemName: SessionTerminalEntry.symbolName)
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("在终端中查看", "View in Terminal"))
                .help(L("在终端中接管/查看", "Inspect / Take Over in Terminal"))
            }
        }
    }
}
