import Foundation
import SwiftUI
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotDesign
#if os(macOS)
import AppKit
#endif

@MainActor
@Suite("`@` 菜单模型、视图高度与 Mac 面板定位")
struct MentionMenuAndPanelTests {
    private func item(
        _ id: String,
        _ category: MentionCategory,
        title: String? = nil,
        disabledReason: String? = nil
    ) -> MentionItem {
        MentionItem(
            id: id,
            category: category,
            title: title ?? id,
            subtitle: "说明",
            symbol: "sparkles",
            referenceName: id,
            disabledReason: disabledReason
        )
    }

    @Test("按分类显式分组，索引与扁平候选一一对应")
    func sectionsGroupByCategoryWithStableIndices() {
        let model = MentionMenuModel()
        let items = [
            item("bot:a", .bot),
            item("cap-reminders", .tool),
            item("cap-calendar", .tool),
            item("skill:x", .skill)
        ]
        model.update(items: items, bots: [])
        #expect(model.sections.map(\.category) == [.bot, .tool, .skill])
        #expect(model.sections.map(\.isFirst) == [true, false, false])
        #expect(model.sections.map { $0.rows.map(\.index) } == [[0], [1, 2], [3]])
        #expect(model.sections.flatMap(\.rows).map(\.id) == items.map(\.id))
    }

    @Test("选中索引初始与移动均跳过禁用项，悬停不触发滚动，内容变化重置回顶部")
    func selectionSkipsDisabledAndTracksRevisions() {
        let model = MentionMenuModel()
        let first = item("a", .bot, disabledReason: "未开启协作")
        let second = item("b", .bot)
        let third = item("c", .tool)
        model.update(items: [first, second, third], bots: [])
        #expect(model.selectedIndex == 1)
        #expect(model.selectedItem == second)

        // 悬停禁用项无效；悬停可用项只改高亮，不递增滚动版本
        let scrollBefore = model.scrollRevision
        model.hover(0)
        #expect(model.selectedIndex == 1)
        model.hover(2)
        #expect(model.selectedIndex == 2)
        #expect(model.scrollRevision == scrollBefore)

        // 方向键移动：向下从 2 折回 1（跳过禁用项 0），并递增滚动版本
        model.moveSelection(by: 1)
        #expect(model.selectedIndex == 1)
        #expect(model.scrollRevision == scrollBefore + 1)
        model.moveSelection(by: -1)
        #expect(model.selectedIndex == 2)

        // 内容变化：重置高亮与内容版本
        let contentBefore = model.contentRevision
        model.update(items: [second, third], bots: [])
        #expect(model.contentRevision == contentBefore + 1)
        #expect(model.selectedIndex == 0)

        // 仅 Bot 列表变化不递增内容版本
        let contentAfter = model.contentRevision
        let bot = Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        model.update(items: [second, third], bots: [bot])
        #expect(model.contentRevision == contentAfter)
        #expect(model.botsByItemId["bot:b"]?.name == "B")

        // 同一查询词下强制重置选中项
        model.hover(1)
        #expect(model.selectedIndex == 1)
        model.update(items: [second, third], bots: [bot], resetSelection: true)
        #expect(model.selectedIndex == 0)
    }

    @Test("确认与点选忽略禁用项，并回调当前高亮项")
    func confirmAndSelectInvokeCallback() {
        let model = MentionMenuModel()
        let disabled = item("a", .bot, disabledReason: "未开启协作")
        let enabled = item("b", .tool)
        var picked: [String] = []
        model.onSelect = { picked.append($0.id) }
        model.update(items: [disabled, enabled], bots: [])
        model.select(disabled)
        #expect(picked.isEmpty)
        model.confirmSelection()
        #expect(picked == ["b"])
        model.select(enabled)
        #expect(picked == ["b", "b"])
    }

