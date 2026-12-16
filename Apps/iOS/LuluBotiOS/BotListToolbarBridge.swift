import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页导航栏原生按钮桥接：左右统一用系统原生 `UIBarButtonItem(image:)`，
/// 确保左侧设置图标与右侧 `+` 在尺寸、字重、玻璃透亮度和正圆外形上完全一致；右侧菜单用 deferred 构建避免被 SwiftUI 刷新打断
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
        /// 连接中转圈按钮的固定边长（与系统栏位图标同高，保持圆形玻璃）
        private static let connectingSpinnerSide: CGFloat = 24

        private var lastStatus: ServerConnectionStatus?
        private var currentStatus: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var rightItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyIfAttached(forceLeft: true)
        }

        func sync(
            status: ServerConnectionStatus,
            showsCreate: Bool,
            canCreate: Bool,
            onOpenSettings: @escaping () -> Void,
            createMenu: @escaping @MainActor () -> MenuModel
        ) {
            self.currentStatus = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            applyIfAttached(forceLeft: false)
        }

        private func applyIfAttached(forceLeft: Bool) {
            guard let navItem = parent?.navigationItem else { return }

            if forceLeft || lastStatus != currentStatus || navItem.leftBarButtonItem == nil {
                lastStatus = currentStatus
                navItem.leftBarButtonItem = makeLeftItem(for: currentStatus)
            }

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

        private func makeLeftItem(for status: ServerConnectionStatus) -> UIBarButtonItem {
            let item: UIBarButtonItem
            switch status {
            case .connecting:
                let button = UIButton(type: .system)
                button.frame = CGRect(x: 0, y: 0, width: Self.connectingSpinnerSide, height: Self.connectingSpinnerSide)
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.isUserInteractionEnabled = false
                spinner.translatesAutoresizingMaskIntoConstraints = false
                spinner.startAnimating()
                button.addSubview(spinner)
                // 系统导航栏会把 customView 拉伸到玻璃圆尺寸，用约束让转圈始终居中
                NSLayoutConstraint.activate([
                    spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                    spinner.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                ])
                button.addAction(UIAction { [weak self] _ in self?.onOpenSettings() }, for: .touchUpInside)
                item = UIBarButtonItem(customView: button)
            case .connected:
                let image = UIImage(
                    systemName: ServerSettingsView.symbolName,
                    withConfiguration: UIImage.SymbolConfiguration.preferringMonochrome()
                )
                item = UIBarButtonItem(image: image, primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() })
            case .disconnected, .rejected:
                let image = UIImage(systemName: ServerConnectionStatus.warningSymbol)
                item = UIBarButtonItem(image: image, primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() })
            }
            item.accessibilityLabel = status == .connected ? L("设置", "Settings") : status.title
            return item
        }
    }
}
