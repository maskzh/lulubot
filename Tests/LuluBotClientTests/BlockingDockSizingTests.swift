#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

/// 输入框上方的 blocking 卡片：宿主按 intrinsicContentSize 定高时，长说明换行后底部不能被裁
@Suite("blocking 卡片宿主高度")
@MainActor
struct BlockingDockSizingTests {
    /// 输入框区域宽度（窄窗口，说明文字会折成多行）
    private static let width: CGFloat = 460
    /// 布局取整误差
    private static let tolerance: CGFloat = 1

    private func makeSurface() -> BotSurface {
        let text = String(repeating: "替换会退出并重启 LuluBot 和 lulubot-server，进行中的 Bot 任务会被打断。", count: 3)
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("desc"), .string("row")])],
            ["id": .string("desc"), "component": .string("Text"), "text": .string(text)],
            ["id": .string("row"), "component": .string("Row"), "children": .array([.string("ok"), .string("no")])],
            ["id": .string("ok"), "component": .string("Button"), "child": .string("ok_t"), "variant": .string("primary"),
             "action": .object(["event": .object(["name": .string("confirm")])])],
            ["id": .string("ok_t"), "component": .string("Text"), "text": .string("现在替换")],
            ["id": .string("no"), "component": .string("Button"), "child": .string("no_t"),
             "action": .object(["event": .object(["name": .string("cancel")])])],
            ["id": .string("no_t"), "component": .string("Text"), "text": .string("先不替换")]
        ]
        return BotSurface(id: "dock-sizing", botId: "bot-1", mode: .blocking, title: "替换本机 LuluBot？", components: components)
    }

    private func intrinsicHeight(_ view: some View) -> CGFloat {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        host.frame = NSRect(x: 0, y: 0, width: Self.width, height: 100)
        host.layoutSubtreeIfNeeded()
        return host.intrinsicContentSize.height
    }

    @Test("根视图按实际宽度定宽后，intrinsic 高度与实际宽度下排版一致；不定宽时会少算（截图里的裁切）")
    func intrinsicHeightFollowsActualWidth() {
        let dock = BlockingSurfaceDock(surfaces: [makeSurface()], onDismiss: { _ in }, onAction: { _, _, _, _ in })
        let fitted = NSHostingController(rootView: dock)
            .sizeThatFits(in: CGSize(width: Self.width, height: .greatestFiniteMagnitude)).height

        #expect(intrinsicHeight(dock) < fitted - Self.tolerance)
        #expect(abs(intrinsicHeight(dock.frame(width: Self.width)) - fitted) <= Self.tolerance)
    }
}
#endif
