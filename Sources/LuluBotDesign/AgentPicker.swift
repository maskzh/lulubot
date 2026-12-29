import LuluBotCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Bot 详情的 Agent 选择器（Mac 与 iOS 共用）：原生弹出按钮显示当前 Agent，菜单项带品牌图标（原色）。
/// Mac 用 `NSPopUpButton`，iOS 用 `UIButton` 的弹出选择菜单。
public struct AgentPicker: View {
    private let agents: [ExternalAgent]
    private let selectedId: String
    /// 当前 Agent 不在可选列表里时显示的名字
    private let fallbackName: String
    private let isEnabled: Bool
    private let onSelect: (ExternalAgent) -> Void

    public init(
        agents: [ExternalAgent],
        selectedId: String,
        fallbackName: String,
        isEnabled: Bool = true,
        onSelect: @escaping (ExternalAgent) -> Void
    ) {
        self.agents = agents
        self.selectedId = selectedId
        self.fallbackName = fallbackName
        self.isEnabled = isEnabled
        self.onSelect = onSelect
    }

    public var body: some View {
        AgentPickerRepresentable(
            agents: agents,
            selectedId: selectedId,
            fallbackName: fallbackName,
            isEnabled: isEnabled,
            onSelect: onSelect
        )
        .fixedSize()
    }
}

/// 菜单项图标边长
private let agentPickerIconSide: CGFloat = 16

/// 选项签名：Agent 列表或选中项变化时才重建菜单，避免刷新正在展开的菜单
private func agentPickerSignature(_ agents: [ExternalAgent], _ selectedId: String, _ fallbackName: String) -> String {
    agents.map { "\($0.id)=\($0.name)" }.joined(separator: "|") + "#\(selectedId)#\(fallbackName)"
}

#if canImport(UIKit)
private struct AgentPickerRepresentable: UIViewRepresentable {
    let agents: [ExternalAgent]
    let selectedId: String
    let fallbackName: String
    let isEnabled: Bool
    let onSelect: (ExternalAgent) -> Void

    final class Coordinator {
        var onSelect: (ExternalAgent) -> Void = { _ in }
        var agents: [ExternalAgent] = []
        var selectedId = ""
        var fallbackName = ""
        var signature = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.plain()
        // 玻璃胶囊左右为半圆，留出水平内边距避免文本与指示图标被圆角裁切
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: DS.Spacing.sm, bottom: 0, trailing: DS.Spacing.sm)
        config.imagePadding = DS.Spacing.xs
        config.indicator = .popup
        config.baseForegroundColor = .secondaryLabel
        let button = UIButton(configuration: config)
        button.showsMenuAsPrimaryAction = true
        button.changesSelectionAsPrimaryAction = true
        updateUIView(button, context: context)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        coordinator.agents = agents
        coordinator.selectedId = selectedId
        coordinator.fallbackName = fallbackName
        button.isEnabled = isEnabled
        let signature = agentPickerSignature(agents, selectedId, fallbackName)
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature
        Self.applyMenu(to: button, coordinator: coordinator)
    }

    private static func applyMenu(to button: UIButton, coordinator: Coordinator) {
        let agents = coordinator.agents
        let selectedId = coordinator.selectedId
        let fallbackName = coordinator.fallbackName
        var actions: [UIAction] = []
        if !agents.contains(where: { $0.id == selectedId }) {
            actions.append(UIAction(title: fallbackName, state: .on) { _ in })
        }
        for agent in agents {
            actions.append(UIAction(
                title: agent.name,
                image: Self.icon(for: agent),
                state: agent.id == selectedId ? .on : .off
            ) { [weak coordinator, weak button] _ in
                guard let coordinator else { return }
                // 先恢复到当前实际选中项，避免取消确认或忙态拒绝后按钮停留在目标 Agent
                if let button, agent.id != coordinator.selectedId {
                    Self.applyMenu(to: button, coordinator: coordinator)
                }
                coordinator.onSelect(agent)
            })
        }
        button.menu = UIMenu(children: actions)
    }

    /// 品牌图标按原色绘制（不跟随按钮着色）
    private static func icon(for agent: ExternalAgent) -> UIImage? {
        guard let image = UIImage(named: AgentBrandIcon.imageName(for: agent)) else { return nil }
        let side = agentPickerIconSide
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            .image { _ in image.draw(in: CGRect(x: 0, y: 0, width: side, height: side)) }
            .withRenderingMode(.alwaysOriginal)
    }
}
#elseif canImport(AppKit)
private struct AgentPickerRepresentable: NSViewRepresentable {
    let agents: [ExternalAgent]
    let selectedId: String
    let fallbackName: String
    let isEnabled: Bool
    let onSelect: (ExternalAgent) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (ExternalAgent) -> Void = { _ in }
        var agents: [ExternalAgent] = []
        var selectedId = ""
        var signature = ""

        @objc func picked(_ sender: NSPopUpButton) {
            guard let id = sender.selectedItem?.representedObject as? String,
                  let agent = agents.first(where: { $0.id == id }) else { return }
            // 先恢复到当前实际选中项，避免取消确认或忙态拒绝后按钮停留在目标 Agent
            if id != selectedId,
               let index = sender.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedId }) {
                sender.selectItem(at: index)
            }
            onSelect(agent)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.target = context.coordinator
        button.action = #selector(Coordinator.picked(_:))
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        coordinator.agents = agents
        coordinator.selectedId = selectedId
        button.isEnabled = isEnabled
        let signature = agentPickerSignature(agents, selectedId, fallbackName)
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature
        button.removeAllItems()
        if !agents.contains(where: { $0.id == selectedId }) {
            button.addItem(withTitle: fallbackName)
            button.lastItem?.representedObject = selectedId
        }
        for agent in agents {
            let item = NSMenuItem(title: agent.name, action: nil, keyEquivalent: "")
            item.representedObject = agent.id
            item.image = MenuIcon.assetImage(AgentBrandIcon.imageName(for: agent)).nsImage()
            // macOS 27 起菜单图片默认隐藏，Agent 图标要始终显示
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
            button.menu?.addItem(item)
        }
        if let index = button.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedId }) {
            button.selectItem(at: index)
        }
    }
}
#endif
