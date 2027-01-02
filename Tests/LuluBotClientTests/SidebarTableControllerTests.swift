#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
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

        // 菜单展开时通知圆角高亮框定位到命中行，关闭后恢复 -1
        var highlightedRows: [Int] = []
        host.onHighlightRowChange = { highlightedRows.append($0) }
        host.menuWillOpen(host.menu)
        host.menuDidClose(host.menu)
        #expect(highlightedRows == [1, -1])

        // 圆角高亮框几何与行卡片内缩 / 内描边严格对齐
        let highlight = SidebarTableView.contextMenuHighlightRect(forRowRect: CGRect(x: 0, y: 20, width: 260, height: 54))
        let halfLine = SidebarTableView.contextMenuHighlightLineWidth / 2
        #expect(highlight.minX == SidebarMetrics.listHorizontalPadding + halfLine)
        #expect(highlight.maxX == 260 - SidebarMetrics.listHorizontalPadding - halfLine)
        #expect(highlight.minY == 20 + halfLine)
        #expect(highlight.maxY == 74 - halfLine)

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

    @Test("定时胶囊与模型标签不撑高标题行，且全装饰对话行高度不超过侧栏固定行高")
    func badgesDoNotInflateTitleRowOrOverflowFixedRowHeight() {
        _ = NSApplication.shared
        let rowWidth = WindowLayout.sidebarWidth - SidebarMetrics.listHorizontalPadding * 2

        func measureHeight<V: View>(_ view: V, width: CGFloat? = nil) -> CGFloat {
            let root: AnyView = width.map { AnyView(view.frame(width: $0)) } ?? AnyView(view)
            let host = NSHostingView(rootView: root)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        let headlineHeight = measureHeight(Text("Lulu").font(.headline).lineLimit(1))
        let deepseekTagHeight = measureHeight(BotModelTag(summary: BotModelSummary(
            displayName: "Flash",
            rawModelId: "deepseek-chat",
            effort: .medium
        )))
        let claudeTagHeight = measureHeight(BotModelTag(summary: BotModelSummary(
            displayName: "Opus",
            rawModelId: "claude-opus-4-6",
            effort: .high
        )))
        let scheduleBadgeHeight = measureHeight(BotScheduleBadge(enabledCount: 2))
        let scheduleAlertHeight = measureHeight(BotScheduleBadge(enabledCount: 0, alertLevel: .error))

        #expect(
            deepseekTagHeight <= headlineHeight,
            "BotModelTag(deepseek=\(deepseekTagHeight), claude=\(claudeTagHeight)) 不应撑高 .headline(\(headlineHeight))"
        )
        #expect(
            scheduleBadgeHeight <= headlineHeight,
            "BotScheduleBadge(\(scheduleBadgeHeight)) 不应撑高 .headline(\(headlineHeight))"
        )
        #expect(
            scheduleAlertHeight <= headlineHeight,
            "告警态 BotScheduleBadge(\(scheduleAlertHeight)) 不应撑高 .headline(\(headlineHeight))"
        )

        // 构造含 Lulu 头像 + Agent 图标 + DeepSeek 模型标签 + 定时任务胶囊 + 置顶 + 2 行中文摘要 + 未读角标的全装饰对话行
        let bot = Bot(id: "lulu", name: "Lulu", agentId: "codex", workspacePath: "/tmp/lulu", avatar: Bot.luluAvatar)
        let agent = ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)
        let modelOnlyData = ConversationListItemData(
            bot: bot,
            subtitle: "今日日程 (12-29)：无 未完成提醒 使用GG给GV发短信（双向保号）· 到期提醒测试溢出",
            lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
            isPinned: false,
            unreadCount: 0,
            badgeState: .idle,
            agent: agent,
            modelSummary: BotModelSummary(
                displayName: "Flash",
                rawModelId: "deepseek-chat",
                effort: .medium
            ),
            enabledScheduleCount: 0,
            scheduleAlertLevel: nil
        )
        let fullData = ConversationListItemData(
            bot: bot,
            subtitle: "今日日程 (12-29)：无 未完成提醒 使用GG给GV发短信（双向保号）· 到期提醒测试溢出",
            lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
            isPinned: true,
            unreadCount: 12,
            badgeState: .idle,
            agent: agent,
            modelSummary: BotModelSummary(
                displayName: "Flash",
                rawModelId: "deepseek-chat",
                effort: .medium
            ),
            enabledScheduleCount: 2,
            scheduleAlertLevel: nil
        )
        let modelOnlyRow = SidebarConversationRow(
            data: modelOnlyData,
            ref: ref("lulu"),
            isSelected: false,
            showsServerName: false,
            serverName: "",
            help: "Lulu",
            onSelect: {},
            onOpenWindow: {}
        )
        let fullRow = SidebarConversationRow(
            data: fullData,
            ref: ref("lulu"),
            isSelected: true,
            showsServerName: false,
            serverName: "",
            help: "Lulu",
            onSelect: {},
            onOpenWindow: {}
        )
        let modelOnlyRowHeight = ceil(measureHeight(modelOnlyRow, width: rowWidth))
        let fullRowHeight = ceil(measureHeight(fullRow, width: rowWidth))
        let fixedHeight = SidebarRowHeights.height(for: .conversation(ref("lulu")))
        #expect(
            fullRowHeight <= fixedHeight,
            "全装饰对话行高度(\(fullRowHeight)) / 仅模型标签行(\(modelOnlyRowHeight)) 超过 SidebarRowHeights 固定行高(\(fixedHeight))"
        )
        #expect(
            fullRowHeight == modelOnlyRowHeight,
            "全装饰对话行(\(fullRowHeight)) 应与仅模型标签行(\(modelOnlyRowHeight)) 严格等高"
        )
    }

    @Test("项目树子行短单行 / 长摘要截断 / 未读与派单前缀严格等高且不超过固定行高")
    func projectThreadRowHeightsAreStable() {
        _ = NSApplication.shared
        let rowWidth = WindowLayout.sidebarWidth - SidebarMetrics.listHorizontalPadding * 2
        let bot = Bot(id: "sample-bot", name: "示例 Bot", agentId: "codex", workspacePath: "/tmp/sample-bot")
        let thread = BotThread(id: "sample-thread", botId: bot.id, projectId: "sample-project", title: "示例会话", kind: .user)

        func makeRow(
            statusLevel: ProjectHomeRowStatus,
            statusText: String,
            prefixText: String?,
            summary: String,
            unreadCount: Int
        ) -> ProjectHomeRow {
            ProjectHomeRow(
                thread: thread,
                bot: bot,
                dispatcher: nil,
                statusLevel: statusLevel,
                statusText: statusText,
                prefixText: prefixText,
                summary: summary,
                unreadCount: unreadCount,
                lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        func measure(_ row: ProjectHomeRow) -> CGFloat {
            let view = ProjectWindowThreadRow(
                row: row,
                isSelected: false,
                isProjectActive: true,
                onSelect: {}
            )
            .frame(width: rowWidth)
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            return ceil(host.fittingSize.height)
        }

        let shortRow = makeRow(statusLevel: .working, statusText: "Thinking", prefixText: nil, summary: "", unreadCount: 0)
        let longRow = makeRow(
            statusLevel: .idle,
            statusText: "空闲",
            prefixText: nil,
            summary: String(repeating: "这是一段用于测高的超长中文会话摘要内容，", count: 12),
            unreadCount: 0
        )
        let decoratedRow = makeRow(
            statusLevel: .waitingConfirmation,
            statusText: "等你确认",
            prefixText: "Lumi → 示例 Bot",
            summary: "这是一段用于测高的中文摘要",
            unreadCount: 99
        )

        let shortHeight = measure(shortRow)
        let longHeight = measure(longRow)
        let decoratedHeight = measure(decoratedRow)
        let fixedHeight = SidebarRowHeights.height(for: .projectThread(home("sample-project"), "sample-thread"))

        #expect(shortHeight == longHeight, "单行(\(shortHeight)) 与长摘要截断(\(longHeight)) 应严格等高")
        #expect(decoratedHeight == shortHeight, "未读角标与派单前缀(\(decoratedHeight)) 不应撑高子行(\(shortHeight))")
        #expect(shortHeight <= fixedHeight, "子行高度(\(shortHeight)) 超过固定行高(\(fixedHeight))")
    }

    @Test("项目父行展开 / 折叠与未读角标均严格等高且不超过固定行高")
    func projectParentRowHeightsAreStable() {
        _ = NSApplication.shared
        let rowWidth = WindowLayout.sidebarWidth - SidebarMetrics.listHorizontalPadding * 2
        let project = Project(id: "sample-project", name: "示例项目", leadBotId: "sample-bot")

        func makeData(unreadCount: Int) -> ProjectListItemData {
            let overview = ProjectOverview(
                project: project,
                leadName: "示例 Bot",
                memberCount: 3,
                isBusy: true,
                unreadCount: unreadCount
            )
            return ProjectListItemData(
                project: project,
                overview: overview,
                latestActivity: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        func measure(_ data: ProjectListItemData, isExpanded: Bool) -> CGFloat {
            let view = SidebarProjectParentRow(
                data: data,
                isSelected: false,
                isExpanded: isExpanded,
                isProjectActive: true,
                helpText: "示例项目",
                newThreadMenuAnchor: NativeMenuAnchorBox(),
                onToggleExpand: {},
                onNewThread: {},
                onShowInfo: {}
            )
            .frame(width: rowWidth)
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            return ceil(host.fittingSize.height)
        }

        let expanded = measure(makeData(unreadCount: 0), isExpanded: true)
        let collapsed = measure(makeData(unreadCount: 0), isExpanded: false)
        let unreadExpanded = measure(makeData(unreadCount: 99), isExpanded: true)
        let unreadCollapsed = measure(makeData(unreadCount: 99), isExpanded: false)
        let fixedHeight = SidebarRowHeights.height(for: .project(home("sample-project")))

        #expect(expanded == collapsed, "展开(\(expanded)) 与折叠(\(collapsed)) 应严格等高")
        #expect(unreadExpanded == expanded, "未读角标不应撑高展开态父行(\(unreadExpanded) / \(expanded))")
        #expect(unreadCollapsed == collapsed, "未读角标不应撑高折叠态父行(\(unreadCollapsed) / \(collapsed))")
        #expect(expanded <= fixedHeight, "父行高度(\(expanded)) 超过固定行高(\(fixedHeight))")
    }

    @Test("项目父行组间留白在悬停高亮与悬停区域之外，高亮块上下对称")
    func projectParentRowGroupSpacingOutsideHover() throws {
        let source = try Self.codeLines("Sources/LuluBot/UI/SidebarProjectTree.swift")
        let spacing = try #require(source.range(of: ".padding(.top, SidebarMetrics.projectGroupSpacing)"))
        let hover = try #require(source.range(of: ".hoverRow(in: shape, isSelected: isSelected)"))
        let onHover = try #require(source.range(of: ".onHover { isHovering = $0 }"))
        #expect(hover.lowerBound < spacing.lowerBound)
        #expect(onHover.lowerBound < spacing.lowerBound)

        // 右键圆角高亮框同样扣除项目父行顶部的组间留白（活跃与已归档项目父行），其余行不扣
        let home = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        #expect(SidebarRow.project(home).contentTopInset == SidebarMetrics.projectGroupSpacing)
        #expect(SidebarRow.archivedProject(home).contentTopInset == SidebarMetrics.projectGroupSpacing)
        #expect(SidebarRow.projectThread(home, "t-1").contentTopInset == 0)
        let rowRect = CGRect(x: 0, y: 20, width: 260, height: 60)
        let halfLine = SidebarTableView.contextMenuHighlightLineWidth / 2
        let inset = SidebarTableView.contextMenuHighlightRect(forRowRect: rowRect, topInset: SidebarMetrics.projectGroupSpacing)
        #expect(inset.minY == 20 + SidebarMetrics.projectGroupSpacing + halfLine)
        #expect(inset.maxY == 80 - halfLine)
    }

    @Test("侧栏宽度持久化：无记录用默认宽度，有记录按记录恢复并夹在可拖拽范围内")
    func sidebarWidthRestoresFromDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "sidebar-width-\(UUID().uuidString)"))
        #expect(ChatSplitWindowController.restoredSidebarWidth(defaults: defaults) == WindowLayout.sidebarWidth)
        ChatSplitWindowController.saveSidebarWidth(300, defaults: defaults)
        #expect(ChatSplitWindowController.restoredSidebarWidth(defaults: defaults) == 300)
        ChatSplitWindowController.saveSidebarWidth(999, defaults: defaults)
        #expect(ChatSplitWindowController.restoredSidebarWidth(defaults: defaults) == WindowLayout.sidebarMaxWidth)
        ChatSplitWindowController.saveSidebarWidth(10, defaults: defaults)
        #expect(ChatSplitWindowController.restoredSidebarWidth(defaults: defaults) == WindowLayout.sidebarMinWidth)
    }

    @Test("首行为项目父行时列表顶部扣除组间留白，与对话列表顶部同高")
    func firstProjectRowGroupSpacingCollapsesIntoTopInset() {
        let home = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let base = SidebarMetrics.listContentTopInset(showsSearch: false)
        #expect(SidebarTableController.effectiveTopInset(base: base, firstRow: .project(home)) == base - SidebarMetrics.projectGroupSpacing)
        #expect(SidebarTableController.effectiveTopInset(base: base, firstRow: .conversation(ConversationRef(serverId: "local", conversationId: "c-1"))) == base)
        #expect(SidebarTableController.effectiveTopInset(base: base, firstRow: nil) == base)
    }

    @Test("项目树与项目独立窗口左对齐参数契约：无缩进且 28pt 图标与标题同列")
    func projectTreeAlignmentContract() throws {
        #expect(SidebarMetrics.projectTreeDisclosureWidth == DS.FontSize.lg)
        #expect(SidebarMetrics.projectTreeAvatarSize == DS.Avatar.lg)
        #expect(SidebarMetrics.projectTreeRowVerticalPadding == DS.Spacing.sm)

        // 主窗口项目树父行、子行与项目独立窗口头部 / 列表行共用同一外缘 8 + 内边距 6 = 14，
        // 图标 / 头像 14..42（28pt），间距 8 后标题统一起于 50
        let listPadding = SidebarMetrics.listHorizontalPadding
        let iconLeading = listPadding + SidebarMetrics.rowHorizontalPadding
        let titleLeading = iconLeading + SidebarMetrics.projectTreeAvatarSize + DS.Spacing.md
        #expect(iconLeading == 14)
        #expect(titleLeading == 50)

        // 源码契约：父行已移除左侧折叠三角，右侧折叠箭头无论展开/折叠均常驻显示；子行无缩进且共享 28pt 头像与单行紧凑规范
        let treeSource = try Self.codeLines("Sources/LuluBot/UI/SidebarProjectTree.swift")
        #expect(!treeSource.contains("projectTreeChevronWidth"))
        #expect(!treeSource.contains("projectTreeIndent"))
        #expect(!treeSource.contains("ProjectIcon"))
        #expect(treeSource.contains("avatarColumnWidth: SidebarMetrics.projectTreeAvatarSize"))
        #expect(!treeSource.contains("isHovering || !isExpanded"))
        #expect(treeSource.contains("rotationEffect(.degrees(isExpanded ? 90 : 0))"))
        #expect(treeSource.contains(".padding(.trailing, DS.Spacing.xs)"))
        let viewsSource = try Self.codeLines("Sources/LuluBot/UI/ProjectWindowViews.swift")
        #expect(!viewsSource.contains("enum Style"))
        #expect(!viewsSource.contains("leadingInset"))
        #expect(viewsSource.contains(".padding(.horizontal, SidebarMetrics.rowHorizontalPadding)"))
        #expect(viewsSource.contains("ProjectThreadRow(row: row, metrics: .sidebar)"))
        #expect(viewsSource.contains(".padding(.vertical, SidebarMetrics.projectTreeRowVerticalPadding)"))
        // 顶行保留 12pt 外边距，projectInfoRow 与归档提示共用 8pt 外缘，列表外缘由复用的 SidebarTableCellView 提供
        #expect(viewsSource.contains(".padding(.horizontal, SidebarMetrics.horizontalPadding)"))
        let listHorizontalPaddingUses = viewsSource.components(separatedBy: ".padding(.horizontal, SidebarMetrics.listHorizontalPadding)").count - 1
        #expect(listHorizontalPaddingUses >= 2)
        #expect(viewsSource.contains("SidebarTableHost("))
        #expect(!viewsSource.contains("LazyVStack"))
        let heightsSource = try Self.codeLines("Sources/LuluBot/UI/SidebarRowHeights.swift")
        #expect(!heightsSource.contains("projectTreeIndent"))
    }

    @Test("侧栏列表顶部留白收口进滚动视图，悬浮顶部控件高度与首行位置确定性一致")
    func sidebarListTopInsetContract() throws {
        #expect(SidebarMetrics.listTopInset == DS.Spacing.xl)
        let collapsedHeader = WindowLayout.sidebarHeaderHeight
            + DS.Spacing.md
            + SidebarMetrics.switcherItemHeight
            + SidebarMetrics.switcherTrackPadding * 2
        #expect(SidebarMetrics.floatingHeaderHeight(showsSearch: false) == collapsedHeader)
        #expect(
            SidebarMetrics.floatingHeaderHeight(showsSearch: true)
                == collapsedHeader + DS.Spacing.md + SidebarMetrics.searchFieldHeight
        )
        #expect(
            SidebarMetrics.listContentTopInset(showsSearch: false)
                == SidebarMetrics.floatingHeaderHeight(showsSearch: false) + SidebarMetrics.listTopInset
        )
        #expect(
            SidebarMetrics.listContentTopInset(showsSearch: true)
                == SidebarMetrics.floatingHeaderHeight(showsSearch: true) + SidebarMetrics.listTopInset
        )

        for showsSearch in [false, true] {
            let insets = SidebarTableController.scrollContentInsets(showsSearch: showsSearch)
            #expect(insets.top == SidebarMetrics.listContentTopInset(showsSearch: showsSearch))
            #expect(insets.left == 0)
            #expect(insets.bottom == DS.Spacing.sm)
            #expect(insets.right == 0)
        }

        let controller = try Self.codeLines("Sources/LuluBot/UI/SidebarTableController.swift")
        #expect(controller.contains("scrollView.contentInsets = Self.contentInsets(top: effectiveTopContentInset)"))
        #expect(controller.contains("scrollView.contentInsets = Self.contentInsets(top: newTop)"))
        #expect(controller.contains("clipView.scroll(to: newOrigin)"))
        #expect(controller.contains("func update(showsSearch: Bool)"))
        #expect(!controller.contains("GeometryReader"))

        // 顶部控件透明悬浮在完整高度的列表之上，渐隐层与头部不拦截命中
        let sidebar = try Self.codeLines("Sources/LuluBot/UI/SidebarView.swift")
        #expect(sidebar.contains("ZStack(alignment: .top) {"))
        #expect(sidebar.contains("EdgeFadeOverlay("))
        #expect(sidebar.contains("edge: .top"))
        #expect(sidebar.contains("edgeInset: WindowLayout.sidebarHeaderHeight"))
        #expect(sidebar.contains("height: SidebarMetrics.floatingHeaderHeight(showsSearch: isSearchVisible) + WindowLayout.edgeFadeFeather"))
        #expect(sidebar.contains("color: DS.Surface.sidebarBackground"))
        #expect(sidebar.contains(".allowsHitTesting(false)"))
        #expect(!sidebar.contains("WindowDragGesture"))
        let headerStart = try #require(sidebar.range(of: "private struct SidebarHeader"))
        let searchStart = try #require(sidebar.range(of: "private struct SidebarSearchBar"))
        let headerBlock = String(sidebar[headerStart.lowerBound..<searchStart.lowerBound])
        let searchBlock = String(sidebar[searchStart.lowerBound...])
        #expect(!headerBlock.contains(".padding(.bottom"))
        #expect(!headerBlock.contains(".background"))
        // 搜索框顶部与三入口拉开间距，底部不留内补，结果同样可滚到搜索框下缘
        #expect(searchBlock.contains(".padding(.top, DS.Spacing.md)"))
        #expect(!searchBlock.contains(".padding(.bottom"))
        #expect(!searchBlock.contains(".background"))
        // 侧栏纵向容器零间距，悬浮层覆盖在列表之上
        #expect(sidebar.contains("VStack(spacing: 0) {"))

        // 分段切换器保留原版手写轨道与选中态白胶囊，使用不透明令牌且不使用原生分段控件或玻璃
        let chrome = try Self.codeLines("Sources/LuluBot/UI/SidebarChrome.swift")
        #expect(chrome.contains(".background(DS.Surface.sidebarSegmentTrackFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))"))
        #expect(chrome.contains("DS.Surface.sidebarSegmentFill"))
        #expect(chrome.contains("SidebarMetrics.switcherTrackPadding"))
        #expect(chrome.contains("SidebarMetrics.switcherItemHeight"))
        #expect(!chrome.contains("NSSegmentedControl"))
        #expect(!chrome.contains(".glassEffect"))

        // 外轨与选中态胶囊在浅色 / 深色外观下均为完全不透明，避免列表滚动内容穿透按钮组
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            var trackAlpha: CGFloat = 0
            var segmentAlpha: CGFloat = 0
            appearance.performAsCurrentDrawingAppearance {
                trackAlpha = (NSColor(DS.Surface.sidebarSegmentTrackFill).usingColorSpace(.sRGB) ?? .clear).alphaComponent
                segmentAlpha = (NSColor(DS.Surface.sidebarSegmentFill).usingColorSpace(.sRGB) ?? .clear).alphaComponent
            }
            #expect(trackAlpha == 1, "\(appearanceName.rawValue) 下外轨底色应完全不透明")
            #expect(segmentAlpha == 1, "\(appearanceName.rawValue) 下选中胶囊底色应完全不透明")
        }

        // 聊天顶栏「更多」菜单包含重命名入口，项目会话行悬停支持飞书风右侧「完成」钩号
        let topBar = try Self.codeLines("Sources/LuluBot/UI/ChatTopBar.swift")
        #expect(topBar.contains("canRenameThread(target.thread)"))
        #expect(topBar.contains(#"title: L("重命名", "Rename")"#))
        let projectViews = try Self.codeLines("Sources/LuluBot/UI/ProjectWindowViews.swift")
        #expect(projectViews.contains(#"Image(systemName: "checkmark")"#))
        #expect(projectViews.contains("SidebarMetrics.completeActionFadeWidth"))
        #expect(projectViews.contains("SidebarMetrics.completeActionReservedWidth"))

        // 制品筛选短列表与表格列表共用动态顶部留白，底部保持 8pt
        let lists = try Self.codeLines("Sources/LuluBot/UI/SidebarLists.swift")
        let artifactStart = try #require(lists.range(of: "struct SidebarArtifactFilterList"))
        let artifactEnd = try #require(lists.range(of: "enum SidebarSearchSectionKind"))
        let artifactBlock = String(lists[artifactStart.lowerBound..<artifactEnd.lowerBound])
        #expect(artifactBlock.contains(".padding(.top, SidebarMetrics.listContentTopInset(showsSearch: showsSearch))"))
        #expect(artifactBlock.contains(".padding(.bottom, DS.Spacing.md)"))
    }

    @Test("搜索框展开 / 收起时顶部内边距动态更新，顶部附近贴住新留白、远距滚动保持文档位移")
    func topContentInsetDynamicUpdate() {
        let collapsed = SidebarTableController.scrollContentInsets(showsSearch: false).top
        let expanded = SidebarTableController.scrollContentInsets(showsSearch: true).top
        #expect(expanded - collapsed == SidebarMetrics.searchFieldHeight + DS.Spacing.md)

        // 顶部静止：展开 / 收起始终贴住新的顶部留白
        let expandedFromTop = SidebarTableController.clipOriginPreservingTop(
            origin: CGPoint(x: 0, y: -collapsed),
            previousTopInset: collapsed,
            newTopInset: expanded
        )
        #expect(expandedFromTop == CGPoint(x: 0, y: -expanded))
        let collapsedFromTop = SidebarTableController.clipOriginPreservingTop(
            origin: CGPoint(x: 0, y: -expanded),
            previousTopInset: expanded,
            newTopInset: collapsed
        )
        #expect(collapsedFromTop == CGPoint(x: 0, y: -collapsed))

        // 顶部附近（小幅滚动）：回到新的顶部留白
        let nearTop = SidebarTableController.clipOriginPreservingTop(
            origin: CGPoint(x: 0, y: -collapsed + SidebarTableController.nearTopTolerance / 2),
            previousTopInset: collapsed,
            newTopInset: expanded
        )
        #expect(nearTop == CGPoint(x: 0, y: -expanded))

        // 远离顶部：可见文档位移保持不变，不跳回顶部
        let scrolled: CGFloat = 240
        let expandedOrigin = SidebarTableController.clipOriginPreservingTop(
            origin: CGPoint(x: 0, y: scrolled - collapsed),
            previousTopInset: collapsed,
            newTopInset: expanded
        )
        #expect(abs((expandedOrigin.y + expanded) - scrolled) < 0.001)
        let collapsedOrigin = SidebarTableController.clipOriginPreservingTop(
            origin: expandedOrigin,
            previousTopInset: expanded,
            newTopInset: collapsed
        )
        #expect(abs((collapsedOrigin.y + collapsed) - scrolled) < 0.001)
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
            "Sources/LuluBot/UI/ProjectWindowViews.swift",
        ]
        for path in sidebarFiles {
            let code = try Self.codeLines(path)
            #expect(!code.contains(".scrollEdgeEffectStyle"), "\(path) 不应使用系统滚动边缘效果")
            #expect(!code.contains(".nativeContextActions"), "\(path) 的表格行不应挂载原生右键菜单覆盖层")
            #expect(!code.contains("NativeContextMenuOverlay"), "\(path) 的表格行不应挂载 NativeContextMenuOverlay")
        }

        // 统一表格使用 NSTableView 增量更新与单一菜单委托，且自定义 menu(for:) 消除系统方形右键高亮框
        let controller = try Self.source("Sources/LuluBot/UI/SidebarTableController.swift")
        for token in ["beginUpdates()", "endUpdates()", "removeRows(at:", "insertRows(at:", "moveRow(at:", "selectionHighlightStyle = .none", "intercellSpacing = NSSize(width: 0, height: SidebarMetrics.rowSpacing)", "SidebarScrollView", "override func menu(for event: NSEvent)"] {
            #expect(controller.contains(token), "SidebarTableController 缺少 \(token)")
        }
        #expect(!controller.contains("super.menu(for:"), "SidebarTableView 不应调用 super.menu(for:)，避免触发系统方形右键高亮框")
        let menu = try Self.source("Sources/LuluBot/UI/SidebarTableMenu.swift")
        #expect(menu.contains("NSMenuDelegate"))
        #expect(menu.contains("func menuNeedsUpdate"))

        // 侧栏列表上下均有实心控件与分割线，不再叠加边缘渐隐阴影遮罩
        #expect(!controller.contains("EdgeFadeView"))

        // 项目父行只响应单击展开/折叠，不响应双击开独立窗口（避免连续点击展开/折叠误开独立窗；独立窗走右键菜单）
        let projectTree = try Self.codeLines("Sources/LuluBot/UI/SidebarProjectTree.swift")
        #expect(!projectTree.contains("clickCount"), "项目父行不应监听双击开独立窗口")
        #expect(menu.contains("onOpenProjectWindow"), "右键菜单应保留项目独立窗口入口")
    }

    @Test("会话重命名与项目行悬停快速完成资格判定正确")
    func threadRenameAndQuickCompleteEligibility() {
        let mirror = EngineMirror()
        let activeProject = Project(
            id: "prj-active",
            name: "活跃项目",
            dir: "/tmp/active",
            leadBotId: "bot-a",
            memberBotIds: ["bot-a"],
            status: .active
        )
        let archivedProject = Project(
            id: "prj-archived",
            name: "归档项目",
            dir: "/tmp/archived",
            leadBotId: "bot-a",
            memberBotIds: ["bot-a"],
            status: .archived
        )
        mirror.apply(.projects([activeProject, archivedProject]))

        let mainThread = BotThread(id: "bot-a", botId: "bot-a", title: "主会话", kind: .default, status: .open)
        let dmUserThread = BotThread(id: "th-dm", botId: "bot-a", title: "单聊新会话", kind: .user, status: .open)
        let activeProjectThread = BotThread(id: "th-active", botId: "bot-a", projectId: activeProject.id, title: "项目会话", kind: .user, status: .open)
        let archivedProjectThread = BotThread(id: "th-archived", botId: "bot-a", projectId: archivedProject.id, title: "归档会话", kind: .user, status: .open)
        let closedThread = BotThread(id: "th-closed", botId: "bot-a", projectId: activeProject.id, title: "已关闭会话", kind: .user, status: .closed)
        let draftThread = BotThread(id: BotThread.draftIdPrefix + "1", botId: "bot-a", projectId: activeProject.id, title: "草稿", kind: .user, status: .open)

        #expect(!mirror.canRenameThread(mainThread))
        #expect(mirror.canRenameThread(dmUserThread))
        #expect(mirror.canRenameThread(activeProjectThread))
        #expect(!mirror.canRenameThread(archivedProjectThread))
        #expect(!mirror.canRenameThread(closedThread))
        #expect(!mirror.canRenameThread(draftThread))

        func makeRow(_ thread: BotThread) -> ProjectHomeRow {
            ProjectHomeRow(
                thread: thread,
                bot: nil,
                dispatcher: nil,
                statusLevel: .idle,
                statusText: "",
                prefixText: nil,
                summary: "",
                unreadCount: 0,
                lastActiveAt: Date()
            )
        }

        #expect(ProjectWindowThreadRow.supportsQuickComplete(row: makeRow(activeProjectThread), isProjectActive: true))
        #expect(!ProjectWindowThreadRow.supportsQuickComplete(row: makeRow(activeProjectThread), isProjectActive: false))
        #expect(!ProjectWindowThreadRow.supportsQuickComplete(row: makeRow(mainThread), isProjectActive: true))
        #expect(!ProjectWindowThreadRow.supportsQuickComplete(row: makeRow(draftThread), isProjectActive: true))

        // ⌥⌘D 与菜单共用的完成资格：活跃项目、非主会话、非草稿且开放状态
        let state = AppState()
        let connection = state.localConnection
        connection.session.mirror.apply(.bots([Bot(id: "bot-a", name: "Bot A", agentId: "codex", workspacePath: "/tmp/a")]))
        connection.session.mirror.apply(.projects([activeProject, archivedProject]))
        connection.session.mirror.apply(.threads(ThreadDelta(
            upserted: [mainThread, dmUserThread, activeProjectThread, archivedProjectThread, closedThread],
            removedIds: []
        )))
        #expect(ProjectThreadCompletion.canComplete(activeProjectThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(mainThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(dmUserThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(archivedProjectThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(closedThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(draftThread, on: connection))
        #expect(!ProjectThreadCompletion.canComplete(activeProjectThread, on: nil))
    }

    @Test("项目树默认展开：有会话的项目展开、没会话的项目折叠，手动切换后以用户为准")
    func projectExpansionDefaultsByHavingSessions() {
        let state = AppState()
        // 仅内存保存展开状态，避免手动切换写进测试进程的 UserDefaults 污染下一次运行的默认值
        state.projectTreeExpansion = ProjectTreeExpansion()
        let session = state.localConnection.session
        session.mirror.apply(.bots([Bot(id: "bot-a", name: "Bot A", agentId: "codex", workspacePath: "/tmp/a")]))
        session.mirror.apply(.projects([
            Project(id: "prj-empty", name: "空项目", dir: "/tmp/e", leadBotId: "bot-a", memberBotIds: ["bot-a"], status: .active),
            Project(id: "prj-busy", name: "有会话项目", dir: "/tmp/b", leadBotId: "bot-a", memberBotIds: ["bot-a"], status: .active),
        ]))
        _ = session.beginProjectDraft(projectId: "prj-busy")
        let empty = home("prj-empty")
        let busy = home("prj-busy")

        #expect(!state.isProjectExpanded(empty))
        #expect(state.isProjectExpanded(busy))

        // 手动切换后以用户选择为准
        state.toggleProjectExpanded(empty)
        state.toggleProjectExpanded(busy)
        #expect(state.isProjectExpanded(empty))
        #expect(!state.isProjectExpanded(busy))

        state.expandProject(busy)
        #expect(state.isProjectExpanded(busy))
    }

    @Test("项目行未读数字：折叠时显示，展开时隐藏，无未读不显示")
    func projectRowUnreadBadgeHiddenWhenExpanded() {
        #expect(ProjectTreeHeaderLabel.showsUnreadBadge(unreadCount: 3, isExpanded: false))
        #expect(!ProjectTreeHeaderLabel.showsUnreadBadge(unreadCount: 3, isExpanded: true))
        #expect(!ProjectTreeHeaderLabel.showsUnreadBadge(unreadCount: 0, isExpanded: false))
    }

    @Test("侧栏分段切换器角标：激活分段不显示未读，未激活分段显示")
    func sectionSwitcherBadgeHiddenWhenSelected() {
        #expect(SidebarSectionSwitcher.badgeCount(unreadCount: 5, isSelected: true) == 0)
        #expect(SidebarSectionSwitcher.badgeCount(unreadCount: 5, isSelected: false) == 5)
        #expect(SidebarSectionSwitcher.badgeCount(unreadCount: 0, isSelected: false) == 0)
    }

    // MARK: - 项目会话列表动画与项目独立窗口复用

    @Test("项目会话新建 / 完成动画策略：草稿转正静默交接，减弱动态仅淡入淡出，对话与搜索即时更新")
    func projectSessionAnimationPolicy() {
        let projectHome = home("prj-1")
        let draftId = BotThread.draftIdPrefix + "abc"
        let t1 = SidebarRow.projectThread(projectHome, "t1")
        let t2 = SidebarRow.projectThread(projectHome, "t2")
        let draft = SidebarRow.projectThread(projectHome, draftId)
        let parent = SidebarRow.project(projectHome)
        let empty = SidebarRow.projectEmpty(projectHome)

        // 1. 项目树新建草稿：标准淡入 + 下滑
        let insertOld = [parent, t1]
        let insertNew = [parent, draft, t1]
        let insertDiff = SidebarRowDiff.plan(from: insertOld, to: insertNew)
        let insertAnim = SidebarRowAnimationPolicy.animation(
            mode: .projects, old: insertOld, new: insertNew, diff: insertDiff, reduceMotion: false
        )
        #expect(insertAnim.isAnimated)
        #expect(insertAnim.duration == SidebarTableAnimation.standardDuration)
        #expect(insertAnim.insertion == [.effectFade, .slideDown])
        #expect(insertAnim.removal == [.effectFade, .slideUp])

        // 2. 项目独立窗口完成会话：标准淡出 + 上滑
        let removeOld = [t1, t2]
        let removeNew = [t2]
        let removeDiff = SidebarRowDiff.plan(from: removeOld, to: removeNew)
        let removeAnim = SidebarRowAnimationPolicy.animation(
            mode: .projectWindow(projectHome), old: removeOld, new: removeNew, diff: removeDiff, reduceMotion: false
        )
        #expect(removeAnim.isAnimated)
        #expect(removeAnim.removal == [.effectFade, .slideUp])

        // 3. 空项目新建首条（占位行替换）与完成末条（恢复占位行）：均播放动画
        let firstDiff = SidebarRowDiff.plan(from: [parent, empty], to: [parent, draft])
        let firstAnim = SidebarRowAnimationPolicy.animation(
            mode: .projects, old: [parent, empty], new: [parent, draft], diff: firstDiff, reduceMotion: false
        )
        #expect(firstAnim.isAnimated)

        // 4. 草稿转正（同项目 draft → 正式 thread）：静默原地交接，不闪出再闪入
        let promoteOld = [parent, draft, t1]
        let promoteNew = [parent, t2, t1]
        let promoteDiff = SidebarRowDiff.plan(from: promoteOld, to: promoteNew)
        let promoteAnim = SidebarRowAnimationPolicy.animation(
            mode: .projects, old: promoteOld, new: promoteNew, diff: promoteDiff, reduceMotion: false
        )
        #expect(promoteAnim == .none)

        // 项目独立窗口同样识别草稿转正（即便排序变化）
        let standalonePromoteOld = [draft, t1]
        let standalonePromoteNew = [t1, t2]
        let standalonePromoteDiff = SidebarRowDiff.plan(from: standalonePromoteOld, to: standalonePromoteNew)
        let standalonePromoteAnim = SidebarRowAnimationPolicy.animation(
            mode: .projectWindow(projectHome),
            old: standalonePromoteOld,
            new: standalonePromoteNew,
            diff: standalonePromoteDiff,
            reduceMotion: false
        )
        #expect(standalonePromoteAnim == .none)

        // 5. 放弃未发送草稿（无新会话替换）：正常播放移除动画
        let abandonOld = [parent, draft, t1]
        let abandonNew = [parent, t1]
        let abandonDiff = SidebarRowDiff.plan(from: abandonOld, to: abandonNew)
        let abandonAnim = SidebarRowAnimationPolicy.animation(
            mode: .projects, old: abandonOld, new: abandonNew, diff: abandonDiff, reduceMotion: false
        )
        #expect(abandonAnim.isAnimated)

        // 6. 减弱动态效果：增删仅淡入淡出，纯重排无动画
        let reducedRemove = SidebarRowAnimationPolicy.animation(
            mode: .projectWindow(projectHome), old: removeOld, new: removeNew, diff: removeDiff, reduceMotion: true
        )
        #expect(reducedRemove.duration == SidebarTableAnimation.reducedDuration)
        #expect(reducedRemove.removal == [.effectFade])
        #expect(reducedRemove.insertion == [.effectFade])

        let reorderDiff = SidebarRowDiff.plan(from: [t1, t2], to: [t2, t1])
        let reducedReorder = SidebarRowAnimationPolicy.animation(
            mode: .projectWindow(projectHome), old: [t1, t2], new: [t2, t1], diff: reorderDiff, reduceMotion: true
        )
        #expect(reducedReorder == .none)

        // 7. 对话列表与搜索模式保持即时无动画
        let convDiff = SidebarRowDiff.plan(from: [.conversation(ref("a"))], to: [.conversation(ref("a")), .conversation(ref("b"))])
        #expect(SidebarRowAnimationPolicy.animation(
            mode: .conversations,
            old: [.conversation(ref("a"))],
            new: [.conversation(ref("a")), .conversation(ref("b"))],
            diff: convDiff,
            reduceMotion: false
        ) == .none)
        #expect(SidebarRowAnimationPolicy.animation(
            mode: .search,
            old: [.searchProject(projectHome)],
            new: [.searchProject(projectHome), .searchLoading],
            diff: SidebarRowDiff.plan(from: [.searchProject(projectHome)], to: [.searchProject(projectHome), .searchLoading]),
            reduceMotion: false
        ) == .none)
    }

    @Test("项目独立窗口 0 ↔ 1 会话切换允许增量增删动画，且在真实 NSTableView 中无越界")
    func projectWindowEmptyTransitionIncrementalDiff() {
        let projectHome = home("prj-1")
        let only = SidebarRowBuilder.projectWindowRows(home: projectHome, threadIds: ["t1"])
        #expect(only == [.projectThread(projectHome, "t1")])

        let insertPlan = SidebarRowDiff.plan(from: [], to: only, crossMode: false, allowsEmptyTransition: true)
        #expect(!insertPlan.reloads)
        #expect(insertPlan.diff.insertions == IndexSet(integer: 0))
        #expect(insertPlan.diff.removals.isEmpty)

        let removePlan = SidebarRowDiff.plan(from: only, to: [], crossMode: false, allowsEmptyTransition: true)
        #expect(!removePlan.reloads)
        #expect(removePlan.diff.removals == IndexSet(integer: 0))
        #expect(removePlan.diff.insertions.isEmpty)

        // 真实 NSTableView 执行 0 → 1 → 0 带动画增量更新
        _ = NSApplication.shared
        final class MockDS: NSObject, NSTableViewDataSource, NSTableViewDelegate {
            var rows: [SidebarRow] = []
            func numberOfRows(in _: NSTableView) -> Int { rows.count }
            func tableView(_: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
                NSTextField(labelWithString: "\(rows[row])")
            }
        }
        let ds = MockDS()
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 240, height: 300))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")))
        table.rowHeight = 52
        table.dataSource = ds
        table.delegate = ds
        table.reloadData()

        ds.rows = only
        table.beginUpdates()
        table.insertRows(at: insertPlan.diff.insertions, withAnimation: [.effectFade, .slideDown])
        table.endUpdates()
        #expect(table.numberOfRows == 1)

        ds.rows = []
        table.beginUpdates()
        table.removeRows(at: removePlan.diff.removals, withAnimation: [.effectFade, .slideUp])
        table.endUpdates()
        #expect(table.numberOfRows == 0)
    }

    @Test("草稿转正窗口：真实会话在首个任务回流前保持可见，任务到达或失败后自动清理")
    func draftPromotionKeepsRowContinuouslyVisible() {
        let mirror = EngineMirror()
        let bot = Bot(id: "bot-a", name: "Bot A", agentId: "codex", workspacePath: "/tmp/bot-a")
        let project = Project(id: "prj-1", name: "测试项目", dir: "/tmp/prj-1", leadBotId: bot.id, memberBotIds: [bot.id])
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))

        let draft = mirror.beginDraftThread(projectId: project.id, botId: bot.id)
        #expect(mirror.projectWindowRows(projectId: project.id).map(\.id) == [draft.id])

        let created = BotThread(id: "th-real", botId: bot.id, projectId: project.id, title: "新会话", kind: .user, status: .open)
        mirror.apply(.threads(ThreadDelta(upserted: [created], removedIds: [])))
        mirror.beginPromotingThread(id: created.id)
        mirror.discardDraftThread(id: draft.id)
        // 任务尚未回流时，列表已无缝切到真实会话，无空窗期
        #expect(mirror.projectWindowRows(projectId: project.id).map(\.id) == [created.id])
        #expect(mirror.promotingThreadIds.contains(created.id))

        // 首条任务回流后自动退出转正集合，行仍保留
        let task = DispatchTask(
            id: "task-1",
            botId: bot.id,
            botName: bot.name,
            prompt: "你好",
            threadId: created.id,
            status: .running
        )
        mirror.apply(.tasksChanged(TaskDelta(upserted: [task], removedIds: [])))
        #expect(!mirror.promotingThreadIds.contains(created.id))
        #expect(mirror.projectWindowRows(projectId: project.id).map(\.id) == [created.id])

        // 发送失败路径：endPromotingThread 清理无任务的空线程
        let failed = BotThread(id: "th-fail", botId: bot.id, projectId: project.id, title: "新会话", kind: .user, status: .open)
        mirror.apply(.threads(ThreadDelta(upserted: [failed], removedIds: [])))
        mirror.beginPromotingThread(id: failed.id)
        #expect(mirror.projectWindowRows(projectId: project.id).map(\.id).contains(failed.id))
        mirror.endPromotingThread(id: failed.id)
        #expect(!mirror.projectWindowRows(projectId: project.id).map(\.id).contains(failed.id))
    }

    @Test("项目树展开增量更新不得触发隐式 position 动画，避免新行从表格顶部飘下")
    func projectExpandDoesNotTriggerImplicitPositionAnimation() throws {
        _ = NSApplication.shared
        final class MockDS: NSObject, NSTableViewDataSource, NSTableViewDelegate {
            var rows: [String] = ["P1", "P1-T1", "P1-T2", "P2", "P3"]
            func numberOfRows(in _: NSTableView) -> Int { rows.count }
            func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat {
                rows[row].contains("-") ? 56 : 36
            }
            func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
                let cell = tableView.makeView(withIdentifier: SidebarTableCellView.identifier, owner: nil) as? SidebarTableCellView
                    ?? SidebarTableCellView()
                cell.host.rootView = AnyView(Text(rows[row]))
                return cell
            }
        }

        let ds = MockDS()
        let tableView = SidebarTableView(frame: NSRect(x: 0, y: 0, width: 260, height: 480))
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.width = 260
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.intercellSpacing = NSSize(width: 0, height: SidebarMetrics.rowSpacing)
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = ds
        tableView.delegate = ds

        let scrollView = SidebarScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 480))
        scrollView.documentView = tableView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        tableView.reloadData()
        tableView.layoutSubtreeIfNeeded()

        // 在 P2 下方插入 3 条会话（索引 4、5、6）
        let inserted = IndexSet([4, 5, 6])
        ds.rows.insert(contentsOf: ["P2-T1", "P2-T2", "P2-T3"], at: 4)
        let animation = SidebarTableAnimation(
            duration: SidebarTableAnimation.standardDuration,
            removal: [.effectFade, .slideUp],
            insertion: [.effectFade, .slideDown]
        )
        let diff = SidebarRowDiffPlan(removals: [], insertions: inserted, moves: [])
        SidebarTableController.performUpdates(on: tableView, diff: diff, animation: animation)

        let firstInsertedRow = try #require(tableView.rowView(atRow: 4, makeIfNecessary: false))
        let container = try #require(firstInsertedRow.superview)
        // `NSTableRowsClipView` 只能做 bounds / opacity 展开动画，不得附带隐式 position 动画导致从 y=0 飘下
        let containerAnims = Set(container.layer?.animationKeys() ?? [])
        #expect(!containerAnims.contains("position"), "插入动画容器不应带隐式 position 动画: \(containerAnims)")
        let rowAnims = Set(firstInsertedRow.layer?.animationKeys() ?? [])
        #expect(!rowAnims.contains("position"), "新插入行自身不应带隐式 position 动画: \(rowAnims)")
    }

    @Test("右键菜单与聊天更多菜单统一按四段式排序（Bot、项目、项目会话与会话切换文案一致）")
    func unifiedContextAndMoreMenusOrder() throws {
        // 提取菜单项扁平标题序列（分隔线用 "|" 表示）
        func titles(of model: MenuModel) -> [String] {
            model.elements.map { element in
                switch element.content {
                case .action(let action): return action.title
                case .submenu(let title, _, _, _): return title
                case .separator: return "|"
                case .group(let title, _): return title ?? ""
                }
            }
        }

        // 1. MenuModel.sectioned 自动跳过空段，无首尾或连续分隔线
        let sectioned = MenuModel.sectioned([
            [],
            [.action(title: "A") {}],
            [],
            [.action(title: "B") {}, .action(title: "C") {}],
            [],
        ])
        #expect(titles(of: sectioned) == ["A", "|", "B", "C"])

        // 2. 准备 Bot、活跃项目、归档项目、活跃/归档/草稿项目会话、私聊非主会话
        let state = AppState()
        let connection = state.localConnection
        let mirror = connection.session.mirror

        let lead = Bot(id: "bot-lead", name: "Lumi", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
        let normal = Bot(id: "bot-a", name: "Bot A", agentId: "codex", workspacePath: "/tmp/a", isLead: false)
        let activeProject = Project(
            id: "prj-active",
            name: "活跃项目",
            dir: "/tmp/active",
            leadBotId: lead.id,
            memberBotIds: [lead.id],
            status: .active
        )
        let archivedProject = Project(
            id: "prj-archived",
            name: "归档项目",
            dir: "/tmp/archived",
            leadBotId: lead.id,
            memberBotIds: [lead.id],
            status: .archived
        )
        let dmSubThread = BotThread(id: "th-dm", botId: normal.id, title: "私聊子会话", kind: .user, status: .open)
        let activeProjectThread = BotThread(
            id: "th-prj-active",
            botId: lead.id,
            projectId: activeProject.id,
            title: "项目会话",
            kind: .user,
            status: .open
        )
        let archivedProjectThread = BotThread(
            id: "th-prj-archived",
            botId: lead.id,
            projectId: archivedProject.id,
            title: "历史会话",
            kind: .user,
            status: .open
        )
        let normalTask = DispatchTask(
            id: "task-a",
            botId: normal.id,
            botName: normal.name,
            prompt: "hi",
            threadId: normal.id,
            status: .completed
        )
        let activeProjectTask = DispatchTask(
            id: "task-prj-active",
            botId: lead.id,
            botName: lead.name,
            prompt: "hi",
            threadId: activeProjectThread.id,
            status: .completed
        )
        let archivedProjectTask = DispatchTask(
            id: "task-prj-archived",
            botId: lead.id,
            botName: lead.name,
            prompt: "hi",
            threadId: archivedProjectThread.id,
            status: .completed
        )

        mirror.apply(.bots([lead, normal]))
        mirror.apply(.projects([activeProject, archivedProject]))
        mirror.apply(.threads(ThreadDelta(
            upserted: [dmSubThread, activeProjectThread, archivedProjectThread],
            removedIds: []
        )))
        mirror.apply(.tasksChanged(TaskDelta(upserted: [normalTask, activeProjectTask, archivedProjectTask], removedIds: [])))
        let draftThread = mirror.beginDraftThread(projectId: activeProject.id, botId: lead.id)

        let dialogs = SidebarDialogsModel()
        let openWinTitle = L("在新窗口中打开", "Open in New Window")
        let openMainTitle = L("在主窗口中打开", "Open in Main Window")
        let terminalTitle = state.sessionTerminalEntry(for: connection).openTitle
        let newSessionTitle = L("新建会话", "New Session")
        let newTopicTitle = L("开启新话题", "New Topic")
        let renameTitle = L("重命名", "Rename")
        let completeTitle = L("完成", "Complete")
        let projectInfoTitle = L("项目信息", "Project Info")
        let pinTitle = L("置顶", "Pin")
        let markUnreadTitle = L("标为未读", "Mark as Unread")
        let deleteBotTitle = L("删除 Bot", "Delete Bot")

        // 3. Bot 侧栏右键：新建会话 │ 置顶 / 标为未读 │ 在新窗口中打开 │ 删除 Bot（总管无删除）
        let botMenu = try #require(SidebarRowMenuBuilder.model(
            for: .conversation(ConversationRef(serverId: connection.id, conversationId: normal.id)),
            state: state,
            dialogs: dialogs,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: botMenu) == [newSessionTitle, "|", pinTitle, markUnreadTitle, "|", openWinTitle, "|", deleteBotTitle])

        let leadMenu = try #require(SidebarRowMenuBuilder.model(
            for: .conversation(ConversationRef(serverId: connection.id, conversationId: lead.id)),
            state: state,
            dialogs: dialogs,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: leadMenu) == [newSessionTitle, "|", pinTitle, "|", openWinTitle])

        // 4. 项目父行侧栏右键：新建会话（活跃） │ 项目信息 │ 在新窗口中打开
        let activeHome = ProjectHomeRef(serverId: connection.id, projectId: activeProject.id)
        let archivedHome = ProjectHomeRef(serverId: connection.id, projectId: archivedProject.id)
        let activeProjectMenu = try #require(SidebarRowMenuBuilder.model(
            for: .project(activeHome),
            state: state,
            dialogs: dialogs,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: activeProjectMenu) == [newSessionTitle, "|", projectInfoTitle, "|", openWinTitle])

        let archivedProjectMenu = try #require(SidebarRowMenuBuilder.model(
            for: .archivedProject(archivedHome),
            state: state,
            dialogs: dialogs,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: archivedProjectMenu) == [projectInfoTitle, "|", openWinTitle])

        // 5. 项目会话侧栏右键（主窗 / 独立窗 / 归档 / 草稿）
        let mainThreadMenu = try #require(SidebarRowMenuBuilder.model(
            for: .projectThread(activeHome, activeProjectThread.id),
            state: state,
            dialogs: dialogs,
            isProjectWindow: false,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: mainThreadMenu) == [renameTitle, "|", openWinTitle, terminalTitle, "|", completeTitle])

        let standaloneThreadMenu = try #require(SidebarRowMenuBuilder.model(
            for: .projectThread(activeHome, activeProjectThread.id),
            state: state,
            dialogs: dialogs,
            isProjectWindow: true,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in },
            onFocusProjectInMainWindow: { _, _ in }
        ))
        #expect(titles(of: standaloneThreadMenu) == [renameTitle, "|", openMainTitle, terminalTitle, "|", completeTitle])

        let archivedThreadMenu = try #require(SidebarRowMenuBuilder.model(
            for: .projectThread(archivedHome, archivedProjectThread.id),
            state: state,
            dialogs: dialogs,
            isProjectWindow: false,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: archivedThreadMenu) == [openWinTitle, terminalTitle])

        let draftThreadMenu = try #require(SidebarRowMenuBuilder.model(
            for: .projectThread(activeHome, draftThread.id),
            state: state,
            dialogs: dialogs,
            isProjectWindow: false,
            onOpenWindow: { _ in },
            onRequestDelete: { _, _, _ in },
            onOpenProjectWindow: { _, _ in }
        ))
        #expect(titles(of: draftThreadMenu) == [openWinTitle, terminalTitle])

        // 6. 聊天顶栏「更多」菜单：与侧栏右键菜单顺序、分组完全对齐
        let botMainMore = ConversationTopBar.buildMoreMenu(
            target: ChatTarget(bot: normal, thread: BotThread(id: normal.id, botId: normal.id, title: normal.name, kind: .default)),
            ref: ConversationRef(serverId: connection.id, conversationId: normal.id),
            isStandalone: false,
            connection: connection,
            state: state,
            onOpenWindow: {},
            onOpenMainWindow: {},
            onRename: {}
        )
        #expect(titles(of: botMainMore) == [newTopicTitle, "|", openWinTitle, terminalTitle])

        let botSubMore = ConversationTopBar.buildMoreMenu(
            target: ChatTarget(bot: normal, thread: dmSubThread),
            ref: ConversationRef(serverId: connection.id, conversationId: dmSubThread.id),
            isStandalone: true,
            connection: connection,
            state: state,
            onOpenWindow: {},
            onOpenMainWindow: {},
            onRename: {}
        )
        #expect(titles(of: botSubMore) == [renameTitle, "|", openMainTitle, terminalTitle])

        let projectChatMore = ConversationTopBar.buildMoreMenu(
            target: ChatTarget(bot: lead, thread: activeProjectThread),
            ref: ConversationRef(serverId: connection.id, conversationId: activeProjectThread.id),
            isStandalone: false,
            connection: connection,
            state: state,
            onOpenWindow: {},
            onOpenMainWindow: {},
            onRename: {}
        )
        #expect(titles(of: projectChatMore) == titles(of: mainThreadMenu))

        let projectStandaloneChatMore = ConversationTopBar.buildMoreMenu(
            target: ChatTarget(bot: lead, thread: activeProjectThread),
            ref: ConversationRef(serverId: connection.id, conversationId: activeProjectThread.id),
            isStandalone: true,
            connection: connection,
            state: state,
            onOpenWindow: {},
            onOpenMainWindow: {},
            onRename: {}
        )
        #expect(titles(of: projectStandaloneChatMore) == titles(of: standaloneThreadMenu))

        let archivedProjectChatMore = ConversationTopBar.buildMoreMenu(
            target: ChatTarget(bot: lead, thread: archivedProjectThread),
            ref: ConversationRef(serverId: connection.id, conversationId: archivedProjectThread.id),
            isStandalone: false,
            connection: connection,
            state: state,
            onOpenWindow: {},
            onOpenMainWindow: {},
            onRename: {}
        )
        #expect(titles(of: archivedProjectChatMore) == titles(of: archivedThreadMenu))

        // 6.1 重命名与完成菜单项展示与快捷键一致的键位提示
        func actionItems(of model: MenuModel) -> [MenuAction] {
            model.elements.compactMap { element in
                if case .action(let action) = element.content { return action }
                return nil
            }
        }
        let renameAction = try #require(actionItems(of: botSubMore).first { $0.title == renameTitle })
        #expect(renameAction.keyEquivalent == "r")
        #expect(renameAction.keyEquivalentModifiers == [.command, .shift])
        let completeActions = [projectChatMore, mainThreadMenu].compactMap { model in
            actionItems(of: model).first { $0.title == completeTitle }
        }
        #expect(completeActions.count == 2)
        for completeAction in completeActions {
            #expect(completeAction.keyEquivalent == "d")
            #expect(completeAction.keyEquivalentModifiers == [.command, .option])
        }
        #expect(actionItems(of: archivedProjectChatMore).allSatisfy { $0.title != completeTitle })

        // 7. ThreadSwitcherMenu 文案规范：新建会话、重命名（无省略号）
        let switcher = ThreadSwitcherMenu.model(
            items: [ThreadSwitchItem(thread: dmSubThread, unreadCount: 0, isBusy: false)],
            currentThreadId: dmSubThread.id,
            onSelect: { _ in },
            onNewThread: {},
            onRenameCurrent: {},
            onCloseCurrent: {}
        )
        let switcherTitles = titles(of: switcher)
        #expect(switcherTitles.contains(newSessionTitle))
        #expect(switcherTitles.contains(renameTitle))
        #expect(!switcherTitles.contains { $0.contains("…") })

        // 8. 共用会话列表、定时任务长按、iOS 聊天更多与项目卡片长按均统一走 MenuModel.sectioned 且无省略号旧文案
        let switcherSource = try Self.codeLines("Sources/LuluBotDesign/ThreadSwitcher.swift")
        #expect(!switcherSource.contains("重命名…"))
        #expect(!switcherSource.contains("Rename…"))
        #expect(switcherSource.contains("MenuModel.sectioned"))

        let scheduleSectionSource = try Self.codeLines("Sources/LuluBotDesign/ProjectScheduleSectionView.swift")
        #expect(scheduleSectionSource.contains("MenuModel.sectioned"))

        let iosDetailSource = try Self.codeLines("Apps/iOS/LuluBotiOS/ConversationDetailView.swift")
        #expect(iosDetailSource.contains("MenuModel.sectioned"))

        let iosChatSource = try Self.codeLines("Apps/iOS/LuluBotiOS/ChatViewController.swift")
        #expect(iosChatSource.contains("mirror.canRenameThread(thread)"))
        #expect(iosChatSource.contains(#"title: L("重命名", "Rename")"#))
        #expect(iosChatSource.contains(#"title: L("完成", "Complete")"#))
        #expect(iosChatSource.contains("MenuModel.sectioned("))

        // iOS 项目行长按菜单走 plain 列表的 nativeContextActions，菜单模型与 Mac 共用 ProjectRowMenu（四段式在共享实现里）
        let iosListSource = try Self.codeLines("Apps/iOS/LuluBotiOS/BotListView.swift")
        #expect(iosListSource.contains("projectContextMenu(connection: connection, project: item.project)"))
        #expect(iosListSource.contains("ProjectRowMenu.model("))
        let projectRowMenuSource = try Self.codeLines("Sources/LuluBotDesign/HomeListComponents.swift")
        #expect(projectRowMenuSource.contains("MenuModel.sectioned([createSection, infoSection"))

        let macSidebarSource = try Self.codeLines("Sources/LuluBot/UI/SidebarView.swift")
        #expect(macSidebarSource.contains("ListMoreMenu.model"))
        #expect(macSidebarSource.contains("ArtifactMoreMenu.model"))
        let iosToolbarSource = try Self.codeLines("Apps/iOS/LuluBotiOS/BotListToolbarBridge.swift")
        #expect(iosToolbarSource.contains("ListMoreMenu.symbolName"))
        let iosArtifactsSource = try Self.codeLines("Apps/iOS/LuluBotiOS/ArtifactsViewController.swift")
        #expect(iosArtifactsSource.contains("ListMoreMenu.symbolName"))
        #expect(iosArtifactsSource.contains("ArtifactMoreMenu.model"))
    }
}
#endif
