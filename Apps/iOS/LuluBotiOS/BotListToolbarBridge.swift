import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 首页导航栏左侧标题 + 连接状态（标题与右侧新建按钮同一行）：点击状态徽标进入设置页
struct BotListNavTitleView: View {
    let title: String
    let status: ServerConnectionStatus
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            Text(title)
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button(action: onOpenSettings) {
                ServerConnectionStatusBadge(status: status)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(status.title)
            .accessibilityHint(L("打开设置", "Open Settings"))
        }
        .fixedSize()
    }
}

/// iOS 首页导航栏原生按钮桥接：左侧为自定义标题 + 连接状态，右侧为自带 deferred 菜单的「+ 新建 Bot」原生按钮，保证刷新时菜单不被打断
struct BotListToolbarBridge: UIViewControllerRepresentable {
    let title: String
    let status: ServerConnectionStatus
    let showsCreate: Bool
    let canCreate: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(
            title: title,
            status: status,
            showsCreate: showsCreate,
            canCreate: canCreate,
            onOpenSettings: onOpenSettings,
            createMenu: createMenu
        )
    }

    @MainActor
    final class Controller: UIViewController {
        private var headerTitle = L10n.appName
        private var status: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var leftHost: UIHostingController<AnyView>?
        private var leftItem: UIBarButtonItem?
        private var lastLeftState: (title: String, status: ServerConnectionStatus)?
        private var rightItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyLeftIfAttached()
            applyRightIfAttached()
        }

        func sync(
            title: String,
            status: ServerConnectionStatus,
            showsCreate: Bool,
            canCreate: Bool,
            onOpenSettings: @escaping () -> Void,
            createMenu: @escaping @MainActor () -> MenuModel
        ) {
            self.headerTitle = title
            self.status = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            applyLeftIfAttached()
            applyRightIfAttached()
        }

        /// 左侧标题与连接状态组合视图（仅在标题或状态变化时更新，避免无谓重建）
        private func applyLeftIfAttached() {
            guard let navItem = parent?.navigationItem else { return }
            if leftHost == nil {
                let host = UIHostingController(rootView: makeLeftView())
                host.sizingOptions = [.intrinsicContentSize]
                host.view.backgroundColor = .clear
                leftHost = host
                let item = UIBarButtonItem(customView: host.view)
                // 标题与状态直接放在导航栏上，不要外层玻璃胶囊底
                item.hidesSharedBackground = true
                leftItem = item
                navItem.leftBarButtonItem = item
                lastLeftState = (headerTitle, status)
                return
            }
            if lastLeftState?.title != headerTitle || lastLeftState?.status != status {
                lastLeftState = (headerTitle, status)
                leftHost?.rootView = makeLeftView()
            } else if navItem.leftBarButtonItem !== leftItem {
                navItem.leftBarButtonItem = leftItem
            }
        }

        private func makeLeftView() -> AnyView {
            AnyView(
                BotListNavTitleView(
                    title: headerTitle,
                    status: status,
                    onOpenSettings: { [weak self] in self?.onOpenSettings() }
                )
            )
        }

        private func applyRightIfAttached() {
            guard let navItem = parent?.navigationItem else { return }

            if !showsCreate {
                rightItem = nil
                if navItem.rightBarButtonItem != nil {
                    navItem.rightBarButtonItem = nil
                }
                return
            }

            if rightItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: "plus"),
                    menu: UIMenu(children: [
                        UIDeferredMenuElement.uncached { [weak self] completion in
                            let build: @MainActor () -> [UIMenuElement] = {
                                guard let self else { return [] }
                                return NativeMenuBuilder.uiMenu(self.createMenu()).children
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
                rightItem = item
            }
            rightItem?.isEnabled = canCreate
            if navItem.rightBarButtonItem !== rightItem {
                navItem.rightBarButtonItem = rightItem
            }
        }
    }
}
