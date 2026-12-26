import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 覆盖输入框的浮动交互面板

/// Bot 需要用户处理时（OSC 7501 blocked 授权 / 提问），以 Liquid Glass 浮动面板覆盖底部输入框：
/// - 处理完成前无法继续输入，避免跳过授权直接追加消息
/// - 处理完成后自动收起并恢复输入框（草稿保存在 AppState，不会丢失）
/// - 等待作答的 blocking A2UI 卡片用共享的 BlockingSurfaceDock，外框与本面板一致（见 `frame(_:)`）
struct BotInteractionDock: View {
    @Bindable var state: AppState
    let connection: MacConnection
    let bot: Bot
    let threadId: String

    /// 是否需要用浮动面板覆盖输入框
    static func isNeeded(connection: MacConnection, threadId: String) -> Bool {
        connection.session.mirror.status(ofThread: threadId).state == .blocked
    }

    var body: some View {
        let mirror = connection.session.mirror
        let status = mirror.status(ofThread: threadId)
        return Self.frame(BlockedPromptDock(BlockedPromptCard(
            bot: bot,
            prompt: status.blocked,
            agentName: mirror.agent(for: bot)?.name,
            onRespond: { state.respondToPermission(threadId: threadId, allow: $0, on: connection) },
            onAnswer: { state.answerBlocked(threadId: threadId, text: $0, on: connection) },
            loadTerminalTail: { [runtime = state.runtime, threadId, mirror] in
                guard let terminalName = mirror.thread(id: threadId)?.terminalName else { return "" }
                return await runtime.readTailOutput(forTerminal: terminalName, lines: Self.terminalTailLines) ?? ""
            },
            terminalAction: state.sessionTerminalAction(forThreadId: threadId, owner: bot, connection: connection)
        )))
    }

    /// 展开终端内容时读取的末尾行数
    private static let terminalTailLines = 40

    /// 覆盖输入框的浮层统一外框：与输入框同宽、同边距
    static func frame(_ panel: some View) -> some View {
        panel
            .frame(maxWidth: ChatComposerView.maxComposerWidth, alignment: .leading)
            .padding(.horizontal, WindowLayout.edgeHorizontalInset)
            .padding(.bottom, WindowLayout.edgeVerticalInset)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
