#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("A2UI 卡片首帧尺寸与控制器缓存")
@MainActor
struct A2UISurfaceSizingTests {
    private func makeChartAndTableSurface() -> BotSurface {
        let tag = A2UIValue.string(LuluA2UIExtensions.catalogId)
        let rows: [A2UIValue] = (1...14).map { day in
            .object([
                "date": .string("2026-12-\(String(format: "%02d", day))"),
                "count": .int(day * 3),
                "note": .string("重构与修复记录第 \(day) 天")
            ])
        }
        let points: [A2UIValue] = (1...14).map { day in
            .object(["label": .string("12/\(day)"), "value": .int(day * 3)])
        }
        let components: [[String: A2UIValue]] = [
            [
                "id": .string("root"),
                "component": .string("Column"),
                "children": .array([.string("head"), .string("chart"), .string("div"), .string("table")])
            ],
            [
                "id": .string("head"),
                "component": .string("Text"),
                "text": .string("近 14 天提交统计")
            ],
            [
                "id": .string("chart"),
                "@catalogId": tag,
                "component": .string("Chart"),
                "type": .string("bar"),
                "title": .string("每日提交"),
                "chartData": .array(points)
            ],
            [
                "id": .string("div"),
                "component": .string("Divider")
            ],
            [
                "id": .string("table"),
                "@catalogId": tag,
                "component": .string("Table"),
                "columns": .array([
                    .object(["key": .string("date"), "label": .string("日期"), "align": .string("start")]),
                    .object(["key": .string("count"), "label": .string("提交数"), "align": .string("end")]),
                    .object(["key": .string("note"), "label": .string("说明"), "align": .string("start")])
                ]),
                "rows": .array(rows)
            ]
        ]
        return BotSurface(
            id: "test-chart-table",
            botId: "bot-1",
            mode: .interactive,
            title: "近 14 天提交统计",
            components: components
        )
    }

