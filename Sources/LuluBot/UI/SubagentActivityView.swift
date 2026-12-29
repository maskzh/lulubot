import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 思考加载指示器（流光状态文字 + 可选真实进度 + 耗时）

/// 极简无框思考态：一行流光短文案 + 淡色耗时（固定 24pt 高度，零抖动）
/// - 文案来源优先级：Hook 采集的命令/工具动作 → herdr 主动上报状态（status.msg / 前台子命令）→ 「思考中」
/// - OSC 7501 授权 / 提问与 blocking A2UI 卡片都由覆盖输入框的玻璃浮层承载，这里只显示「等待你确认」
/// - 子 Agent 面板由对话尾部的独立 `.tailSubagents` 行承载，这里不再内嵌，否则会重复渲染两份
struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let connection: MacConnection
    let bot: Bot
    let threadId: String
    let startedAt: Date

    var body: some View {
        let mirror = connection.session.mirror
        // 订阅工具动作最短展示到期刷新，收口在展示思考态文案的叶子视图
        let _ = mirror.activityDisplayTick
        let status = mirror.status(ofThread: threadId)
        let isWaitingForUser = mirror.isWaitingForUser(threadId: threadId)
        let label = status.thinkingLabel(agentName: mirror.agent(for: bot)?.name, isWaitingForUser: isWaitingForUser)
        let step = mirror.activityStep(forThread: threadId)
        ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt, step: step)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(bot.name) \(label)")
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Mac 的子 Agent 面板：共用面板 + 在终端 / Rex 中接管
struct SubagentPanel: View {
    @Bindable var state: AppState
    let connection: MacConnection
    let bot: Bot
    let threadId: String

    var body: some View {
        let mirror = connection.session.mirror
        SubagentActivityPanel(
            subagents: mirror.subagents(forThread: threadId),
            agent: { mirror.agent(for: $0) },
            onStop: { state.stopSubagent($0, on: connection) }
        ) { subagent in
            switch state.sessionTerminalEntry(for: connection) {
            case .rex:
                SubagentPanelActionButton(
                    systemName: SessionTerminalEntry.symbolName,
                    accessibilityLabel: L("在 Rex 中查看", "View in Rex"),
                    help: L("在 Rex 中接管/查看", "Inspect / Take Over in Rex")
                ) {
                    state.openSubagentInRex(subagent, connection: connection)
                }
            case .terminal:
                SubagentPanelActionButton(
                    systemName: SessionTerminalEntry.symbolName,
                    accessibilityLabel: L("在终端中查看", "View in Terminal"),
                    help: L("在终端中接管/查看", "Inspect / Take Over in Terminal")
                ) {
                    state.openSubagentInTerminal(subagent, connection: connection)
                }
            }
        }
    }
}
