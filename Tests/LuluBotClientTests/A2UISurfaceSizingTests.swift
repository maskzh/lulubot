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