    @Test("MentionMenuView 高度贴合真实内容：0/1/3/50 项准确钳制，50→1→50 无残留高度")
    func menuViewHeightTracksFilteredContent() throws {
        #if os(macOS)
        let makeItem: (Int) -> MentionItem = { index in
            MentionItem(
                id: "skill-\(index)",
                category: .skill,
                title: "技能 \(index)",
                subtitle: "说明",
                symbol: "wand.and.stars",
                referenceName: "skill-\(index)"
            )
        }
        let model = MentionMenuModel()
        let host = NSHostingView(
            rootView: MentionMenuView(model: model, maxHeight: DS.Layout.mentionMenuMaxHeight)
                .frame(width: DS.Layout.mentionMenuWidth)
        )

        // 0 项空态
        model.update(items: [], bots: [])
        host.layoutSubtreeIfNeeded()
        let zeroHeight = host.fittingSize.height
        #expect(zeroHeight == MentionMenuView.emptyStateHeight)

        // 1 项 / 2 项 / 3 项：每多一行高度等量增长，严格贴合真实内容
        model.update(items: [makeItem(0)], bots: [])
        host.layoutSubtreeIfNeeded()
        let oneHeight = host.fittingSize.height
        #expect(oneHeight > zeroHeight && oneHeight < DS.Layout.mentionMenuMaxHeight)

        model.update(items: (0..<2).map(makeItem), bots: [])
        host.layoutSubtreeIfNeeded()
        let twoHeight = host.fittingSize.height
        #expect(twoHeight > oneHeight)

        model.update(items: (0..<3).map(makeItem), bots: [])
        host.layoutSubtreeIfNeeded()
        let threeHeight = host.fittingSize.height
        #expect(threeHeight > twoHeight)
        #expect(twoHeight - oneHeight == threeHeight - twoHeight)
        #expect(threeHeight < DS.Layout.mentionMenuMaxHeight)

        // 50 项：内容超过上限，只收缩到最大高度
        let many = (0..<50).map(makeItem)
        model.update(items: many, bots: [])
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == DS.Layout.mentionMenuMaxHeight)

