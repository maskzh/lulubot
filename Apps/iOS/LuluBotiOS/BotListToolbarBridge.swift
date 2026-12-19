import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页导航栏原生按钮桥接：左侧为连接状态 badge（点击进设置），右侧为系统原生 `UIBarButtonItem(image:)`「新建 Bot」按钮；
/// 右侧菜单用 deferred 构建避免被 SwiftUI 刷新打断
struct BotListToolbarBridge: UIViewControllerRepresentable {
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
            status: status,
            showsCreate: showsCreate,
            canCreate: canCreate,
            onOpenSettings: onOpenSettings,
            createMenu: createMenu
        )
    }

    @MainActor
    final class Controller: UIViewController {
        private var status: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var leftHost: UIHostingController<AnyView>?
        private var leftItem: UIBarButtonItem?
        private var lastShownStatus: ServerConnectionStatus?
        private var rightItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyLeftIfAttached()
            applyRightIfAttached()
        }

        func sync(
            status: ServerConnectionStatus,
            showsCreate: Bool,
            canCreate: Bool,
            onOpenSettings: @escaping () -> Void,
            createMenu: @escaping @MainActor () -> MenuModel
        ) {
            self.status = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            applyLeftIfAttached()
            applyRightIfAttached()
        }

        /// 左侧连接状态按钮（标准 leading bar button item）
        private func applyLeftIfAttached() {
            guard let navItem = parent?.navigationItem else { return }
            if leftHost == nil {
                let host = UIHostingController(rootView: makeStatusView())
                host.sizingOptions = [.intrinsicContentSize]
                host.view.backgroundColor = .clear
                leftHost = host
                let item = UIBarButtonItem(customView: host.view)
                leftItem = item
                navItem.leftBarButtonItem = item
                lastShownStatus = status
                return
            }
            if lastShownStatus != status {
                lastShownStatus = status
                leftHost?.rootView = makeStatusView()
            } else if navItem.leftBarButtonItem !== leftItem {
                navItem.leftBarButtonItem = leftItem
            }
        }

        private func makeStatusView() -> AnyView {
            AnyView(
                Button { [weak self] in self?.onOpenSettings() } label: {
                    ServerConnectionStatusBadge(status: status)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, DS.Spacing.xxs)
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