    @Test("包含图表和表格的 A2UI 卡片首帧高度与稳定后一致")
    func inlineCardFirstFrameHeightMatchesSettledHeight() async throws {
        let surface = makeChartAndTableSurface()
        let view = InlineA2UISurfaceCard(surface: surface) { _, _, _ in }
            .frame(width: 520, alignment: .leading)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 1000)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 1000),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let firstHeight = host.fittingSize.height

        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        let settledHeight = host.fittingSize.height
        #expect(firstHeight > 400)
        #expect(abs(firstHeight - settledHeight) < 1)
    }

    private func measureCardHeight<V: View>(_ view: V) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 520, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 1000)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 1000),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("已提交或已取消卡片默认折叠为标题区块，展开后恢复完整内容")
    func submittedAndDismissedCardsCollapseByDefaultAndExpandToFullHeight() {
        let activeInteractive = makeChartAndTableSurface()
        let activeBlocking = BotSurface(
            id: "test-active-blocking",
            botId: "bot-1",
            mode: .blocking,
            status: .active,
            title: "待作答卡片",
            components: activeInteractive.components
        )
        let resolvedBlocking = BotSurface(
            id: "test-resolved-blocking",
            botId: "bot-1",
            mode: .blocking,
            status: .resolved,
            title: "部署确认",
            components: activeInteractive.components,
            lastAction: SurfaceActionRecord(name: "confirm")
        )
        let dismissedBlocking = BotSurface(
            id: "test-dismissed-blocking",
            botId: "bot-1",
            mode: .blocking,
            status: .dismissed,
            title: "已取消问卷",
            components: activeInteractive.components
        )
        let submittedInteractive = BotSurface(
            id: "test-submitted-interactive",
            botId: "bot-1",
            mode: .interactive,
            status: .active,
            title: "配置表单",
            components: activeInteractive.components,
            lastAction: SurfaceActionRecord(name: "submit")
        )
        let untitledResolved = BotSurface(
            id: "test-untitled-resolved",
            botId: "bot-1",
            mode: .blocking,
            status: .resolved,
            title: nil,
            components: activeInteractive.components,
            lastAction: SurfaceActionRecord(name: "submit")
        )

        #expect(!InlineA2UISurfaceCard.isCollapsible(surface: activeInteractive, chrome: .inline))
        #expect(!InlineA2UISurfaceCard.isCollapsible(surface: activeBlocking, chrome: .bare))
        #expect(!InlineA2UISurfaceCard.isCollapsible(surface: activeBlocking, chrome: .inline))
        #expect(InlineA2UISurfaceCard.isCollapsible(surface: resolvedBlocking, chrome: .inline))
        #expect(InlineA2UISurfaceCard.isCollapsible(surface: dismissedBlocking, chrome: .inline))
        #expect(InlineA2UISurfaceCard.isCollapsible(surface: submittedInteractive, chrome: .inline))
        #expect(!InlineA2UISurfaceCard.isCollapsible(surface: resolvedBlocking, chrome: .bare))

        #expect(InlineA2UISurfaceCard.headerTitle(for: resolvedBlocking, chrome: .inline) == "部署确认")
        #expect(InlineA2UISurfaceCard.headerTitle(for: untitledResolved, chrome: .inline) == L("交互卡片", "Interactive Card"))
        let untitledActive = BotSurface(
            id: "test-untitled-active",
            botId: "bot-1",
            mode: .interactive,
            status: .active,
            title: nil,
            components: activeInteractive.components
        )
        #expect(InlineA2UISurfaceCard.headerTitle(for: untitledActive, chrome: .inline) == nil)

        let activeHeight = measureCardHeight(InlineA2UISurfaceCard(surface: activeInteractive) { _, _, _ in })
        let resolvedCollapsedHeight = measureCardHeight(InlineA2UISurfaceCard(surface: resolvedBlocking) { _, _, _ in })
        let dismissedCollapsedHeight = measureCardHeight(InlineA2UISurfaceCard(surface: dismissedBlocking) { _, _, _ in })
        let submittedInteractiveCollapsedHeight = measureCardHeight(InlineA2UISurfaceCard(surface: submittedInteractive) { _, _, _ in })
        let untitledResolvedCollapsedHeight = measureCardHeight(InlineA2UISurfaceCard(surface: untitledResolved) { _, _, _ in })
        let resolvedExpandedHeight = measureCardHeight(
            InlineA2UISurfaceCard(surface: resolvedBlocking, initiallyExpanded: true) { _, _, _ in }
        )

        #expect(activeHeight > 400)
        #expect(resolvedCollapsedHeight > 30 && resolvedCollapsedHeight < 100)
        #expect(dismissedCollapsedHeight > 30 && dismissedCollapsedHeight < 100)
        #expect(submittedInteractiveCollapsedHeight > 30 && submittedInteractiveCollapsedHeight < 100)
        #expect(untitledResolvedCollapsedHeight > 30 && untitledResolvedCollapsedHeight < 100)
        #expect(resolvedExpandedHeight > 400)
        #expect(abs(resolvedExpandedHeight - activeHeight) < 20)
    }

    @Test("A2UI 卡片控制器按 ID 缓存复用，会话预热后无需进入页面时重复构建")
    func controllerCacheReusesAndPrewarms() async throws {
        let surface = makeChartAndTableSurface()
        let first = A2UISurfaceControllerCache.controller(for: surface)
        let second = A2UISurfaceControllerCache.controller(for: surface)
        #expect(first === second)

        // 验证 ConversationModels 收到 surfaces 后自动预热进缓存
        let mirror = EngineMirror()
        let bot = Bot(id: "prewarm-sf-bot", name: "CardBot", agentId: "codex", workspacePath: "/tmp/cardbot")
        mirror.apply(.bots([bot]))
        let prewarmSurface = BotSurface(
            id: "prewarm-sf-\(UUID().uuidString)",
            botId: bot.id,
            mode: .interactive,
            title: "预热卡片",
            components: surface.components
        )
        let models = ConversationModels(mirror: mirror, chatFontSize: .medium, showsReplyActions: false)
        mirror.apply(.surfaces([prewarmSurface]))
        models.apply(.surfaces([prewarmSurface]))
        try await Task.sleep(for: .milliseconds(150))
        #expect(A2UISurfaceControllerCache.hasCachedController(for: prewarmSurface.id))
    }
}
#endif