        // 50 → 1：立即收缩到单行高度，无残留测量高度
        model.update(items: [makeItem(0)], bots: [])
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == oneHeight)

        // 1 → 50：再次钳制到上限
        model.update(items: many, bots: [])
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == DS.Layout.mentionMenuMaxHeight)

        // 50 → 0：回到空态高度
        model.update(items: [], bots: [])
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == zeroHeight)
        #endif
    }

    @Test("锚点上方实际可用高度按窗口顶边钳制")
    func availableHeightAboveAnchor() {
        let limits = CGRect(x: 0, y: 14, width: 1000, height: 772)
        let anchor = CGRect(x: 100, y: 200, width: 400, height: 36)
        #expect(AnchoredPanelLayout.availableHeight(above: anchor, spacing: 12, limits: limits) == limits.maxY - (anchor.maxY + 12))
        let nearTop = CGRect(x: 100, y: 760, width: 400, height: 36)
        #expect(AnchoredPanelLayout.availableHeight(above: nearTop, spacing: 12, limits: limits) == 0)
    }

    @Test("Mac 面板底边锚定在输入框顶边上方，X / Y 超出窗口时钳制")
    func anchoredPanelGeometryAnchorsBottomAndClamps() {
        let limits = CGRect(x: 0, y: 14, width: 1000, height: 772)
        let anchor = CGRect(x: 100, y: 200, width: 400, height: 36)

        // 不同高度底边始终贴锚点顶边 + 间距，向上生长
        let short = AnchoredPanelLayout.visibleOrigin(
            visibleSize: CGSize(width: 316, height: 120),
            anchor: anchor,
            placement: .aboveLeading,
            spacing: 12,
            limits: limits
        )
        let tall = AnchoredPanelLayout.visibleOrigin(
            visibleSize: CGSize(width: 316, height: 300),
            anchor: anchor,
            placement: .aboveLeading,
            spacing: 12,
            limits: limits
        )
        #expect(short == CGPoint(x: 100, y: anchor.maxY + 12))
        #expect(tall.x == 100 && tall.y == anchor.maxY + 12)

        // 右边界钳制（左缘对齐）与居中定位
        let nearRight = AnchoredPanelLayout.visibleOrigin(
            visibleSize: CGSize(width: 316, height: 120),
            anchor: CGRect(x: 900, y: 200, width: 100, height: 36),
            placement: .aboveLeading,
            spacing: 12,
            limits: limits
        )
        #expect(nearRight.x == limits.maxX - 316)
        let centered = AnchoredPanelLayout.visibleOrigin(
            visibleSize: CGSize(width: 316, height: 120),
            anchor: anchor,
            placement: .aboveCenter,
            spacing: 12,
            limits: limits
        )
        #expect(centered.x == anchor.midX - 158)

        // 顶边钳制：锚点靠近窗口顶部时整体下移而不越界
        let nearTop = AnchoredPanelLayout.visibleOrigin(
            visibleSize: CGSize(width: 316, height: 300),
            anchor: CGRect(x: 100, y: 760, width: 400, height: 36),
            placement: .aboveLeading,
            spacing: 12,
            limits: limits
        )
        #expect(nearTop.y == limits.maxY - 300)

        // 阴影余量加回窗口外框
        let frame = AnchoredPanelLayout.panelFrame(
            visibleSize: CGSize(width: 316, height: 120),
            anchor: anchor,
            placement: .aboveLeading,
            spacing: 12,
            limits: limits,
            margin: 40
        )
        #expect(frame == CGRect(x: 60, y: anchor.maxY + 12 - 40, width: 396, height: 200))
    }

    @Test("EngineMirror @ 目录缓存用版本号校验：命中不重建，Bot 与共享技能变更递增版本并失效")
    func mentionCatalogCacheUsesRevisions() {
        let mirror = EngineMirror()
        let alice = Bot(id: "alice", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        let bob = Bot(id: "bob", name: "Alice", agentId: "codex", workspacePath: "/tmp/b")
        let def = BotThread(id: alice.id, botId: alice.id, title: alice.name, kind: .default)
        mirror.apply(.bots([alice, bob]))
        mirror.apply(.sharedSkills(["skill-a"]))
        #expect(mirror.botsRevision == 1)
        #expect(mirror.sharedSkillsRevision == 1)

        let target = ChatTarget(bot: alice, thread: def)
        let first = mirror.mentionCatalog(for: target)
        let second = mirror.mentionCatalog(for: target)
        #expect(first == second)
        #expect(first.filter { $0.category == .bot }.map(\.id) == ["bot:bob"])
        #expect(mirror.botsRevision == 1)
        #expect(mirror.sharedSkillsRevision == 1)

        // 重复写入相同集合不递增版本
        #expect(!mirror.apply(.bots([alice, bob])))
        #expect(!mirror.apply(.sharedSkills(["skill-a"])))
        #expect(mirror.botsRevision == 1)
        #expect(mirror.sharedSkillsRevision == 1)

        // 同名 Bot 变更后版本递增并刷新目录 ID
        var renamedBob = bob
        renamedBob.name = "Bob"
        #expect(mirror.apply(.bots([alice, renamedBob])))
        #expect(mirror.botsRevision == 2)
        let afterBots = mirror.mentionCatalog(for: target)
        #expect(afterBots.filter { $0.category == .bot }.map(\.id) == ["bot:bob"])
        #expect(afterBots.filter { $0.category == .bot }.map(\.title) == ["Bob"])

        #expect(mirror.apply(.sharedSkills(["skill-a", "skill-b"])))
        #expect(mirror.sharedSkillsRevision == 2)
        let afterSkills = mirror.mentionCatalog(for: target)
        #expect(afterSkills.filter { $0.category == .skill }.map(\.referenceName) == ["skill-a", "skill-b"])
    }
}
