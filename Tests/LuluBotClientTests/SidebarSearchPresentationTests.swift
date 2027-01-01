#if os(macOS)
import Foundation
import Testing
@testable import LuluBot
import LuluBotDesign

@Suite("侧栏搜索按需展示状态机")
struct SidebarSearchPresentationTests {
    @Test("默认收起：空搜索词时不可见，调试路由直接写入搜索词时可见")
    func defaultAndDirectQueryVisibility() {
        let presentation = SidebarSearchPresentation()
        #expect(!presentation.isVisible(query: ""))
        #expect(presentation.isVisible(query: "debug"))
    }

    @Test("点击搜索按钮：收起态展开并聚焦，展开态清空并收起")
    func toggleFlow() {
        var presentation = SidebarSearchPresentation()
        #expect(presentation.toggle(query: "") == .presentAndFocus)
        #expect(presentation.isPresented)
        #expect(presentation.isVisible(query: ""))

        #expect(presentation.toggle(query: "") == .dismiss)
        #expect(!presentation.isPresented)

        _ = presentation.toggle(query: "")
        #expect(presentation.isPresented)
        #expect(presentation.toggle(query: "hello") == .dismissAndClear)
        #expect(!presentation.isPresented)
        #expect(!presentation.isVisible(query: ""))
    }

    @Test("调试路由直接写入搜索词时点击按钮同样收起并清空")
    func toggleCollapsesVisibleSearchWithoutPresentedFlag() {
        var presentation = SidebarSearchPresentation()
        #expect(presentation.toggle(query: "route-query") == .dismissAndClear)
        #expect(!presentation.isPresented)
        #expect(!presentation.isVisible(query: ""))
    }

    @Test("⌘F 快捷键始终展开并聚焦")
    func focusShortcutPresents() {
        var presentation = SidebarSearchPresentation()
        #expect(presentation.focusShortcut() == .presentAndFocus)
        #expect(presentation.isPresented)
        #expect(presentation.isVisible(query: ""))

        // 已展开时再次 ⌘F 保持展开
        #expect(presentation.focusShortcut() == .presentAndFocus)
        #expect(presentation.isPresented)
    }

    @Test("Esc：有搜索词先清空并保持展开，空搜索词再按才收起")
    func escapeFlow() {
        var presentation = SidebarSearchPresentation()
        _ = presentation.focusShortcut()
        #expect(presentation.escape(query: "abc") == .clearQuery)
        #expect(presentation.isPresented)
        #expect(presentation.isVisible(query: ""))

        #expect(presentation.escape(query: "") == .dismiss)
        #expect(!presentation.isPresented)
        #expect(!presentation.isVisible(query: ""))
    }

    @Test("调试路由直接写入搜索词时 Esc 清空后仍保持展开")
    func escapeKeepsDirectQuerySearchExpanded() {
        var presentation = SidebarSearchPresentation()
        #expect(presentation.escape(query: "route") == .clearQuery)
        #expect(presentation.isPresented)
        #expect(presentation.isVisible(query: ""))
    }

    @Test("切换入口：空搜索词收起，有搜索词不打断")
    func sectionChangeCollapsesOnlyWhenEmpty() {
        var presentation = SidebarSearchPresentation()
        _ = presentation.focusShortcut()
        presentation.sectionChanged(query: "keep")
        #expect(presentation.isPresented)
        #expect(presentation.isVisible(query: "keep"))

        presentation.sectionChanged(query: "")
        #expect(!presentation.isPresented)
        #expect(!presentation.isVisible(query: ""))
    }

    @Test("侧栏底部状态圆点完整落在 28pt 圆形热区内")
    func footerStatusDotFitsButtonCircle() {
        let radius = SidebarMetrics.footerButtonSize / 2
        let dotCenter = (SidebarMetrics.footerButtonSize + SidebarMetrics.footerStatusIconSize) / 2
            + SidebarMetrics.footerStatusDotOffset
            - ServerConnectionStatus.iconBadgeDotSize / 2
        let offset = dotCenter - radius
        let farthest = hypot(offset, offset) + ServerConnectionStatus.iconBadgeDotSize / 2
        #expect(farthest <= radius)
    }
}
#endif
