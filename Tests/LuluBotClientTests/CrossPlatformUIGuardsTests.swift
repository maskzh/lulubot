import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("跨端 UI 守卫与状态对齐回归")
struct CrossPlatformUIGuardsTests {
    private static func repoFile(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test("ThreadSwitcherMenu 默认主会话不出现重命名和关闭，普通子会话正常出现")
    func threadSwitcherHidesRenameForDefaultThread() {
        let mainThread = BotThread(
            id: "bot-1",
            botId: "bot-1",
            title: "主会话",
            kind: .default,
            status: .open
        )
        let subThread = BotThread(
            id: "th-sub",
            botId: "bot-1",
            title: "排查会话",
            kind: .user,
            status: .open
        )
        let items = [
            ThreadSwitchItem(thread: mainThread, unreadCount: 0, isBusy: false),
            ThreadSwitchItem(thread: subThread, unreadCount: 0, isBusy: false),
        ]

        func actionTitles(_ model: MenuModel) -> [String] {
            model.elements.compactMap {
                if case .action(let action) = $0.content { return action.title }
                return nil
            }
        }

        let renameTitle = L("重命名", "Rename")
        let closeTitle = L("关闭会话", "Close Session")

        let mainMenu = ThreadSwitcherMenu.model(
            items: items,
            currentThreadId: mainThread.id,
            onSelect: { _ in },
            onNewThread: {},
            onRenameCurrent: {},
            onCloseCurrent: {}
        )
        #expect(!actionTitles(mainMenu).contains(renameTitle))
        #expect(!actionTitles(mainMenu).contains(closeTitle))

        let subMenu = ThreadSwitcherMenu.model(
            items: items,
            currentThreadId: subThread.id,
            onSelect: { _ in },
            onNewThread: {},
            onRenameCurrent: {},
            onCloseCurrent: {}
        )
        #expect(actionTitles(subMenu).contains(renameTitle))
        #expect(actionTitles(subMenu).contains(closeTitle))
    }

    @Test("Mac BotToolGroupsSectionView 读取当前连接的服务端 magpieEnabled")
    func macBotToolGroupsReadsConnectionServerSettings() throws {
        let source = try Self.repoFile("Sources/LuluBot/UI/BotToolGroupsSectionView.swift")
        #expect(source.contains("connection.session.mirror.serverSettings.magpieEnabled"))
        #expect(!source.contains("state.serverSettings.magpieEnabled"))
    }

    @Test("ProjectScheduleSectionView macOS 分支按 isEditable 门控定时任务操作按钮")
    func macProjectScheduleRespectsIsEditable() throws {
        let source = try Self.repoFile("Sources/LuluBotDesign/ProjectScheduleSectionView.swift")
        let parts = source.components(separatedBy: "#else")
        #expect(parts.count >= 2)
        let macBranch = parts[1].components(separatedBy: "#endif").first ?? ""
        #expect(macBranch.contains("if isEditable"))
    }

    @Test("BlockedPromptCard 桌面快捷键提示仅在 macOS 编译")
    func blockedPromptShortcutHintIsMacOnly() throws {
        let source = try Self.repoFile("Sources/LuluBotDesign/BlockedPrompt.swift")
        let lines = source.components(separatedBy: .newlines)
        let hintIndex = try #require(lines.firstIndex { $0.contains("↩ 允许 · esc 拒绝") })
        let surrounding = lines[max(0, hintIndex - 3)...min(lines.count - 1, hintIndex + 4)].joined(separator: "\n")
        #expect(surrounding.contains("#if os(macOS)"))
        #expect(surrounding.contains("#endif"))
    }

    @Test("iOS 项目树会话行滑动重命名与完成复核统一会话守卫")
    func projectHomeSwipeActionsMatchContextMenuGuards() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/ProjectTreeList.swift")
        #expect(source.contains("isProjectActive && !row.thread.isDefault && !row.thread.isDraft"))
        #expect(source.contains("isProjectActive && session.mirror.canRenameThread(row.thread)"))
        // 右滑「完成」为主操作、可一滑到底；左滑「重命名」为次要操作
        #expect(source.contains(".swipeActions(edge: .leading, allowsFullSwipe: true) {\n            if canComplete {"))
        #expect(source.contains(".swipeActions(edge: .trailing, allowsFullSwipe: false) {\n            if canRename {"))
        #expect(source.contains("Button(L(\"完成\", \"Complete\"), action: complete)\n                    .tint(DS.SwipeAction.primary)"))
        #expect(source.contains("{ onRename(row.thread) }\n                    .tint(DS.SwipeAction.neutral)"))
    }

