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

    @Test("MainChatWindow 与 FloatingPanel 关闭整窗背景拖动，主窗口原生 NSWindow 支持系统全屏")
    func floatingPanelDisablesBackgroundMovability() {
        _ = NSApplication.shared
        let main = MainChatWindow(rootView: Color.clear)
        let standalone = FloatingPanel(rootView: Color.clear)

        #expect(!((main as NSWindow) is NSPanel))
        #expect(main.collectionBehavior.contains(.managed))
        #expect(main.collectionBehavior.contains(.fullScreenPrimary))
        #expect(!main.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(!main.styleMask.contains(.nonactivatingPanel))
        let fsMenuItem = NSMenuItem(
            title: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: ""
        )
        #expect(main.validateMenuItem(fsMenuItem))

        // 主窗口可见后可成为主窗，且不响应 Esc 关闭（cancelOperation 不应关闭或隐藏主窗口）
        SilentTestWindow.show(main)
        #expect(main.canBecomeMain)
        main.cancelOperation(nil)
        #expect(main.isVisible)

        // 全屏通知触发时自动隐藏 / 恢复空工具栏，防止系统在全屏顶部叠出空白工具栏遮挡顶栏控件
        #expect(main.toolbar?.isVisible == true)
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: main)
        #expect(main.toolbar?.isVisible == false)
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: main)
        #expect(main.toolbar?.isVisible == true)

        #expect(!standalone.canBecomeMain)
        #expect(standalone.styleMask.contains(.nonactivatingPanel))
        #expect(standalone.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(!standalone.collectionBehavior.contains(.fullScreenPrimary))
        #expect(!standalone.validateMenuItem(fsMenuItem))

        for window in [main as NSWindow, standalone as NSWindow] {
            #expect(window.isMovableByWindowBackground == false)
            #expect(window.styleMask.contains(.fullSizeContentView))
            #expect(window.toolbar != nil)
            #expect(window.toolbarStyle == .unified)
        }
        main.close()
        standalone.close()
    }

    /// 查询视图在标题栏区域内会拦截窗口拖动的交互区域（AppKit 原生标题栏拖动判定的实际接口）
    private static func titlebarDragBlockingRegion(in view: NSView, rect: NSRect) -> AnyObject? {
        let sel = NSSelectorFromString("_regionForOpaqueDescendants:forMove:forUnderTitlebar:")
        guard view.responds(to: sel), let imp = view.method(for: sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, NSRect, Bool, Bool) -> Unmanaged<AnyObject>?
        let fn = unsafeBitCast(imp, to: Fn.self)
        return fn(view, sel, rect, true, true)?.takeUnretainedValue()
    }

    @Test("标题栏空白区域不被 SwiftUI 拖拽手势拦截，原生标题栏拖动畅通")
    func titlebarBlankAreasRemainNativelyDraggable() throws {
        let floatingPanel = try Self.source("Sources/LuluBot/UI/FloatingPanel.swift")
        #expect(floatingPanel.contains("isMovableByWindowBackground = false"))
        #expect(!floatingPanel.contains("isMovableByWindowBackground = true"))

        // 不允许在纯 AppKit 窗口的顶栏 / 侧栏头部使用 WindowDragGesture（会把整块标题栏标为拦截区）
        for path in [
            "Sources/LuluBot/UI/DesignSystem.swift",
            "Sources/LuluBot/UI/ChatTopBar.swift",
            "Sources/LuluBot/UI/SidebarView.swift",
            "Sources/LuluBot/UI/ProjectWindowViews.swift",
        ] {
            let content = try Self.source(path)
            #expect(!content.contains("WindowDragGesture"), "\(path) 不应使用 WindowDragGesture")
            #expect(!content.contains("windowDragSurface"), "\(path) 不应使用 windowDragSurface")
        }

        // 铺满标题栏的纯色背景必须禁止命中拦截，避免挡住 AppKit 原生标题栏拖动
        for path in [
            "Sources/LuluBot/UI/SidebarView.swift",
            "Sources/LuluBot/UI/ProjectWindowViews.swift",
        ] {
            let content = try Self.source(path)
            #expect(content.contains(".allowsHitTesting(false)"), "\(path) 背景层应禁止命中拦截")
        }

        // 离屏验证纯 AppKit FloatingPanel（主窗口与独立窗口）中，顶栏与侧栏头部空白处不被标题栏拦截区吞掉
        _ = NSApplication.shared
        let topBarView = GlassEffectContainer(spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.xl) {
                HStack(spacing: 0) {}
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {} label: {
                    Image(systemName: "ellipsis")
                        .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .padding(.top, WindowLayout.edgeVerticalInset)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        let sidebarHeaderView = VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Button {} label: {
                    Image(systemName: "plus")
                        .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
            }
            .frame(height: WindowLayout.controlHeight)
            .padding(.top, WindowLayout.edgeVerticalInset)
            .padding(.horizontal, SidebarMetrics.horizontalPadding)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            DS.Surface.sidebarBackground
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }

        let topBarWindows: [NSWindow] = [
            MainChatWindow(
                rootView: topBarView,
                initialSize: NSSize(width: 800, height: 500),
                minSize: NSSize(width: 400, height: 300)
            ),
            FloatingPanel(
                rootView: topBarView,
                initialSize: NSSize(width: 800, height: 500),
                minSize: NSSize(width: 400, height: 300)
            ),
        ]
        for topBarWindow in topBarWindows {
            topBarWindow.contentView?.layoutSubtreeIfNeeded()
            if let contentView = topBarWindow.contentView {
                let topRect = NSRect(x: 0, y: 0, width: contentView.bounds.width, height: ChatTopBarMetrics.height)
                let desc = Self.titlebarDragBlockingRegion(in: contentView, rect: topRect).map { String(describing: $0) } ?? ""
                #expect(!desc.contains("[0 ") && !desc.contains("800 "), "顶栏空白区被拦截：\(desc)")
            }
            topBarWindow.close()
        }

        let sidebarWindow = MainChatWindow(
            rootView: sidebarHeaderView,
            initialSize: NSSize(width: WindowLayout.sidebarWidth, height: 500),
            minSize: NSSize(width: WindowLayout.sidebarMinWidth, height: 300)
        )
        sidebarWindow.contentView?.layoutSubtreeIfNeeded()
        if let contentView = sidebarWindow.contentView {
            let topRect = NSRect(x: 0, y: 0, width: contentView.bounds.width, height: ChatTopBarMetrics.height)
            let desc = Self.titlebarDragBlockingRegion(in: contentView, rect: topRect).map { String(describing: $0) } ?? ""
            #expect(!desc.contains("[0 "), "侧栏标题栏空白区被拦截：\(desc)")
        }
        sidebarWindow.close()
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

    @Test("标准原生主菜单栏接通设置、⌃⌘F / 🌐F 全屏与窗口菜单，不再存在占位空白 Settings 场景")
    func standardMainMenuWiresSettingsAndFullScreen() throws {
        let appSource = try Self.source("Sources/LuluBot/LuluBotApp.swift")
        #expect(!appSource.contains("Settings { EmptyView() }"))

        final class MenuTarget: NSObject {
            var openedSettings = false
            @objc func openSettings(_ sender: Any?) { openedSettings = true }
        }

        let app = NSApplication.shared
        let target = MenuTarget()
        let menu = AppMainMenu.makeMainMenu(
            app: app,
            settingsTarget: target,
            settingsAction: #selector(MenuTarget.openSettings(_:))
        )

        let allItems = menu.items.flatMap { $0.submenu?.items ?? [] }
        let settingsItem = try #require(allItems.first(where: { $0.action == #selector(MenuTarget.openSettings(_:)) }))
        #expect(settingsItem.keyEquivalent == ",")
        #expect(settingsItem.target === target)

        let fullScreenItem = try #require(allItems.first(where: { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }))
        #expect(fullScreenItem.keyEquivalent == "f")

        // 确认 Help 菜单不含 SwiftUI 误塞的 Toggle Sidebar，且标准系统菜单已注册
        let helpItems = app.helpMenu?.items ?? []
        #expect(!helpItems.contains(where: { $0.action == Selector(("toggleSidebar:")) }))
        #expect(app.windowsMenu != nil)
        #expect(app.servicesMenu != nil)
    }
}
#endif
