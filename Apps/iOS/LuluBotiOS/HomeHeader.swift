import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 首页大标题渐隐状态：滚动时只驱动标题透明度，避免整页重算
@MainActor
@Observable
final class HomeHeaderFadeState {
    /// 标题不透明度（1 完全显示，0 完全隐藏）
    var titleOpacity: Double = 1
}

/// iOS 首页自定义头部：左侧大标题，右侧服务器与新建 Bot 按钮（系统导航栏大标题无法承载这组自定义按钮）
struct HomeHeader: View {
    let fadeState: HomeHeaderFadeState
    let serverIcon: ServerIcon
    let status: ServerConnectionStatus
    let canCreate: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel

    /// 标题与按钮的左右边距
    private static let horizontalPadding: CGFloat = 20
    /// 标题渐隐对应的滚动距离：向上滚过该距离后标题完全消失
    private static let titleFadeDistance: CGFloat = 24

    var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.sm) {
            Text(L10n.appName)
                .font(.largeTitle.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .opacity(fadeState.titleOpacity)
            Spacer(minLength: 0)
            HomeActionGroup(
                serverIcon: serverIcon,
                status: status,
                canCreate: canCreate,
                onOpenSettings: onOpenSettings,
                createMenu: createMenu
            )
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, DS.Spacing.xs)
        .padding(.bottom, DS.Spacing.md)
    }

    /// 按列表滚动偏移更新标题透明度：顶部回弹（负偏移）保持完全显示，向上滚动线性渐隐
    static func updateTitleOpacity(for scrollOffset: CGFloat, in state: HomeHeaderFadeState) {
        let progress = max(0, scrollOffset) / Self.titleFadeDistance
        state.titleOpacity = max(0, 1 - progress)
    }
}

/// 头部右侧「+」与服务器按钮：用透明 UIToolbar 承载，由系统渲染主干工具栏同款合并玻璃按钮组
private struct HomeActionGroup: UIViewRepresentable {
    let serverIcon: ServerIcon
    let status: ServerConnectionStatus
    let canCreate: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel

    /// 合并按钮组的布局宽度：两个系统工具栏按钮并排（「+」在左、服务器在右）的系统胶囊实测宽度
    private static let groupWidth: CGFloat = 108
    /// 与系统工具栏按钮一致的组高度
    private static let groupHeight: CGFloat = 48.5

    @MainActor
    final class Coordinator: NSObject {
        var onOpenSettings: () -> Void = {}
        var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        var statusHost: UIHostingController<AnyView>?
        var statusItem: UIBarButtonItem?
        var createItem: UIBarButtonItem?
        var lastStatus: ServerConnectionStatus?
        var lastIcon: ServerIcon?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIToolbar {
        let toolbar = UIToolbar(frame: .zero)
        let appearance = UIToolbarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.shadowColor = .clear
        toolbar.standardAppearance = appearance
        toolbar.scrollEdgeAppearance = appearance
        toolbar.compactAppearance = appearance
        toolbar.backgroundColor = .clear
        toolbar.clipsToBounds = false
        return toolbar
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIToolbar, context: Context) -> CGSize? {
        CGSize(width: Self.groupWidth, height: Self.groupHeight)
    }

    func updateUIView(_ toolbar: UIToolbar, context: Context) {
        let coordinator = context.coordinator
        coordinator.onOpenSettings = onOpenSettings
        coordinator.createMenu = createMenu
        let items = [makeCreateItem(in: coordinator), makeStatusItem(in: coordinator)]
        coordinator.createItem?.isEnabled = canCreate
        if toolbar.items?.count != items.count || zip(toolbar.items ?? [], items).contains(where: { $0 !== $1 }) {
            toolbar.items = items
        }
    }

    /// 「+」新建 Bot 按钮：菜单延迟构建，避免 SwiftUI 刷新打断展开中的菜单
    private func makeCreateItem(in coordinator: Coordinator) -> UIBarButtonItem {
        if coordinator.createItem == nil {
            let item = UIBarButtonItem(
                image: UIImage(systemName: "plus"),
                menu: UIMenu(children: [
                    UIDeferredMenuElement.uncached { [weak coordinator] completion in
                        let build: @MainActor () -> [UIMenuElement] = {
                            guard let coordinator else { return [] }
                            return NativeMenuBuilder.uiMenu(coordinator.createMenu()).children
                        }
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { completion(build()) }
                        } else {
                            DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                        }
                    }
                ])
            )
            item.accessibilityLabel = L("新建 Bot", "New Bot")
            coordinator.createItem = item
        }
        return coordinator.createItem ?? UIBarButtonItem()
    }

    /// 服务器按钮：SwiftUI 图标 + 状态角标，由工具栏合并组提供玻璃背景
    private func makeStatusItem(in coordinator: Coordinator) -> UIBarButtonItem {
        if coordinator.statusHost == nil {
            let host = UIHostingController(rootView: makeStatusView(in: coordinator))
            host.sizingOptions = [.intrinsicContentSize]
            host.view.backgroundColor = .clear
            coordinator.statusHost = host
            coordinator.statusItem = UIBarButtonItem(customView: host.view)
            coordinator.lastStatus = status
            coordinator.lastIcon = serverIcon
        } else if coordinator.lastStatus != status || coordinator.lastIcon != serverIcon {
            coordinator.lastStatus = status
            coordinator.lastIcon = serverIcon
            coordinator.statusHost?.rootView = makeStatusView(in: coordinator)
        }
        return coordinator.statusItem ?? UIBarButtonItem()
    }

    private func makeStatusView(in coordinator: Coordinator) -> AnyView {
        AnyView(
            ServerIconStatusButton(
                icon: serverIcon,
                status: status,
                onOpenSettings: { coordinator.onOpenSettings() }
            )
        )
    }
}