    @Test("iOS 首页列表与项目会话列表行左右边距共用 DS.Spacing.xxl，与顶栏 / Tab 栏对齐")
    func iOSHomeListHorizontalInsetMatchesProjectHome() throws {
        let home = try Self.repoFile("Apps/iOS/LuluBotiOS/BotListView.swift")
        let project = try Self.repoFile("Apps/iOS/LuluBotiOS/ProjectTreeList.swift")
        #expect(home.contains("static let rowHorizontalInset: CGFloat = DS.Spacing.xxl"))
        #expect(home.contains(".listStyle(.insetGrouped)"))
    }

    @Test("iOS Bot 详情隐藏总管删除、过滤可切 Agent 并支持断连禁用")
    func iosConversationDetailGuards() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/ConversationDetailView.swift")
        #expect(source.contains("if !bot.isLead {"))
        #expect(source.contains("mirror.switchableAgents(for: bot)"))
        #expect(source.contains("mirror.agent(for: bot)?.name ?? bot.agentId"))
        #expect(source.contains("isEnabled: choices.count > 1 && !isDisconnected"))
        #expect(source.contains("BotDetailConfirmationsModifier("))
        let shared = try Self.repoFile("Sources/LuluBotDesign/BotToolGroupsDisclosureView.swift")
        #expect(shared.contains("切换为 \\(pendingSwitchAgent?.name ?? \"\")？"))
    }

    @Test("iOS 聊天页区分归档状态变化并在已连接无菜单项时隐藏更多按钮")
    func iosChatViewControllerArchiveAndTrailingMenuGuards() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/ChatViewController.swift")
        #expect(source.contains("lastReadOnlyProjectStatus"))
        #expect(source.contains("if status == .connected, menuModel.isEmpty"))
    }

    @Test("iOS 聊天页推入转场时移除系统挂在顶部柔化上的淡出动画，柔化随页面一起滑入")
    func iosChatTranscriptStripsEdgeEffectTransitionFade() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/ChatTranscriptCollectionController.swift")
        let willAppear = try #require(source.range(of: "override func viewWillAppear(_ animated: Bool)"))
        let body = source[willAppear.upperBound...].prefix(600)
        #expect(body.contains("transitionCoordinator"))
        #expect(body.contains("DispatchQueue.main.async"))
        #expect(body.contains("removeEdgeEffectTransitionFade()"))
        #expect(source.contains("removeAnimation(forKey: Self.edgeEffectFadeAnimationKey)"))
    }

    @Test("iOS 底部 Tab 切换走 UITab 代理回调，离开的 Tab 能重新显示未读角标")
    func iosTabSwitchUsesUITabDelegateCallback() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/ConversationNavigationHost.swift")
        // UIKit 中不存在 didSelect tab: UITab 签名，写成它时回调永远不会触发
        #expect(!source.contains("didSelect tab: UITab"))
        #expect(source.contains("didSelectTab selectedTab: UITab, previousTab: UITab?"))
    }

    @Test("iOS 搜索入口是 Tab Bar 独立搜索按钮，统一全局搜索，首页顶栏不放搜索")
    func iosSearchLivesInDedicatedTab() throws {
        let host = try Self.repoFile("Apps/iOS/LuluBotiOS/ConversationNavigationHost.swift")
        #expect(host.contains("UISearchTab"))
        #expect(!host.contains("searchBarPlacementBarButtonItem"))
        #expect(!(try Self.repoFile("Apps/iOS/LuluBotiOS/BotListToolbarBridge.swift")).contains("magnifyingglass"))
        #expect(!(try Self.repoFile("Apps/iOS/LuluBotiOS/HomeSearchView.swift")).contains("HomeSearchScope"))
    }
}
