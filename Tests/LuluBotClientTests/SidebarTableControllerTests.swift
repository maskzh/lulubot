#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import Testing
@testable import LuluBot

@MainActor
@Suite("侧栏统一 NSTableView 容器：行展平、增量更新与原生菜单")
struct SidebarTableControllerTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotClientTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// 剥离行尾注释后的代码行，避免文档注释触发源码守卫误报
    private static func codeLines(_ path: String) throws -> String {
        try source(path)
            .components(separatedBy: .newlines)
            .map { line in
                guard let range = line.range(of: "//") else { return line }
                return String(line[..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    private func ref(_ id: String) -> ConversationRef {
        ConversationRef(serverId: "local", conversationId: id)
    }

    private func home(_ id: String) -> ProjectHomeRef {
        ProjectHomeRef(serverId: "local", projectId: id)
    }

    // MARK: - 增量 diff

    @Test("同模式行序列增量 diff：插入、删除、重排与组合变化")
    func incrementalDiffPlan() {
        let a = ref("a")
        let b = ref("b")
        let c = ref("c")
        let x = ref("x")

        // 插入
        let inserted = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b)], to: [.conversation(a), .conversation(x), .conversation(b)])
        #expect(inserted.removals.isEmpty)
        #expect(inserted.insertions == IndexSet(integer: 1))
        #expect(inserted.moves.isEmpty)

        // 删除
        let removed = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b), .conversation(c)], to: [.conversation(a), .conversation(c)])
        #expect(removed.removals == IndexSet(integer: 1))
        #expect(removed.insertions.isEmpty)
        #expect(removed.moves.isEmpty)

        // 尾部追加
        let appended = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b)], to: [.conversation(a), .conversation(b), .conversation(c)])
        #expect(appended.removals.isEmpty)
        #expect(appended.insertions == IndexSet(integer: 2))
        #expect(appended.moves.isEmpty)

        // 删除 + 插入同行位置
        let replaced = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b), .conversation(c)], to: [.conversation(a), .conversation(x), .conversation(c)])
        #expect(replaced.removals == IndexSet(integer: 1))
        #expect(replaced.insertions == IndexSet(integer: 1))
        #expect(replaced.moves.isEmpty)

        // 纯重排：[a,b,c] → [b,c,a] 只需移动 a（0 → 2）
        let reordered = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b), .conversation(c)], to: [.conversation(b), .conversation(c), .conversation(a)])
        #expect(reordered.removals.isEmpty)
        #expect(reordered.insertions.isEmpty)
        #expect(reordered.moves == [.init(from: 0, to: 2)])

        // 删除 + 重排：[a,b,c] → [c,a] 先删 b（索引 1）剩 [a,c]，再把实时索引 1 的 c 移到 0
        let removeAndMove = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b), .conversation(c)], to: [.conversation(c), .conversation(a)])
        #expect(removeAndMove.removals == IndexSet(integer: 1))
        #expect(removeAndMove.insertions.isEmpty)
        #expect(removeAndMove.moves == [.init(from: 1, to: 0)])

        // 组合校验：顺序执行 remove → move → insert 到真实 NSTableView，零越界且每行细胞顺序严格对齐目标
        let d = ref("d")
        let y = ref("y")
        let z = ref("z")
        let cases: [([SidebarRow], [SidebarRow])] = [
            ([.conversation(a), .conversation(b), .conversation(c)], [.conversation(c), .conversation(a)]),
            ([.conversation(a), .conversation(b), .conversation(c)], [.conversation(c), .conversation(b), .conversation(d)]),
            ([.conversation(a), .conversation(b), .conversation(c), .conversation(d)], [.conversation(d), .conversation(c), .conversation(b), .conversation(a)]),
            ([.conversation(a), .conversation(b), .conversation(c), .conversation(d)], [.conversation(x), .conversation(d), .conversation(y), .conversation(b), .conversation(z)]),
        ]
        for (old, new) in cases {
            let plan = SidebarRowDiff.plan(from: old, to: new)
            // 1. 纯数组顺序模拟
            var sim = old
            for idx in plan.removals.reversed() { sim.remove(at: idx) }
            for move in plan.moves {
                let item = sim.remove(at: move.from)
                sim.insert(item, at: move.to)
            }
            for idx in plan.insertions { sim.insert(new[idx], at: idx) }
            #expect(sim == new)

            // 2. 真实 NSTableView 批量增量更新校验（确保不会越界崩溃且已有 cell 随 move 移动到正确行）
            _ = NSApplication.shared
            final class MockDS: NSObject, NSTableViewDataSource, NSTableViewDelegate {
                var rows: [SidebarRow]
                init(rows: [SidebarRow]) { self.rows = rows }
                func numberOfRows(in _: NSTableView) -> Int { rows.count }
                func tableView(_: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
                    let v = NSTextField(labelWithString: "\(rows[row])")
                    return v
                }
            }
            let ds = MockDS(rows: old)
            let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
            table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")))
            table.rowHeight = 40
            table.dataSource = ds
            table.delegate = ds
            table.reloadData()
            table.layoutSubtreeIfNeeded()

            ds.rows = new
            table.beginUpdates()
            if !plan.removals.isEmpty { table.removeRows(at: plan.removals, withAnimation: []) }
            for move in plan.moves { table.moveRow(at: move.from, to: move.to) }
            if !plan.insertions.isEmpty { table.insertRows(at: plan.insertions, withAnimation: []) }
            table.endUpdates()
            table.layoutSubtreeIfNeeded()

            #expect(table.numberOfRows == new.count)
            for idx in new.indices {
                let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: true) as? NSTextField
                #expect(cell?.stringValue == "\(new[idx])")
            }
        }
    }

    @Test("跨模式切换与列表清空走整表重载，无变化为空计划")
    func reloadPolicyAndCrossMode() {
        let a = ref("a")
        let b = ref("b")
        let swapped = SidebarRowDiff.plan(from: [.conversation(a)], to: [.project(home("p"))], crossMode: true)
        #expect(swapped.reloads)
        #expect(swapped.diff.isEmpty)

        let cleared = SidebarRowDiff.plan(from: [.conversation(a)], to: [], crossMode: false)
        #expect(cleared.reloads)
        #expect(cleared.diff.isEmpty)

        let firstFill = SidebarRowDiff.plan(from: [], to: [.conversation(a)], crossMode: false)
        #expect(firstFill.reloads)

        let unchanged = SidebarRowDiff.plan(from: [.conversation(a), .conversation(b)], to: [.conversation(a), .conversation(b)], crossMode: false)
        #expect(unchanged.isEmpty)
        #expect(!unchanged.reloads)
    }

    // MARK: - 行展平

    @Test("项目树展平：展开 / 折叠、暂无会话占位、已归档分区与只读子行")
    func projectTreeFlatten() {
        let activeHome = home("active")
        let archivedHome = home("archived")
        let active = [SidebarProjectBuildItem(home: activeHome, threadIds: ["t1", "t2"])]
        let archived = [SidebarProjectBuildItem(home: archivedHome, threadIds: ["a1"])]

        let expanded = SidebarRowBuilder.projectRows(
            active: active,
            archived: archived,
            collapsedActiveKeys: [],
            showsArchived: false,
            expandedArchivedKeys: []
        )
        #expect(expanded == [
            .project(activeHome),
            .projectThread(activeHome, "t1"),
            .projectThread(activeHome, "t2"),
            .archivedHeader,
        ])

        let collapsed = SidebarRowBuilder.projectRows(
            active: active,
            archived: archived,
            collapsedActiveKeys: [activeHome.compositeKey],
            showsArchived: false,
            expandedArchivedKeys: []
        )
        #expect(collapsed == [.project(activeHome), .archivedHeader])

        let emptyProject = SidebarRowBuilder.projectRows(
            active: [SidebarProjectBuildItem(home: activeHome, threadIds: [])],
            archived: [],
            collapsedActiveKeys: [],
            showsArchived: false,
            expandedArchivedKeys: []
        )
        #expect(emptyProject == [.project(activeHome), .projectEmpty(activeHome)])

        let archivedCollapsed = SidebarRowBuilder.projectRows(
            active: [],
            archived: archived,
            collapsedActiveKeys: [],
            showsArchived: true,
            expandedArchivedKeys: []
        )
        #expect(archivedCollapsed == [.archivedHeader, .archivedProject(archivedHome)])

        let archivedExpanded = SidebarRowBuilder.projectRows(
            active: [],
            archived: archived,
            collapsedActiveKeys: [],
            showsArchived: true,
            expandedArchivedKeys: [archivedHome.compositeKey]
        )
        #expect(archivedExpanded == [
            .archivedHeader,
            .archivedProject(archivedHome),
            .projectThread(archivedHome, "a1"),
        ])

        let noProjects = SidebarRowBuilder.projectRows(
            active: [],
            archived: [],
            collapsedActiveKeys: [],
            showsArchived: false,
            expandedArchivedKeys: []
        )
        #expect(noProjects.isEmpty)
    }

    @Test("搜索结果展平：项目 / 制品 / 消息命中三组顺序与等待尾部行")
    func searchFlatten() {
        let projectHome = home("p1")
        let artifact = SidebarArtifactRef(serverId: "local", id: "art-1")
        let groupRef = ref("bot-a")
        let input = SidebarSearchBuildInput(
            projects: [projectHome],
            artifacts: [artifact],
            messageGroups: [.init(ref: groupRef, hitIds: ["h1", "h2"])],
            isAwaiting: true
        )
        #expect(SidebarRowBuilder.searchRows(input) == [
            .searchProjectsHeader,
            .searchProject(projectHome),
            .searchArtifactsHeader,
            .searchArtifact(serverId: "local", id: "art-1"),
            .searchMessageGroup(groupRef),
            .searchMessageHit(groupRef, "h1"),
            .searchMessageHit(groupRef, "h2"),
            .searchLoading,
        ])

        // 无任何结果时只由空态 / 等待遮罩承载，不追加加载行
        let awaitingEmpty = SidebarSearchBuildInput(projects: [], artifacts: [], messageGroups: [], isAwaiting: true)
        #expect(SidebarRowBuilder.searchRows(awaitingEmpty).isEmpty)

        // 已拿到结果后结束加载行
        let finished = SidebarSearchBuildInput(
            projects: [projectHome],
            artifacts: [],
            messageGroups: [],
            isAwaiting: false
        )
        #expect(SidebarRowBuilder.searchRows(finished) == [.searchProjectsHeader, .searchProject(projectHome)])
    }

    // MARK: - 原生菜单

    @Test("表格级 menuNeedsUpdate 按 clickedRow 动态重建菜单项，支持分隔线与子菜单")
    func tableMenuNeedsUpdate() {
        let host = SidebarTableMenu()
        let conversationRef = ref("bot-a")
        let projectHome = home("p1")
        host.rows = [.conversation(conversationRef), .project(projectHome), .searchLoading]
        var clickedRow = 0
        host.clickedRowProvider = { clickedRow }
        host.modelProvider = { row in
            switch row {
            case .conversation:
                return MenuModel(elements: [
                    .action(title: "置顶", icon: .systemImage("pin")) {},
                    .separator,
                    .action(title: "删除 Bot", icon: .systemImage("trash"), role: .destructive) {},
                ])
            case .project:
                return MenuModel(elements: [
                    .submenu(title: "新建会话", icon: .systemImage("plus.bubble"), elements: [
                        .action(title: "成员", icon: nil) {},
                    ]),
                ])
            default:
                return nil
            }
        }

        host.menuNeedsUpdate(host.menu)
        #expect(host.menu.delegate === host)
        #expect(host.menu.autoenablesItems == false)
        #expect(host.menu.items.count == 3)
        #expect(host.menu.items[0].title == "置顶")
        #expect(host.menu.items[1].isSeparatorItem)
        #expect(host.menu.items[2].title == "删除 Bot")

        // 切到项目行同一菜单实例按新模型重建
        clickedRow = 1
        host.menuNeedsUpdate(host.menu)
        #expect(host.menu.items.count == 1)
        #expect(host.menu.items[0].title == "新建会话")
        #expect(host.menu.items[0].submenu?.items.first?.title == "成员")

        // 无菜单行与越界索引清空菜单
        clickedRow = 2
        host.menuNeedsUpdate(host.menu)
        #expect(host.menu.items.isEmpty)
        clickedRow = 99
        host.menuNeedsUpdate(host.menu)
        #expect(host.menu.items.isEmpty)
    }

    // MARK: - 行高

    @Test("每种行都有正数且稳定的固定高度")
    func rowHeightsAreDeterministic() {
        let conversationRef = ref("bot-a")
        let projectHome = home("p1")
        let rows: [SidebarRow] = [
            .conversation(conversationRef),
            .project(projectHome),
            .projectThread(projectHome, "t1"),
            .projectEmpty(projectHome),
            .archivedHeader,
            .archivedProject(projectHome),
            .searchProjectsHeader,
            .searchProject(projectHome),
            .searchArtifactsHeader,
            .searchArtifact(serverId: "local", id: "a1"),
            .searchMessageGroup(conversationRef),
            .searchMessageHit(conversationRef, "h1"),
            .searchLoading,
        ]
        for row in rows {
            let height = SidebarRowHeights.height(for: row)
            #expect(height > 0)
            #expect(height == SidebarRowHeights.height(for: row))
        }
        // 同一种类共享固定高度，不随行 id 变化
        #expect(SidebarRowHeights.height(for: .conversation(conversationRef)) == SidebarRowHeights.height(for: .conversation(ref("bot-b"))))
        #expect(SidebarRowHeights.height(for: .project(projectHome)) == SidebarRowHeights.height(for: .archivedProject(home("p2"))))
    }

    // MARK: - 源码守卫

    @Test("侧栏列表已移除违规滚动边缘效果，表格行不再挂载 NativeContextMenuOverlay")
    func sidebarSourceGuards() throws {
        let sidebarFiles = [
            "Sources/LuluBot/UI/SidebarTableController.swift",
            "Sources/LuluBot/UI/SidebarTableMenu.swift",
            "Sources/LuluBot/UI/SidebarTableRows.swift",
            "Sources/LuluBot/UI/SidebarRowHeights.swift",
            "Sources/LuluBot/UI/SidebarRows.swift",
            "Sources/LuluBot/UI/SidebarLists.swift",
            "Sources/LuluBot/UI/SidebarProjectTree.swift",
            "Sources/LuluBot/UI/SidebarView.swift",
        ]
        for path in sidebarFiles {
            let code = try Self.codeLines(path)
            #expect(!code.contains(".scrollEdgeEffectStyle"), "\(path) 不应使用系统滚动边缘效果")
            #expect(!code.contains(".nativeContextActions"), "\(path) 的表格行不应挂载原生右键菜单覆盖层")
            #expect(!code.contains("NativeContextMenuOverlay"), "\(path) 的表格行不应挂载 NativeContextMenuOverlay")
        }
        // 项目独立窗口仍保留行级右键菜单，但仅菜单闭包非 nil 时挂载
        let projectWindow = try Self.codeLines("Sources/LuluBot/UI/ProjectWindowViews.swift")
        #expect(projectWindow.contains("if let menu"))
        #expect(projectWindow.contains(".nativeContextActions(menu)"))
        #expect(projectWindow.contains("var menu: (@MainActor () -> MenuModel)?"))

        // 统一表格使用 NSTableView 增量更新与单一菜单委托
        let controller = try Self.source("Sources/LuluBot/UI/SidebarTableController.swift")
        for token in ["beginUpdates()", "endUpdates()", "removeRows(at:", "insertRows(at:", "moveRow(at:", "selectionHighlightStyle = .none", "intercellSpacing = NSSize(width: 0, height: SidebarMetrics.rowSpacing)", "SidebarScrollView"] {
            #expect(controller.contains(token), "SidebarTableController 缺少 \(token)")
        }
        let menu = try Self.source("Sources/LuluBot/UI/SidebarTableMenu.swift")
        #expect(menu.contains("NSMenuDelegate"))
        #expect(menu.contains("func menuNeedsUpdate"))

        // 侧栏边缘柔化复用 EdgeFadeView 并传入侧栏底色
        let edgeFade = try Self.source("Sources/LuluBot/UI/EdgeFade.swift")
        #expect(edgeFade.contains("color: @escaping () -> NSColor = { DS.Surface.pageBackgroundNSColor }"))
        let tokens = try Self.source("Sources/LuluBotDesign/DesignTokens.swift")
        #expect(tokens.contains("sidebarBackgroundNSColor"))
        #expect(controller.contains("DS.Surface.sidebarBackgroundNSColor"))
    }
}
#endif
