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
    let bot: Bot

    /// 是否需要用浮动面板覆盖输入框
    static func isNeeded(state: AppState, bot: Bot) -> Bool {
        state.status(of: bot).state == .blocked
    }

    var body: some View {
        Self.frame(BlockedPromptDock(BlockedPromptCard(
            bot: bot,
            prompt: state.status(of: bot).blocked,
            agentName: state.agent(for: bot)?.name,
            onRespond: { state.respondToPermission(bot, allow: $0) },
            onAnswer: { state.answerBlocked(bot, text: $0) },
            loadTerminalTail: { [runtime = state.runtime, bot] in
                await runtime.readTailOutput(for: bot, lines: Self.terminalTailLines) ?? ""
            },
            onOpenTerminal: { state.openAttachInTerminal(for: bot) },
            onOpenRex: state.isRexInstalled ? { state.openInRex(for: bot) } : nil
        )))
    }

    /// 展开终端内容时读取的末尾行数
    private static let terminalTailLines = 40

    /// 覆盖输入框的浮层统一外框：与输入框同宽、同边距
    static func frame(_ panel: some View) -> some View {
        panel
            .frame(maxWidth: ChatComposerView.maxComposerWidth, alignment: .leading)
            .padding(.horizontal, WindowLayout.edgeHorizontalInset)
            .padding(.top, DS.Spacing.sm)
            .padding(.bottom, WindowLayout.edgeVerticalInset)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
