#if os(macOS)
import AppKit
import LuluBotCore
import SwiftUI
import Testing
@testable import LuluBot
@testable import LuluBotDesign

@MainActor
@Suite("侧栏滚动性能快赢：窗口拖动、悬停常驻与无徽标跳过遮罩")
struct SidebarQuickWinTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotClientTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("FloatingPanel 关闭整窗背景拖动，主窗口与独立窗口均保留标准标题栏 / 工具栏")
    func floatingPanelDisablesBackgroundMovability() {
        _ = NSApplication.shared
        let main = FloatingPanel(rootView: Color.clear)
        let standalone = FloatingPanel(rootView: Color.clear, allowsFullScreenSpace: true)
        for panel in [main, standalone] {
            #expect(panel.isMovableByWindowBackground == false)
            #expect(panel.styleMask.contains(.fullSizeContentView))
            #expect(panel.toolbar != nil)
            #expect(panel.toolbarStyle == .unified)
        }
        main.close()
        standalone.close()
    }

    @Test("顶栏与侧栏头部空白处用 WindowDragGesture 承接拖动，源码不再开启整窗背景拖动")
    func dragSurfacesCoverTitlebarBlankAreas() throws {
        let floatingPanel = try Self.source("Sources/LuluBot/UI/FloatingPanel.swift")
        #expect(floatingPanel.contains("isMovableByWindowBackground = false"))
        #expect(!floatingPanel.contains("isMovableByWindowBackground = true"))

        let designSystem = try Self.source("Sources/LuluBot/UI/DesignSystem.swift")
        #expect(designSystem.contains("WindowDragGesture()"))
        let topBar = try Self.source("Sources/LuluBot/UI/ChatTopBar.swift")
        #expect(topBar.contains(".windowDragSurface()"))
        let sidebar = try Self.source("Sources/LuluBot/UI/SidebarView.swift")
        #expect(sidebar.contains(".windowDragSurface()"))
        let projectWindow = try Self.source("Sources/LuluBot/UI/ProjectWindowViews.swift")
        #expect(projectWindow.contains(".windowDragSurface()"))
    }

    @Test("HoverHighlightModifier 高亮判定保持原有语义：悬停、启用且允许高亮才显示")
    func hoverHighlightSemantics() {
        #expect(HoverHighlightModifier.isHighlighted(isHovering: true, isActive: true, isEnabled: true))
        #expect(!HoverHighlightModifier.isHighlighted(isHovering: false, isActive: true, isEnabled: true))
        #expect(!HoverHighlightModifier.isHighlighted(isHovering: true, isActive: false, isEnabled: true))
        #expect(!HoverHighlightModifier.isHighlighted(isHovering: true, isActive: true, isEnabled: false))
    }

    @Test("HoverHighlightModifier 背景常驻仅动画不透明度，不再条件插拔背景视图")
    func hoverHighlightBackgroundIsPersistent() throws {
        let source = try Self.source("Sources/LuluBotDesign/DesignModifiers.swift")
        #expect(source.contains(".opacity(isHighlighted ? 1 : 0)"))
        #expect(!source.contains("if isHighlighted, let shape"))
    }

    @Test("BotStatusBadgeModifier 仅在存在徽标时套镂空遮罩，无徽标直接返回内容")
    func statusBadgeSkipsOverlayWhenNone() {
        #expect(!BotStatusBadgeModifier.showsBadge(.none))
        #expect(BotStatusBadgeModifier.showsBadge(.working))
        #expect(BotStatusBadgeModifier.showsBadge(.blocked))
        #expect(BotStatusBadgeModifier.showsBadge(.unread(1)))
        #expect(BotStatusBadgeModifier.showsBadge(.lead))
        #expect(BotStatusBadgeModifier.showsBadge(.idle))
        #expect(BotStatusBadgeModifier.showsBadge(.offline))
    }

    @Test("无徽标与有徽标两种路径均可离屏渲染且不改变布局尺寸")
    func statusBadgeRenderingKeepsLayoutSize() {
        func size<V: View>(_ view: V) -> CGSize {
            let host = NSHostingView(rootView: view.frame(width: 24, height: 24))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let plain = size(Color.gray)
        let none = size(Color.gray.botStatusBadge(state: .idle, avatarSize: 24))
        let working = size(Color.gray.botStatusBadge(state: .working, avatarSize: 24))
        #expect(none == plain)
        #expect(working == plain)
    }
}
#endif
