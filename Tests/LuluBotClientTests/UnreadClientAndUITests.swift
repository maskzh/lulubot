import Foundation
import LuluBotClient
import LuluBotCore
@testable import LuluBotDesign
import LuluBotKit
import SwiftUI
import Testing
#if canImport(AppKit)
import AppKit
import LuluBotMenuBarKit
#endif

@MainActor
@Suite("客户端未读镜像、头像优先级与菜单栏渲染")
struct UnreadClientAndUITests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeBot(id: String = "bot-1", name: String = "Lulu") -> Bot {
        Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)")
    }

    @Test("EngineMirror：按会话派生未读数、支持乐观标已读/未读，过程步骤不误触未读重算")
    func engineMirrorUnreadDerivationAndOptimisticUpdates() {
        let mirror = EngineMirror()
        let bot = makeBot()
        mirror.apply(.bots([bot]))

        let t1 = baseDate.addingTimeInterval(10)
        let t2 = baseDate.addingTimeInterval(20)
        let task1 = DispatchTask(
            id: "t1",
            botId: bot.id,
            botName: bot.name,
            prompt: "q1",
            inboxDirPath: "",
            createdAt: t1,
            completedAt: t1,
            status: .completed,
            reply: TaskReply(text: "a1", createdAt: t1)
        )
        let task2 = DispatchTask(
            id: "t2",
            botId: bot.id,
            botName: bot.name,
            prompt: "q2",
            inboxDirPath: "",
            createdAt: t2,
            completedAt: t2,
            status: .completed,
            reply: TaskReply(text: "a2", createdAt: t2)
        )
        mirror.apply(.tasks([task2, task1]))
        // 尚无游标时未读为 0
        #expect(mirror.unreadCount(for: bot.id) == 0)
        #expect(mirror.totalUnreadCount == 0)

        // 同步游标后精准算出 2 条未读
        mirror.apply(.readCursors([bot.id: baseDate]))
        #expect(mirror.unreadCount(for: bot.id) == 2)
        #expect(mirror.totalUnreadCount == 2)
        #expect(mirror.canMarkUnread(bot.id) == false)

        // 乐观标已读
        #expect(mirror.markReadLocally(conversationId: bot.id, at: t2))
        #expect(mirror.unreadCount(for: bot.id) == 0)
        #expect(mirror.totalUnreadCount == 0)
        #expect(mirror.canMarkUnread(bot.id) == true)

        // 乐观手动标未读
        #expect(mirror.markUnreadLocally(conversationId: bot.id))
        #expect(mirror.unreadCount(for: bot.id) == 1)
        #expect(mirror.totalUnreadCount == 1)

        // snapshot 导出与重新导入保持 readCursors 一致
        let exported = mirror.snapshot()
        let restored = EngineMirror()
        for event in exported.events { restored.apply(event) }
        #expect(restored.unreadCount(for: bot.id) == 1)
        #expect(restored.totalUnreadCount == 1)
    }

    @Test("EngineMirror：同步 Rex 安装状态并按平台解析唯一会话入口与统一图标")
    func engineMirrorRexAvailabilityAndEntryResolution() {
        let mirror = EngineMirror()
        // 未同步前按未安装处理：Mac 回退终端、iOS 隐藏
        #expect(mirror.isRexInstalled == nil)
        #expect(mirror.sessionTerminalEntry(platform: .macOS) == .terminal)
        #expect(mirror.sessionTerminalEntry(platform: .iOS) == nil)

        // 服务端上报已安装 Rex：双端仅显示 Rex
        #expect(mirror.apply(.rexInstalled(true)) == true)
        #expect(mirror.apply(.rexInstalled(true)) == false)
        #expect(mirror.sessionTerminalEntry(platform: .macOS) == .rex)
        #expect(mirror.sessionTerminalEntry(platform: .iOS) == .rex)

        // 快照导出与恢复保留 isRexInstalled 状态
        let snapshot = mirror.snapshot()
        #expect(snapshot.isRexInstalled == true)
        let restored = EngineMirror()
        for event in snapshot.events { restored.apply(event) }
        #expect(restored.isRexInstalled == true)
        #expect(restored.sessionTerminalEntry(platform: .iOS) == .rex)

        // 服务端上报未安装 Rex：Mac 显示终端、iOS 隐藏
        #expect(restored.apply(.rexInstalled(false)) == true)
        #expect(restored.sessionTerminalEntry(platform: .macOS) == .terminal)
        #expect(restored.sessionTerminalEntry(platform: .iOS) == nil)
        // Mac 传入本机探测覆盖时以本机为准
        #expect(restored.sessionTerminalEntry(platform: .macOS, localRexInstalled: true) == .rex)

        // 统一动作图标与系统终端一致
        let rexAction = SessionTerminalAction(entry: .rex) {}
        let terminalAction = SessionTerminalAction(entry: .terminal) {}
        #expect(rexAction.symbolName == SessionTerminalEntry.symbolName)
        #expect(terminalAction.symbolName == SessionTerminalEntry.symbolName)
        #expect(rexAction.symbolName == "terminal")
    }

    @Test("BotStatusBadgeKind：严格遵守 工作中 > 阻塞 > 未读数字 > 空闲态 > Lead 星标 > 无")
    func statusBadgePriorityResolution() {
        // 工作中优先于阻塞、未读与 Lead
        #expect(BotStatusBadgeKind.resolve(state: .working, unreadCount: 5, isLead: true) == .working)
        // 阻塞优先于未读与 Lead
        #expect(BotStatusBadgeKind.resolve(state: .blocked, unreadCount: 5, isLead: true) == .blocked)
        // 空闲且有未读时优先于 Lead 星标与空闲绿点
        #expect(BotStatusBadgeKind.resolve(state: .idle, unreadCount: 3, isLead: true) == .unread(3))
        #expect(BotStatusBadgeKind.resolve(state: .offline, unreadCount: 1, isLead: true, showsIdleState: true) == .unread(1))
        // 无未读时回落到 Lead 星标或空闲无点
        #expect(BotStatusBadgeKind.resolve(state: .idle, unreadCount: 0, isLead: true) == .lead)
        #expect(BotStatusBadgeKind.resolve(state: .idle, unreadCount: 0, isLead: false) == .none)
        #expect(BotStatusBadgeKind.resolve(state: .idle, unreadCount: 0, isLead: false, showsIdleState: true) == .idle)

        #expect(UnreadCountBadge.label(for: 1) == "1")
        #expect(UnreadCountBadge.label(for: 99) == "99")
        #expect(UnreadCountBadge.label(for: 100) == "99+")
    }

    #if canImport(AppKit)
    @Test("UnreadCountBadge：99+ 在窄 overlay 中保持固有宽度，不被截断")
    func unreadCountBadgeKeepsIntrinsicWidthInNarrowOverlay() {
        let unconstrained = NSHostingView(rootView: UnreadCountBadge(count: 120))
        let naturalWidth = unconstrained.fittingSize.width
        let constrained = NSHostingView(
            rootView: Color.clear
                .frame(width: DS.Control.jumpToBottomSize, height: DS.Control.jumpToBottomSize)
                .overlay(alignment: .topTrailing) {
                    UnreadCountBadge(count: 120)
                }
        )
        constrained.frame = CGRect(x: 0, y: 0, width: 120, height: 60)
        constrained.layoutSubtreeIfNeeded()
        // 99+ 的完整胶囊宽度应明显大于单个字符最小直径，避免在 28pt 圆形按钮上被压缩成 9...
        #expect(naturalWidth > DS.Control.unreadBadgeHeight + 8)
    }

    @Test("MenuBarMenuBuilder：会话行渲染 2x 头像且仅在有未读时展示原生数字徽标")
    func menuBarMenuBuilderRendersAvatarsAndUnreadBadges() {
        final class DummyTarget: NSObject {
            @objc func onOpenChat() {}
            @objc func onOpenConversation(_ sender: NSMenuItem) {}
            @objc func onOpenSettings() {}
            @objc func onQuit() {}
        }

        let target = DummyTarget()
        let menu = NSMenu()
        let conversations = [
            MenuBarIPC.ConversationItem(
                id: "bot-lulu",
                name: "Lulu",
                isGroup: false,
                avatar: Bot.luluAvatar,
                unreadCount: 4,
                hotKey: nil
            ),
            MenuBarIPC.ConversationItem(
                id: "bot-emoji",
                name: "Fox",
                isGroup: false,
                avatar: "🦊",
                unreadCount: 0,
                hotKey: nil
            ),
            MenuBarIPC.ConversationItem(
                id: "grp-team",
                name: "项目群",
                isGroup: true,
                memberAvatars: [
                    MenuBarIPC.AvatarDescriptor(name: "Lulu", avatar: Bot.luluAvatar),
                    MenuBarIPC.AvatarDescriptor(name: "Coder", avatar: "🦊"),
                    MenuBarIPC.AvatarDescriptor(name: "Design", avatar: nil)
                ],
                unreadCount: 12,
                hotKey: nil
            )
        ]

        MenuBarMenuBuilder.populate(
            menu: menu,
            conversations: conversations,
            quickEntryHotKey: nil,
            target: target,
            openChatAction: #selector(DummyTarget.onOpenChat),
            openConversationAction: #selector(DummyTarget.onOpenConversation(_:)),
            openSettingsAction: #selector(DummyTarget.onOpenSettings),
            quitAction: #selector(DummyTarget.onQuit)
        )

        // 打开主窗口 + 分隔线 + 3 个会话 + 分隔线 + 设置 + 退出 = 8 项
        #expect(menu.items.count == 8)
        let conversationItems = Array(menu.items[2...4])
        #expect(conversationItems.map(\.title) == ["Lulu", "Fox", "项目群"])

        for menuItem in conversationItems {
            let image = menuItem.image
            #expect(image != nil)
            #expect(image?.isTemplate == false)
            #expect(image?.size == NSSize(width: MenuBarMenuBuilder.itemIconSize, height: MenuBarMenuBuilder.itemIconSize))
            let rep = image?.representations.first as? NSBitmapImageRep
            #expect(rep?.pixelsWide == Int(MenuBarMenuBuilder.itemIconSize * 2))
            #expect(rep?.pixelsHigh == Int(MenuBarMenuBuilder.itemIconSize * 2))
        }

        #expect(conversationItems[0].badge?.itemCount == 4)
        #expect(conversationItems[1].badge == nil)
        #expect(conversationItems[2].badge?.itemCount == 12)
    }
    #endif
}
