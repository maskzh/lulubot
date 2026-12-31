import LuluBotCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Bot 模型与思考等级选择器的共用选项构建逻辑（Mac 与 iOS 保持口径一致）
public enum BotModelPickerOptions {
    /// 「跟随 Agent 默认」哨兵选项 ID
    public static let defaultOptionId = ""

    /// 将当前存储的可选值规范化为选择器选中 ID（空或纯空白回退为默认哨兵）
    public static func selectedOptionId(from raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultOptionId : trimmed
    }

    /// 无服务端模型目录时的手动输入占位文案（Mac 与 iOS 共用）
    public static func fallbackPlaceholder(reportedModel: String?) -> String {
        if let reported = reportedModel?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty {
            return L("默认（\(reported)）", "Default (\(reported))")
        }
        return L("默认（留空跟随 Agent 配置）", "Default (leave empty)")
    }

    /// 构建模型下拉选项：首项为「默认（含当前 Hook 上报模型名）」，其余来自服务端探测目录
    public static func modelOptions(
        selectedModel: String?,
        catalog: [AgentModelOption],
        reportedModel: String?
    ) -> [OptionPickerItem] {
        let defaultTitle: String
        if let reported = reportedModel?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty {
            defaultTitle = L("默认（\(reported)）", "Default (\(reported))")
        } else {
            defaultTitle = L("默认", "Default")
        }
        var items: [OptionPickerItem] = [OptionPickerItem(id: defaultOptionId, title: defaultTitle)]
        var seen: Set<String> = [defaultOptionId]
        for entry in catalog {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let subtitle = entry.displayTitle == id ? nil : id
            items.append(OptionPickerItem(id: id, title: entry.displayTitle, subtitle: subtitle))
        }
        if let current = selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty,
           seen.insert(current).inserted {
            items.append(OptionPickerItem(id: current, title: current))
        }
        return items
    }

    /// 构建思考等级（effort）下拉选项：首项为「默认」，其余按对应 Agent CLI 实际支持的等级列出
    public static func effortOptions(
        integration: AgentIntegration,
        selectedEffort: String?
    ) -> [OptionPickerItem] {
        var items: [OptionPickerItem] = [OptionPickerItem(id: defaultOptionId, title: L("默认", "Default"))]
        var seen: Set<String> = [defaultOptionId]
        for level in integration.supportedEfforts {
            seen.insert(level.rawValue)
            items.append(OptionPickerItem(id: level.rawValue, title: level.displayTitle))
        }
        if let current = selectedEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty,
           seen.insert(current).inserted {
            let label = AgentEffort(rawValue: current)?.displayTitle ?? current
            items.append(OptionPickerItem(id: current, title: label))
        }
        return items
    }
}

/// 通用下拉选项（供模型、思考等级等原生弹出选择器共用）
public struct OptionPickerItem: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String?

    public init(id: String, title: String, subtitle: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}

/// Mac / iOS 共用原生弹出选择器（与 `AgentPicker` 同源：Mac 用 `NSPopUpButton`，iOS 用 `UIButton.menu`）
public struct OptionPicker: View {
    private let options: [OptionPickerItem]
    private let selectedId: String
    private let fallbackTitle: String
    private let isEnabled: Bool
    private let onSelect: (String) -> Void

    public init(
        options: [OptionPickerItem],
        selectedId: String,
        fallbackTitle: String = "",
        isEnabled: Bool = true,
        onSelect: @escaping (String) -> Void
    ) {
        self.options = options
        self.selectedId = selectedId
        self.fallbackTitle = fallbackTitle
        self.isEnabled = isEnabled
        self.onSelect = onSelect
    }

