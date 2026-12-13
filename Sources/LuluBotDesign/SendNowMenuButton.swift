import Foundation
import LuluBotCore
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 「立即发送」长按菜单：单击仍是普通发送，长按（Mac 按住后松手、iOS 系统长按）弹出原生菜单。
// 菜单统一走共享 `MenuModel` 与原生渲染器（AGENTS.md 第 3 节第 6 条），不使用 SwiftUI Menu。

/// 「立即发送」菜单定义：⌃↩ 提示 + 按 Agent 区分的副标题
public enum SendNowMenu {
    /// 长按判定阈值（秒）：足够短以贴近系统长按手感，又明显长于单击
    static let holdSeconds: TimeInterval = 0.35

    public static func model(hint: String, action: @escaping @MainActor () -> Void) -> MenuModel {
        MenuModel(elements: [
            .action(
                title: L("立即发送", "Send Now"),
                subtitle: hint,
                icon: .systemImage("bolt.fill"),
                keyEquivalent: "\r",
                keyEquivalentModifiers: [.control],
                handler: action
            )
        ])
    }
}

/// 覆盖在发送按钮视觉之上的命中层：自身不绘制内容，短按发送、长按弹菜单
public struct SendNowPressOverlay: View {
    let accessibilityLabel: String
    let help: String?
    let menu: @MainActor () -> MenuModel
    let onTap: () -> Void

    public init(
        accessibilityLabel: String,
        help: String? = nil,
        menu: @escaping @MainActor () -> MenuModel,
        onTap: @escaping () -> Void
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.help = help
        self.menu = menu
        self.onTap = onTap
    }

    public var body: some View {
        #if canImport(UIKit)
        UIKitPressOverlay(accessibilityLabel: accessibilityLabel, menu: menu, onTap: onTap)
        #elseif canImport(AppKit)
        AppKitPressOverlay(accessibilityLabel: accessibilityLabel, help: help, menu: menu, onTap: onTap)
        #endif
    }
}

#if canImport(UIKit)
/// iOS 透明按钮：单击走 `touchUpInside`，长按由系统的 `UIButton.menu` 弹出（`showsMenuAsPrimaryAction` 保持 false）
private struct UIKitPressOverlay: UIViewRepresentable {
    let accessibilityLabel: String
    let menu: @MainActor () -> MenuModel
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(menu: menu, onTap: onTap)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.backgroundColor = .clear
        button.showsMenuAsPrimaryAction = false
        button.accessibilityLabel = accessibilityLabel
        button.addAction(UIAction { [weak coordinator = context.coordinator] _ in
            coordinator?.onTap()
        }, for: .touchUpInside)
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator = context.coordinator] completion in
                // 菜单打开前按最新状态重建
                let build: @MainActor () -> [UIMenuElement] = {
                    guard let coordinator else { return [] }
                    return NativeMenuBuilder.uiMenu(coordinator.menu()).children
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { completion(build()) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                }
            }
        ])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        // 只更新状态，不重设 menu：重设会刷新正在展开的菜单
        context.coordinator.menu = menu
        context.coordinator.onTap = onTap
        button.accessibilityLabel = accessibilityLabel
    }

    final class Coordinator {
        var menu: @MainActor () -> MenuModel
        var onTap: () -> Void

        init(menu: @escaping @MainActor () -> MenuModel, onTap: @escaping () -> Void) {
            self.menu = menu
            self.onTap = onTap
        }
    }
}
#elseif canImport(AppKit)
/// Mac 透明绑定层：按住超过阈值后松手弹菜单，否则按普通点击发送
private struct AppKitPressOverlay: NSViewRepresentable {
    let accessibilityLabel: String
    let help: String?
    let menu: @MainActor () -> MenuModel
    let onTap: () -> Void

    func makeNSView(context: Context) -> LongPressMenuView {
        let view = LongPressMenuView()
        view.menuProvider = menu
        view.onTap = onTap
        apply(view)
        return view
    }

    func updateNSView(_ view: LongPressMenuView, context: Context) {
        view.menuProvider = menu
        view.onTap = onTap
        apply(view)
    }

    private func apply(_ view: LongPressMenuView) {
        view.toolTip = help
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel(accessibilityLabel)
    }
}

/// 只处理鼠标命中的透明视图：短按发送，按住后松手弹出原生菜单
@MainActor
private final class LongPressMenuView: NSView {
    var menuProvider: @MainActor () -> MenuModel = { MenuModel(elements: []) }
    var onTap: () -> Void = {}
    /// 本次按下的起始时间；松手时据此判定单击还是长按
    private var pressStartedAt: TimeInterval?

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressStartedAt = ProcessInfo.processInfo.systemUptime
    }

    override func mouseUp(with event: NSEvent) {
        let startedAt = pressStartedAt
        pressStartedAt = nil
        guard let startedAt else { return }
        if ProcessInfo.processInfo.systemUptime - startedAt >= SendNowMenu.holdSeconds {
            presentMenu()
        } else {
            onTap()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onTap()
        return true
    }

    private func presentMenu() {
        let model = menuProvider()
        guard !model.isEmpty else { return }
        let menu = NativeMenuBuilder.nsMenu(model)
        menu.update()
        let size = menu.size
        // 菜单底边贴在按钮上缘：输入框在窗口底部，向下弹会超出窗口
        menu.popUp(
            frameTopLeft: NSPoint(
                x: bounds.maxX - size.width,
                y: bounds.minY - DS.Popover.anchorSpacing - size.height
            ),
            in: self
        )
    }
}
#endif
