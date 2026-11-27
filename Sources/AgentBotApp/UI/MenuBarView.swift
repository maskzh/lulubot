import AgentBotCore
import SwiftUI

/// 菜单栏原生菜单：打开聊天 + Bots 列表 + 设置 + 退出
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenChat: () -> Void
    let onOpenBotChat: (Bot) -> Void
    let onNewBot: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        // 全局快捷键由 HotKeyManager 注册，这里仅在菜单中标注
        Button("打开 AgentBot", systemImage: "bubble.left.and.text.bubble.right", action: onOpenChat)
            .keyboardShortcut(.space, modifiers: .option)

        Divider()

        ForEach(state.bots) { bot in
            Button {
                onOpenBotChat(bot)
            } label: {
                Label(bot.name, systemImage: botIcon(bot))
            }
        }
        Button("新建 Bot…", systemImage: "plus", action: onNewBot)

        Divider()

        Button("设置…", systemImage: "gearshape", action: onOpenSettings)
            .keyboardShortcut(",")
        Button("退出 AgentBot", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func botIcon(_ bot: Bot) -> String {
        switch state.status(of: bot).state {
        case .working, .running: return "ellipsis.circle"
        case .blocked: return "exclamationmark.circle"
        case .idle, .offline: return "person.circle"
        }
    }
}