    public var body: some View {
        OptionPickerRepresentable(
            options: options,
            selectedId: selectedId,
            fallbackTitle: fallbackTitle,
            isEnabled: isEnabled,
            onSelect: onSelect
        )
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 选项签名：仅在选项或选中项变化时重建原生菜单，避免刷新展开中的菜单
private func optionPickerSignature(_ options: [OptionPickerItem], _ selectedId: String, _ fallbackTitle: String) -> String {
    options.map { "\($0.id)=\($0.title)#\($0.subtitle ?? "")" }.joined(separator: "|") + "##\(selectedId)##\(fallbackTitle)"
}

#if canImport(UIKit)
private struct OptionPickerRepresentable: UIViewRepresentable {
    let options: [OptionPickerItem]
    let selectedId: String
    let fallbackTitle: String
    let isEnabled: Bool
    let onSelect: (String) -> Void

    final class Coordinator {
        var onSelect: (String) -> Void = { _ in }
        var signature = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.plain()
        // 玻璃胶囊左右为半圆，留出水平内边距避免首字和指示图标被圆角裁切
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: DS.Spacing.sm, bottom: 0, trailing: DS.Spacing.sm)
        config.indicator = .popup
        config.baseForegroundColor = .secondaryLabel
        config.titleLineBreakMode = .byTruncatingMiddle
        let button = UIButton(configuration: config)
        button.showsMenuAsPrimaryAction = true
        button.changesSelectionAsPrimaryAction = true
        button.contentHorizontalAlignment = .trailing
        button.titleLabel?.numberOfLines = 1
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        updateUIView(button, context: context)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        button.isEnabled = isEnabled
        let signature = optionPickerSignature(options, selectedId, fallbackTitle)
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature

        var actions: [UIAction] = []
        if !options.contains(where: { $0.id == selectedId }) {
            let label = fallbackTitle.isEmpty ? selectedId : fallbackTitle
            actions.append(UIAction(title: label, state: .on) { _ in })
        }
        for option in options {
            actions.append(UIAction(
                title: option.title,
                subtitle: option.subtitle,
                state: option.id == selectedId ? .on : .off
            ) { [weak coordinator] _ in
                coordinator?.onSelect(option.id)
            })
        }
        button.menu = UIMenu(children: actions)
        button.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context _: Context) -> CGSize? {
        let intrinsic = uiView.intrinsicContentSize
        guard let width = proposal.width, width.isFinite else { return intrinsic }
        return CGSize(width: min(intrinsic.width, max(0, width)), height: intrinsic.height)
    }
}
#elseif canImport(AppKit)
private struct OptionPickerRepresentable: NSViewRepresentable {
    let options: [OptionPickerItem]
    let selectedId: String
    let fallbackTitle: String
    let isEnabled: Bool
    let onSelect: (String) -> Void

    /// Mac 详情弹框中弹出按钮的最大宽度（防止长模型名撑破 308pt 弹框）
    private static let maxPopupWidth: CGFloat = 186

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (String) -> Void = { _ in }
        var signature = ""

        @objc func picked(_ sender: NSPopUpButton) {
            guard let id = sender.selectedItem?.representedObject as? String else { return }
            onSelect(id)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.lineBreakMode = .byTruncatingMiddle
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.target = context.coordinator
        button.action = #selector(Coordinator.picked(_:))
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        button.isEnabled = isEnabled
        let signature = optionPickerSignature(options, selectedId, fallbackTitle)
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature

        button.removeAllItems()
        if !options.contains(where: { $0.id == selectedId }) {
            let label = fallbackTitle.isEmpty ? selectedId : fallbackTitle
            button.addItem(withTitle: label)
            button.lastItem?.representedObject = selectedId
        }
        for option in options {
            let item = NSMenuItem(title: option.title, action: nil, keyEquivalent: "")
            item.representedObject = option.id
            if let subtitle = option.subtitle, !subtitle.isEmpty {
                item.toolTip = subtitle
            }
            button.menu?.addItem(item)
        }
        if let index = button.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedId }) {
            button.selectItem(at: index)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context _: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        let cap = min(proposal.width ?? Self.maxPopupWidth, Self.maxPopupWidth)
        return CGSize(width: min(intrinsic.width, cap), height: intrinsic.height)
    }
}
#endif
