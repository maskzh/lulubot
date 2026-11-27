import AgentBotCore
import SwiftUI

/// 菜单栏原生菜单：打开聊天 + Bots 列表 + 设置 + 退出
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenChat: () -> Void
    let onOpenBotChat: (Bot) -> Void
    let onNewBot: (ExternalAgent) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        Button("打开 AgentBot", systemImage: "bubble.left.and.text.bubble.right", action: onOpenChat)

        Divider()

        ForEach(state.bots) { bot in
            Button {
                onOpenBotChat(bot)
            } label: {
                Label(bot.name, systemImage: botIcon(bot))
            }
        }
        Menu("新建 Bot", systemImage: "plus") {
            NewBotAgentItems(agents: state.agents, onSelect: onNewBot)
        }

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

/// 新建 Bot 时可选的外部 Agent（只列出本机已安装的）
struct NewBotAgentItems: View {
    let agents: [ExternalAgent]
    let onSelect: (ExternalAgent) -> Void

    var body: some View {
        let installed = agents.filter(\.isInstalled)
        Section("选择 Agent") {
            ForEach(installed) { agent in
                Button(agent.name) { onSelect(agent) }
            }
        }
        if installed.isEmpty {
            Text("本机未安装可用的 Agent")
        }
    }
}
