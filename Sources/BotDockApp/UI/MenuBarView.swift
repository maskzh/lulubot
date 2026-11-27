import BotDockCore
import SwiftUI

/// 菜单栏原生菜单：仅显示 Bots 列表 + 设置 + 退出
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenBotChat: (Bot) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ForEach(state.bots) { bot in
            Button {
                onOpenBotChat(bot)
            } label: {
                Label(bot.isOnboarding ? "\(bot.name)（创建中）" : bot.name, systemImage: botIcon(bot))
            }
        }

        Divider()

        Button("设置…", systemImage: "gearshape", action: onOpenSettings)
            .keyboardShortcut(",")
        Button("退出 BotDock", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func botIcon(_ bot: Bot) -> String {
        if bot.isOnboarding { return "sparkles" }
        return state.botStates[bot.id] == .working ? "ellipsis.circle" : "person.circle"
    }
}
