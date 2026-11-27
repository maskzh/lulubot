import BotDockCore
import SwiftUI

/// 菜单栏原生菜单：新对话、Bots（可直达独立 Bot 设置）、最近结果、新建 Bot、应用设置
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenQuickEntry: () -> Void
    let onOpenBotChat: (Bot) -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onOpenResult: (DispatchTask) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void

    /// 菜单中展示的最近任务条数
    private static let recentTaskLimit = 5

    var body: some View {
        Button("新对话", systemImage: "bubble.left", action: onOpenQuickEntry)
            .keyboardShortcut(.space, modifiers: .option)

        Divider()

        Section("Bots") {
            ForEach(state.bots) { bot in
                Menu {
                    Button("打开对话", systemImage: "bubble.left") { onOpenBotChat(bot) }
                    Button("Bot 设置…", systemImage: "person.crop.circle") { onOpenBotSettings(bot) }
                    Divider()
                    Button("打开终端", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                    Button("在 Finder 中显示", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    }
                } label: {
                    Label(bot.isOnboarding ? "\(bot.name)（创建中）" : bot.name, systemImage: botIcon(bot))
                }
            }
            Menu("新建 Bot", systemImage: "plus") {
                NewBotMenuItems(state: state)
            }
        }

        if !state.tasks.isEmpty {
            Section("最近") {
                ForEach(state.tasks.prefix(Self.recentTaskLimit)) { task in
                    Button {
                        onOpenResult(task)
                    } label: {
                        Label("\(task.botName) · \(task.prompt)", systemImage: task.status.iconName)
                    }
                }
            }
        }

        Divider()

        if !state.permissions.isGranted(.accessibility) || !state.effectiveFeatures.missingPermissions.isEmpty {
            Button("授权系统权限…", systemImage: "lock.shield", action: onShowPermissions)
        }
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
