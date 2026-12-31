import LuluBotCore
import LuluBotDesign
import UIKit

/// 顶栏筛选按钮共享外观常量（对话 / 项目列表与制品页共用，保持图标与激活着色一致）
@MainActor
enum ToolbarFilterButtonStyle {
    /// 顶栏筛选按钮图标
    static let symbolName = "line.3.horizontal.decrease"
    /// 筛选按钮处于激活筛选时的品牌着色
    static let activeTintColor = UIColor(BrandTheme.accent)
}

/// 导航栏按钮属性幂等写入：值未变化时不触碰 UIKit 属性。
/// iOS 27 上重复设置 `UIBarButtonItem` 属性会刷新其视图并触发 SwiftUI 重新求值，
/// 在 `updateUIViewController` 中无条件写入会形成主线程 100% CPU 的更新循环。
extension UIBarButtonItem {
    /// 仅在无障碍标签变化时写入
    @MainActor
    func setAccessibilityLabelIfChanged(_ label: String) {
        guard accessibilityLabel != label else { return }
        accessibilityLabel = label
    }

    /// 仅在无障碍提示变化时写入
    @MainActor
    func setAccessibilityHintIfChanged(_ hint: String) {
        guard accessibilityHint != hint else { return }
        accessibilityHint = hint
    }

    /// 仅在可用状态变化时写入
    @MainActor
    func setEnabledIfChanged(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
    }

    /// 仅在选中态或激活着色变化时写入
    @MainActor
    func setSelectedIfChanged(_ selected: Bool, tint: UIColor?) {
        guard isSelected != selected || !Self.colorsEqual(tintColor, tint) else { return }
        isSelected = selected
        tintColor = tint
    }

    /// 比较可选颜色（两者都为空或颜色分量一致视为相同）
    private static func colorsEqual(_ lhs: UIColor?, _ rhs: UIColor?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.isEqual(rhs)
        default: false
        }
    }
}

extension UINavigationItem {
    /// 仅在右侧按钮身份顺序变化时替换，避免重复设置刷新导航栏
    @MainActor
    func setRightBarButtonItemsIfChanged(_ items: [UIBarButtonItem]) {
        let current = rightBarButtonItems ?? []
        guard current.count != items.count || zip(current, items).contains(where: { $0 !== $1 }) else { return }
        rightBarButtonItems = items.isEmpty ? nil : items
    }
}

/// 菜单按钮的延迟构建：每次展开前才读取 SwiftUI 侧最新状态，避免菜单被视图刷新打断
@MainActor
func makeDeferredToolbarMenu(_ model: @escaping @MainActor () -> MenuModel) -> UIMenu {
    UIMenu(children: [
        UIDeferredMenuElement.uncached { completion in
            let build: @MainActor () -> [UIMenuElement] = {
                NativeMenuBuilder.uiMenu(model()).children
            }
            if Foundation.Thread.isMainThread {
                MainActor.assumeIsolated { completion(build()) }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
            }
        }
    ])
}

/// 首页顶栏搜索按钮：放在右侧按钮组最左位，与「更多」/「服务器 + 筛选」共享同一玻璃背景
@MainActor
func makeHomeSearchBarItem(action: @escaping @MainActor () -> Void) -> UIBarButtonItem {
    let item = UIBarButtonItem(
        image: UIImage(systemName: "magnifyingglass"),
        primaryAction: UIAction { _ in action() }
    )
    item.accessibilityLabel = L("搜索", "Search")
    return item
}
