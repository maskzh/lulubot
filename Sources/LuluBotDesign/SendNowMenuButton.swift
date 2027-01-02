import Foundation
import LuluBotCore
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

// iOS「立即发送」长按菜单：单击仍是普通发送，系统长按弹出原生菜单。
// 菜单统一走共享 `MenuModel` 与原生渲染器（AGENTS.md 第 3 节第 6 条），不使用 SwiftUI Menu。
// Mac 不提供长按菜单，立即发送只走输入框的 ⌃↩ 快捷键。

/// 「立即发送」菜单定义：⌃↩ 提示 + 按 Agent 区分的副标题
public enum SendNowMenu {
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

#if canImport(UIKit)
/// 覆盖在发送按钮视觉之上的命中层：自身不绘制内容，短按发送、长按弹菜单
public struct SendNowPressOverlay: View {
    let accessibilityLabel: String
    let menu: @MainActor () -> MenuModel
    let onTap: () -> Void

    public init(
        accessibilityLabel: String,
        menu: @escaping @MainActor () -> MenuModel,
        onTap: @escaping () -> Void
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.menu = menu
        self.onTap = onTap
    }

    public var body: some View {
        UIKitPressOverlay(accessibilityLabel: accessibilityLabel, menu: menu, onTap: onTap)
    }
}

/// 用 UIControl 自带的上下文菜单：长按手势与 `UIButton.menu` 相同（长按期间键盘保持弹出），
/// 但提供脱离层级的空预览，避免系统把整块玻璃胶囊当成抬起源隐藏（输入框会跟着消失）
private final class SendNowMenuButton: UIButton {
    var menuProvider: @MainActor () -> MenuModel = { MenuModel(elements: []) }
    /// 系统上下文菜单在预览与菜单之间自带的间隙（实测约 4pt），锚点上移时扣除，使可见间距等于统一的菜单间距
    private static let systemMenuGap: CGFloat = DS.Spacing.xs

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        // 长按开始时按最新状态构建菜单
        let model = menuProvider()
        guard !model.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            NativeMenuBuilder.uiMenu(model)
        }
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        // 预览用脱离层级空容器：不隐藏按钮所在的玻璃胶囊；
        // 系统把菜单放在预览锚点上方并受自身右边距限制，把锚点设到输入胶囊右上角上方，
        // 让菜单悬在输入框正上方并尽量右对齐；系统在锚点与菜单之间还会自带一段间隙，需扣除
        guard let view = interaction.view else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        let capsuleRight = view.frame.maxX + DS.Control.composerButtonInset
        let capsuleTop = view.center.y - DS.Control.capsuleHeight / 2
        let anchor = CGPoint(x: capsuleRight, y: capsuleTop - (DS.Popover.anchorSpacing - Self.systemMenuGap))
        return UITargetedPreview(
            view: UIView(),
            parameters: parameters,
            target: UIPreviewTarget(container: view.superview ?? view, center: anchor)
        )
    }
}

/// iOS 透明按钮：单击走 `touchUpInside`，长按由系统的上下文菜单弹出
private struct UIKitPressOverlay: UIViewRepresentable {
    let accessibilityLabel: String
    let menu: @MainActor () -> MenuModel
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(menu: menu, onTap: onTap)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = SendNowMenuButton(type: .custom)
        button.backgroundColor = .clear
        button.accessibilityLabel = accessibilityLabel
        button.addAction(UIAction { [weak coordinator = context.coordinator] _ in
            coordinator?.onTap()
        }, for: .touchUpInside)
        button.menuProvider = { [weak coordinator = context.coordinator] in
            coordinator?.menu() ?? MenuModel(elements: [])
        }
        button.isContextMenuInteractionEnabled = true
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.menu = menu
        context.coordinator.onTap = onTap
        button.accessibilityLabel = accessibilityLabel
    }

    @MainActor
    final class Coordinator {
        var menu: @MainActor () -> MenuModel
        var onTap: () -> Void

        init(menu: @escaping @MainActor () -> MenuModel, onTap: @escaping () -> Void) {
            self.menu = menu
            self.onTap = onTap
        }
    }
}
#endif
