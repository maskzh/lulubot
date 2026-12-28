import A2UICore
import A2UISwiftUI
import BasicCatalog
import BasicCatalogSwiftUI
import LuluBotCore
import OrderedJSON
import SwiftUI

// MARK: - A2UI 卡片排版与尺寸常量（Mac 与 iOS 共用，取值来自 DS 令牌）

/// A2UI 卡片的统一视觉度量（严格对齐 LuluBot 暖棕极简风格与信息层级）
enum A2UIMetrics {
    /// 卡片 Header 主标题字号（始终大于正文，确保视觉头重脚轻消除）
    static let headerTitleSize: CGFloat = DS.FontSize.lg
    /// 卡片 Header 副标题字号
    static let headerSubtitleSize: CGFloat = DS.FontSize.sm
    /// 卡片 Header 与 Body 之间的极淡分割线颜色
    static let headerDividerColor: Color = .primary.opacity(0.07)
    /// 卡片内联最小宽度（确保短卡片紧凑且标题与角标不拥挤）
    static let inlineCardMinWidth: CGFloat = DS.Layout.cardMinWidth
    /// 卡片内联最大宽度（长文本与表单优雅延展至上限，告别右侧大面积留白）
    static let inlineCardMaxWidth: CGFloat = DS.Layout.cardMaxWidth
    /// 已提交卡片详情 Sheet 宽度（Mac，与内联卡片上限一致；iOS 用 sheet 撑满屏宽）
    static let detailSheetWidth: CGFloat = DS.Layout.cardMaxWidth
    /// 已提交卡片详情 Sheet 最大高度
    static let detailSheetMaxHeight: CGFloat = DS.Layout.cardDetailSheetMaxHeight
    /// 内联卡片连续圆角（对齐 macOS 26/27 Liquid Glass 大圆角）
    static let inlineCardCornerRadius: CGFloat = DS.Radius.popover
    /// 内联卡片水平内边距
    static let inlineCardPaddingH: CGFloat = DS.Spacing.xxl
    /// 内联卡片垂直内边距
    static let inlineCardPaddingV: CGFloat = DS.Spacing.xl

    /// 正文字号（舒适桌面阅读）
    static let bodyFontSize: CGFloat = DS.FontSize.base
    /// 正文行距
    static let bodyLineSpacing: CGFloat = DS.Typography.lineSpacing
    /// 正文前景色不透明度（避免纯黑刺眼，与主标题拉开权重）
    static let bodyForegroundOpacity: Double = 0.88
    /// 辅助说明 / caption 字号
    static let captionFontSize: CGFloat = DS.FontSize.sm
    /// 表单字段 label 字号
    static let fieldLabelFontSize: CGFloat = DS.FontSize.sm
    /// 表单 label 与下方控件的紧贴间距
    static let fieldLabelSpacing: CGFloat = DS.Spacing.xs
    /// h1 标题字号
    static let h1FontSize: CGFloat = DS.FontSize.xl
    /// h2 标题字号
    static let h2FontSize: CGFloat = DS.FontSize.lg
    /// h3 标题字号
    static let h3FontSize: CGFloat = DS.FontSize.base
    /// h4 标题字号
    static let h4FontSize: CGFloat = DS.FontSize.base
    /// h5 标题字号
    static let h5FontSize: CGFloat = DS.FontSize.md

    /// 紧凑桌面按钮字号
    static let buttonFontSize: CGFloat = DS.FontSize.md

    /// 单层通透输入框连续圆角
    static let textFieldCornerRadius: CGFloat = DS.Radius.md
    /// 单层输入框水平内边距
    static let textFieldPaddingH: CGFloat = DS.Spacing.lg
    /// 单层输入框垂直内边距
    static let textFieldPaddingV: CGFloat = DS.Spacing.sm

    /// ChoicePicker 选项行间距
    static let choiceRowSpacing: CGFloat = DS.Spacing.xs
    /// ChoicePicker / CheckBox 单选与复选图标尺寸
    static let choiceIconSize: CGFloat = DS.FontSize.lg
    /// ChoicePicker 选项图标与文案间距
    static let choiceIconTextSpacing: CGFloat = DS.Spacing.md
    /// ChoicePicker 选项行垂直内边距
    static let choiceRowPaddingV: CGFloat = DS.Spacing.xs
    /// ChoicePicker 选项行水平内边距（配合胶囊悬停底视觉柔和）
    static let choiceRowPaddingH: CGFloat = DS.Spacing.md

    /// Column 默认子项纵向间距（区分不同控件组）
    static let columnSpacing: CGFloat = DS.Spacing.lg
    /// 操作按钮行与上方表单/正文区的额外间距（加上默认 10pt 共 12pt）
    static let actionRowExtraTopSpacing: CGFloat = DS.Spacing.xxs
}

// MARK: - 按钮内文本环境标记

extension EnvironmentValues {
    /// 标识当前 Text 是否位于 A2UIButton 内部，以便继承紧凑按钮字号与前景色
    @Entry var luluA2UIInsideButton: Bool = false
    /// 标识当前 Surface 是否按内容自适应宽度（对话流内联卡片启用，底部 Dock 关闭）
    @Entry var luluA2UIFitContentWidth: Bool = false
}

// MARK: - 官方 Style 扩展：Button / TextField / Card

/// LuluBot macOS 原生 Liquid Glass 按钮兜底样式（通过官方 `.a2uiButtonStyle` 注入；常规渲染由 `LuluA2UIButton` 直接应用 `.buttonStyle(.glass / .borderless)`，主按钮靠品牌色 tint 区分）
struct LuluA2UIButtonStyle: A2UIButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LuluA2UIButtonBody(configuration: configuration)
    }
}

private struct LuluA2UIButtonBody: View {
    let configuration: A2UIButtonStyleConfiguration
    @Environment(\.a2uiTheme) private var theme

    private var primaryColor: Color {
        if let primaryHex = theme?["primaryColor"]?.stringValue, !primaryHex.isEmpty {
            return Color(hex: primaryHex)
        }
        return BrandTheme.accent
    }

    var body: some View {
        let label = configuration.label
            .environment(\.luluA2UIInsideButton, true)
            .font(.system(size: A2UIMetrics.buttonFontSize, weight: .medium))
            .lineLimit(1)

        switch configuration.variant {
        case .primary:
            label
                .foregroundStyle(BrandTheme.onAccent)
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.vertical, DS.Spacing.xs)
                .glassEffect(.regular.tint(primaryColor).interactive(), in: .capsule)
                .opacity(configuration.isDisabled ? 0.45 : 1)
        case .standard:
            label
                .foregroundStyle(Color.primary)
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.vertical, DS.Spacing.xs)
                .glassEffect(.regular.interactive(), in: .capsule)
                .opacity(configuration.isDisabled ? 0.45 : 1)
        case .borderless:
            label
                .foregroundStyle(primaryColor)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, DS.Spacing.xs)
                .opacity(configuration.isDisabled ? 0.45 : 1)
        }
    }
}

/// LuluBot macOS 单层干净输入框样式（通过官方 `.a2uiTextFieldStyle` 注入，彻底去除双层灰框）
struct LuluA2UITextFieldStyle: A2UITextFieldStyle {
    func makeBody(configuration: Configuration) -> some View {
        LuluA2UITextFieldBody(configuration: configuration)
    }
}

private struct LuluA2UITextFieldBody: View {
    let configuration: A2UITextFieldStyleConfiguration
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool

    /// 校验失败时的描边宽度
    private static let errorBorderWidth: CGFloat = 1.25

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: A2UIMetrics.textFieldCornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: A2UIMetrics.fieldLabelSpacing) {
            if let label = configuration.label {
                label
                    .font(.system(size: A2UIMetrics.fieldLabelFontSize, weight: .medium))
                    .foregroundStyle(configuration.hasError ? Color.red : Color.secondary)
            }

            configuration.field
                .textFieldStyle(.plain)
                // 聚焦描边由下方自绘，关掉系统聚焦效果（Mac 上会在框内再叠一层深色矩形）
                .focusEffectDisabled()
                .focused($isFocused)
                .font(.system(size: A2UIMetrics.bodyFontSize))
                .padding(.horizontal, A2UIMetrics.textFieldPaddingH)
                .padding(.vertical, A2UIMetrics.textFieldPaddingV)
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(fieldBackground)
                    }
                }
                .overlay {
                    if configuration.hasError {
                        shape.strokeBorder(Color.red, lineWidth: Self.errorBorderWidth)
                    } else if isFocused {
                        shape.strokeBorder(BrandTheme.focusRing, lineWidth: DS.Stroke.focus)
                    } else {
                        shape.strokeBorder(borderColor, lineWidth: DS.Stroke.hairline)
                    }
                }

            configuration.checkMessage
        }
    }

    private var fieldBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.055)
            : Color.white.opacity(0.76)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.13)
    }
}

/// LuluBot macOS 内嵌 Card 子组件样式（通过官方 `.a2uiCardStyle` 注入）
struct LuluA2UICardStyle: A2UICardStyle {
    func makeBody(configuration: Configuration) -> some View {
        LuluA2UICardBody(configuration: configuration)
    }
}

private struct LuluA2UICardBody: View {
    let configuration: A2UICardStyleConfiguration
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
        configuration.content
            .padding(DS.Spacing.xl)
            .background(
                colorScheme == .dark ? Color.white.opacity(0.04) : Color.primary.opacity(0.025),
                in: shape
            )
            .overlay {
                shape.strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.09) : DS.Stroke.subtleBorder,
                    lineWidth: DS.Stroke.hairline
                )
            }
    }
}

// MARK: - 自定义 macOS BasicCatalog（100% 沿用官方 schema 与协议版本，仅优化视图呈现）

@MainActor
enum LuluA2UICatalog {
    /// 构建包含 macOS 精细打磨组件的全部版本 Catalog（复用官方 schema、functions 与版本路由）
    static let allCatalogs: [Catalog<ComponentImplementation>] = A2UIProtocolVersion.allCases.map { version in
        let base = BasicCatalogImplementation.makeCatalog(version: version)
        let components = base.components.values.map { impl -> ComponentImplementation in
            switch impl.name {
            case "Button":
                return ComponentImplementation(api: impl) { node in LuluA2UIButton(node: node) }
            case "Text":
                return ComponentImplementation(api: impl) { node in LuluA2UIText(node: node) }
            case "ChoicePicker":
                return ComponentImplementation(api: impl) { node in LuluA2UIChoicePicker(node: node) }
            case "CheckBox":
                return ComponentImplementation(api: impl) { node in LuluA2UICheckBox(node: node) }
            case "Column":
                return ComponentImplementation(api: impl) { node in LuluA2UIColumn(node: node) }
            case "Divider":
                return ComponentImplementation(api: impl) { node in LuluA2UIDivider(node: node) }
            default:
                return impl
            }
        }
        return Catalog(
            id: base.id,
            protocolVersion: base.protocolVersion,
            components: components,
            functions: Array(base.functions.values),
            themeSchema: base.themeSchema
        )
    }

    /// 创建挂载 LuluBot macOS 定制 Catalog 的官方 Surface 视图
    static func makeSurface(viewModel: SurfaceViewModel) -> Surface {
        Surface(
            viewModel: viewModel,
            catalogs: allCatalogs + [LuluA2UIExtensionCatalog.catalog],
            defaultCatalogID: viewModel.defaultCatalogID
                ?? BasicCatalog.catalogURI(version: viewModel.protocolVersion)
        )
    }
}

// MARK: - 定制 Button：macOS 26+ 原生 Liquid Glass 按钮

private struct LuluA2UIButton: View {
    let node: Node
    @Environment(\.a2uiTheme) private var theme

    private var isDisabled: Bool {
        !node.isValid || node.bool(for: "disabled") == true
    }

    private var hasExplicitLabel: Bool {
        node.explicitAccessibilityAttributes?.label?.isEmpty == false
    }

    private var childNode: Node? {
        node.child(for: "child")
    }

    private var variant: A2UIButtonStyleConfiguration.Variant {
        A2UIButtonStyleConfiguration.Variant(rawValue: node.string(for: "variant") ?? "") ?? .standard
    }

    private var action: ResolvedAction? {
        node.action(for: "action", userActivation: true)
    }

    private var primaryColor: Color {
        if let primaryHex = theme?["primaryColor"]?.stringValue, !primaryHex.isEmpty {
            return Color(hex: primaryHex)
        }
        return BrandTheme.accent
    }

    var body: some View {
        styledButton
            .controlSize(.regular)
            .disabled(isDisabled)
            .accessibilityIdentifier("a2ui-\(node.id)")
            .transformPreference(A2UIAccessibleTextKey.self) { text in
                if hasExplicitLabel { text = [] }
            }
    }

    @ViewBuilder
    private var styledButton: some View {
        switch variant {
        case .primary:
            // 带品牌色的 .glass 与 .glassProminent 外观一致，但 Mac 上有悬停反馈
            baseButton
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .tint(primaryColor)
        case .standard:
            baseButton
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
        case .borderless:
            baseButton
                .buttonStyle(.borderless)
                .tint(primaryColor)
        }
    }

    private var baseButton: some View {
        Button(action: { action?() }) {
            if let childNode {
                ComponentNodeView(node: childNode)
                    .environment(\.luluA2UIInsideButton, true)
                    .font(.system(size: A2UIMetrics.buttonFontSize, weight: .medium))
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - 定制 Text：清晰 macOS 排版阶梯

private struct LuluA2UIText: View {
    let node: Node
    @Environment(\.luluA2UIInsideButton) private var isInsideButton

    private var textContent: String {
        node.string(for: "text") ?? ""
    }

    private var variant: String {
        node.string(for: "variant") ?? "body"
    }

    var body: some View {
        renderedContent
            .accessibilityIdentifier("a2ui-\(node.id)")
            .a2uiAccessibleText(textContent)
            .a2uiAccessibilityElement(for: node, children: .combine)
    }

    @ViewBuilder
    private var renderedContent: some View {
        if isInsideButton {
            Text(Self.inlineMarkdown(textContent))
                .font(.system(size: A2UIMetrics.buttonFontSize, weight: .medium))
        } else {
            switch variant {
            case "h1", "h2", "h3", "h4", "h5":
                let level = Int(variant.dropFirst()) ?? 1
                Text(Self.inlineMarkdown(textContent))
                    .font(Self.headingFont(level: level))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHeading(Self.headingLevel(level))
            case "caption":
                Text(Self.inlineMarkdown(textContent))
                    .font(.system(size: A2UIMetrics.captionFontSize))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            default:
                bodyBlocks(textContent)
            }
        }
    }

    /// 正文段落渲染：支持分段与简单行内 Markdown，统一 13pt regular + 舒适行距
    @ViewBuilder
    private func bodyBlocks(_ raw: String) -> some View {
        let paragraphs = raw.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if paragraphs.count <= 1 {
            Text(Self.inlineMarkdown(paragraphs.first ?? raw))
                .font(.system(size: A2UIMetrics.bodyFontSize))
                .foregroundStyle(.primary.opacity(A2UIMetrics.bodyForegroundOpacity))
                .lineSpacing(A2UIMetrics.bodyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    Text(Self.inlineMarkdown(paragraphs[index]))
                        .font(.system(size: A2UIMetrics.bodyFontSize))
                        .foregroundStyle(.primary.opacity(A2UIMetrics.bodyForegroundOpacity))
                        .lineSpacing(A2UIMetrics.bodyLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private static func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .system(size: A2UIMetrics.h1FontSize, weight: .semibold)
        case 2: return .system(size: A2UIMetrics.h2FontSize, weight: .semibold)
        case 3: return .system(size: A2UIMetrics.h3FontSize, weight: .semibold)
        case 4: return .system(size: A2UIMetrics.h4FontSize, weight: .semibold)
        default: return .system(size: A2UIMetrics.h5FontSize, weight: .semibold)
        }
    }

    private static func headingLevel(_ level: Int) -> AccessibilityHeadingLevel {
        switch level {
        case 1: return .h1
        case 2: return .h2
        case 3: return .h3
        case 4: return .h4
        case 5: return .h5
        default: return .h6
        }
    }

    /// 卡片内联 Markdown 缓存上限（覆盖多张 A2UI 卡片的标题与正文段落）
    private static let inlineMarkdownCacheCapacity = 512
    @MainActor
    private static var inlineMarkdownCache = BoundedCache<String, AttributedString>(capacity: inlineMarkdownCacheCapacity)

    @MainActor
    private static func inlineMarkdown(_ text: String) -> AttributedString {
        if let cached = inlineMarkdownCache[text] {
            return cached
        }
        let parsed: AttributedString
        if var attributed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            for run in attributed.runs {
                if run.link != nil { attributed[run.range].link = nil }
                if run.imageURL != nil { attributed[run.range].imageURL = nil }
            }
            parsed = attributed
        } else {
            parsed = AttributedString(text)
        }
        inlineMarkdownCache[text] = parsed
        return parsed
    }
}

// MARK: - 定制 ChoicePicker：紧凑 macOS 桌面选项列表与 Chips

private struct LuluA2UIChoicePicker: View {
    let node: Node

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.luluA2UIFitContentWidth) private var fitContentWidth
    @State private var filterText = ""
    @State private var fallbackSelections: [String] = []

    private struct OptionItem: Identifiable, Equatable {
        let id: String
        let label: String
        let value: String
    }

    private var labelText: String {
        node.string(for: "label") ?? ""
    }

    private var variant: String {
        node.string(for: "variant") ?? "mutuallyExclusive"
    }

    private var displayStyle: String {
        node.string(for: "displayStyle") ?? "checkbox"
    }

    private var isFilterable: Bool {
        node.bool(for: "filterable") ?? false
    }

    private var hasError: Bool {
        !node.validationErrors.isEmpty
    }

    private var options: [OptionItem] {
        if let array = node.array(for: "options") {
            return array.enumerated().compactMap { index, element in
                if let str = element as? String {
                    return OptionItem(id: str, label: str, value: str)
                }
                if let dict = element as? ResolvedDictionary {
                    let label =
                        (dict["label"] as? String)
                        ?? (dict["label"] as? DataBinding<String>)?.value
                        ?? L("选项 \(index + 1)", "Option \(index + 1)")
                    let value =
                        (dict["value"] as? String)
                        ?? (dict["value"] as? DataBinding<String>)?.value
                        ?? "\(index)"
                    return OptionItem(id: value, label: label, value: value)
                }
                return nil
            }
        }
        if let json = node.jsonValue(for: "options"), let array = json.arrayValue {
            return array.enumerated().map { index, item in
                if let str = item.stringValue {
                    return OptionItem(id: str, label: str, value: str)
                }
                let optLabel = item["label"]?.stringValue ?? L("选项 \(index + 1)", "Option \(index + 1)")
                let optVal = item["value"]?.stringValue ?? "\(index)"
                return OptionItem(id: optVal, label: optLabel, value: optVal)
            }
        }
        return []
    }

    private var filteredOptions: [OptionItem] {
        if filterText.isEmpty { return options }
        return options.filter { $0.label.localizedCaseInsensitiveContains(filterText) }
    }

    private var selectedValues: [String] {
        if let arrayBinding = node.dataBinding(for: "value") as DataBinding<[String]>? {
            return arrayBinding.value ?? fallbackSelections
        }
        if let stringBinding = node.dataBinding(for: "value") as DataBinding<String>? {
            if let val = stringBinding.value, !val.isEmpty {
                return [val]
            }
            return fallbackSelections
        }
        if let str = node.string(for: "value"), !str.isEmpty {
            return [str]
        }
        return fallbackSelections
    }

    private func selectionBinding(forOptionValue value: String) -> Binding<Bool> {
        Binding(
            get: { selectedValues.contains(value) },
            set: { isOn in
                guard isOn != selectedValues.contains(value) else { return }
                guard isOn || variant != "mutuallyExclusive" else { return }
                toggleSelection(value)
            }
        )
    }

    private func toggleSelection(_ optionVal: String) {
        var current = selectedValues
        if variant == "mutuallyExclusive" {
            current = [optionVal]
        } else {
            if let idx = current.firstIndex(of: optionVal) {
                current.remove(at: idx)
            } else {
                current.append(optionVal)
            }
        }
        if let binding = node.dataBinding(for: "value") as DataBinding<[String]>? {
            binding.set(current)
        } else if let stringBinding = node.dataBinding(for: "value") as DataBinding<String>? {
            stringBinding.set(current.first ?? "")
        } else {
            fallbackSelections = current
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: A2UIMetrics.fieldLabelSpacing) {
            if !labelText.isEmpty {
                Text(labelText)
                    .font(.system(size: A2UIMetrics.fieldLabelFontSize, weight: .medium))
                    .foregroundStyle(hasError ? Color.red : Color.secondary)
            }

            if isFilterable {
                let searchShape = RoundedRectangle(cornerRadius: A2UIMetrics.textFieldCornerRadius, style: .continuous)
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: DS.FontSize.md))
                        .foregroundStyle(.secondary)
                    TextField(L("搜索选项", "Search options"), text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: A2UIMetrics.bodyFontSize))
                }
                .padding(.horizontal, A2UIMetrics.textFieldPaddingH)
                .padding(.vertical, DS.Spacing.xs)
                .background(
                    Color.primary.opacity(0.06),
                    in: searchShape
                )
                .overlay {
                    searchShape.strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.14),
                        lineWidth: DS.Stroke.hairline
                    )
                }
                .accessibilityIdentifier("A2UIChoicePicker_Search_\(node.id)")
            }

            if displayStyle == "chips" {
                chipsView
            } else {
                compactListView
            }

            A2UICheckMessage(node: node, identifierPrefix: "A2UIChoicePicker")
        }
        .a2uiAccessibilityElement(for: node, children: .contain)
    }

    private var compactListView: some View {
        let rowShape = Capsule()
        return VStack(alignment: .leading, spacing: A2UIMetrics.choiceRowSpacing) {
            ForEach(filteredOptions) { option in
                let isSelected = selectedValues.contains(option.value)
                Button(action: { toggleSelection(option.value) }) {
                    HStack(alignment: .center, spacing: A2UIMetrics.choiceIconTextSpacing) {
                        Image(
                            systemName: variant == "mutuallyExclusive"
                                ? (isSelected ? "largecircle.fill.circle" : "circle")
                                : (isSelected ? "checkmark.square.fill" : "square")
                        )
                        .font(.system(size: A2UIMetrics.choiceIconSize, weight: .regular))
                        .foregroundStyle(isSelected ? BrandTheme.accent : Color.secondary.opacity(0.65))
                        .accessibilityHidden(true)

                        Text(option.label)
                            .font(.system(size: A2UIMetrics.bodyFontSize))
                            .foregroundStyle(.primary.opacity(0.90))
                            .fixedSize(horizontal: false, vertical: true)

                        if !fitContentWidth {
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, A2UIMetrics.choiceRowPaddingH)
                    .padding(.vertical, A2UIMetrics.choiceRowPaddingV)
                    .contentShape(rowShape)
                }
                .buttonStyle(.plain)
                .hoverRow(in: rowShape, isSelected: false)
                .accessibilityIdentifier("A2UIChoiceOption_\(option.value)")
                .modifier(
                    ChoiceOptionAccessibility(
                        label: option.label,
                        isSelected: selectionBinding(forOptionValue: option.value),
                        isMultipleSelection: variant != "mutuallyExclusive"
                    )
                )
            }
        }
        // 抵消选项行左侧微内边距，使图标左缘与上方 label 严格对齐
        .padding(.leading, -A2UIMetrics.choiceRowPaddingH)
    }

    private var chipsView: some View {
        CompactFlowLayout(spacing: DS.Spacing.sm, lineSpacing: DS.Spacing.sm) {
            ForEach(filteredOptions) { option in
                let isSelected = selectedValues.contains(option.value)
                Button(action: { toggleSelection(option.value) }) {
                    Text(option.label)
                        .font(.system(size: A2UIMetrics.buttonFontSize, weight: isSelected ? .medium : .regular))
                        .padding(.horizontal, DS.Spacing.lg)
                        .padding(.vertical, DS.Spacing.xs)
                        .background(
                            isSelected
                                ? BrandTheme.accent
                                : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.05)),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? BrandTheme.onAccent : .primary)
                        .overlay {
                            if !isSelected {
                                Capsule().strokeBorder(
                                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.primary.opacity(0.12),
                                    lineWidth: DS.Stroke.hairline
                                )
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("A2UIChoiceOption_\(option.value)")
                .modifier(
                    ChoiceOptionAccessibility(
                        label: option.label,
                        isSelected: selectionBinding(forOptionValue: option.value),
                        isMultipleSelection: variant != "mutuallyExclusive"
                    )
                )
            }
        }
    }
}

private struct ChoiceOptionAccessibility: ViewModifier {
    let label: String
    let isSelected: Binding<Bool>
    let isMultipleSelection: Bool

    func body(content: Content) -> some View {
        if isMultipleSelection {
            content.accessibilityRepresentation {
                Toggle(label, isOn: isSelected)
            }
        } else {
            content.accessibilityAddTraits(isSelected.wrappedValue ? .isSelected : [])
        }
    }
}

/// Chips 流式换行布局
private struct CompactFlowLayout: Layout {
    var spacing: CGFloat = DS.Spacing.sm
    var lineSpacing: CGFloat = DS.Spacing.sm

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        compute(maxWidth: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, origins) = compute(maxWidth: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func compute(maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                maxLineWidth = max(maxLineWidth, x - spacing)
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        maxLineWidth = max(maxLineWidth, x > 0 ? x - spacing : 0)
        return (CGSize(width: maxLineWidth, height: y + lineHeight), origins)
    }
}

// MARK: - 定制 CheckBox：紧凑原生感与 13pt 基线对齐

private struct LuluA2UICheckBox: View {
    let node: Node

    private var labelText: String {
        node.string(for: "label") ?? ""
    }

    private var isOn: Binding<Bool> {
        node.binding(for: "value", default: false)
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Button(action: { isOn.wrappedValue.toggle() }) {
                HStack(alignment: .firstTextBaseline, spacing: A2UIMetrics.choiceIconTextSpacing) {
                    Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                        .font(.system(size: A2UIMetrics.choiceIconSize, weight: .regular))
                        .foregroundStyle(isOn.wrappedValue ? BrandTheme.accent : Color.secondary.opacity(0.65))
                        .accessibilityHidden(true)

                    if !labelText.isEmpty {
                        Text(labelText)
                            .font(.system(size: A2UIMetrics.bodyFontSize))
                            .foregroundStyle(!node.isValid ? Color.red : Color.primary.opacity(0.90))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, DS.Spacing.xxs)
                .contentShape(rowShape)
            }
            .buttonStyle(.plain)
            .accessibilityRepresentation {
                Toggle(labelText, isOn: isOn)
            }
            .accessibilityIdentifier("a2ui-\(node.id)")
            .a2uiAccessibilityControl(for: node)

            A2UICheckMessage(node: node, identifierPrefix: "A2UICheckBox")
        }
    }
}

// MARK: - 定制 Column：表单控件组与操作按钮区清晰呼吸感

private struct LuluA2UIColumn: View {
    let node: Node

    @Environment(\.a2uiCatalogs) private var catalogs
    @Environment(\.a2uiDefaultCatalogID) private var defaultCatalogID
    @Environment(\.luluA2UIFitContentWidth) private var fitContentWidth

    private var children: [Node] {
        node.renderedChildren(for: "children", in: catalogs, defaultCatalogID: defaultCatalogID)
    }

    private var align: String {
        node.string(for: "align") ?? "stretch"
    }

    /// 内联自适应宽度模式下不强行横向拉伸，让容器紧贴内容宽度
    private var shouldStretch: Bool {
        align == "stretch" && !fitContentWidth
    }

    private var justify: String {
        node.string(for: "justify") ?? "start"
    }

    private var isDistributed: Bool {
        justify == "spaceBetween" || justify == "spaceAround" || justify == "spaceEvenly"
    }

    var body: some View {
        if justify == "start" {
            // 常规竖排：按钮 / 按钮行统一贴右侧
            ActionTrailingColumnLayout(alignment: horizontalAlignment, spacing: A2UIMetrics.columnSpacing) {
                ForEach(Array(children.enumerated()), id: \.element.id) { index, childNode in
                    let isAction = isActionRow(childNode)
                    ComponentNodeView(node: childNode)
                        .frame(maxWidth: shouldStretch ? .infinity : nil, alignment: isAction ? .trailing : childAlignment)
                        .padding(.top, extraTopSpacing(for: childNode, at: index))
                        .layoutValue(key: IsActionRow.self, value: isAction)
                }
            }
            .frame(maxWidth: shouldStretch ? .infinity : nil, alignment: frameAlignment)
            .a2uiAccessibilityElement(for: node, children: .contain)
        } else {
            distributedBody
        }
    }

    private var distributedBody: some View {
        let renderedChildren = children
        return VStack(alignment: horizontalAlignment, spacing: isDistributed ? 0 : A2UIMetrics.columnSpacing) {
            if justify == "end" || justify == "center" || justify == "spaceAround" || justify == "spaceEvenly" {
                Spacer(minLength: 0)
            }

            ForEach(Array(renderedChildren.enumerated()), id: \.element.id) { index, childNode in
                ComponentNodeView(node: childNode)
                    .frame(maxWidth: shouldStretch ? .infinity : nil, alignment: childAlignment)
                    .padding(.top, extraTopSpacing(for: childNode, at: index))

                if isDistributed, index < renderedChildren.count - 1 {
                    Spacer(minLength: 0)
                }
            }

            if justify == "center" || justify == "spaceAround" || justify == "spaceEvenly" {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: shouldStretch ? .infinity : nil, alignment: frameAlignment)
        .a2uiAccessibilityElement(for: node, children: .contain)
    }

    /// 按钮或按钮行位于非首行时，与上方表单/正文区拉开至 12pt 清晰呼吸间隔
    private func extraTopSpacing(for child: Node, at index: Int) -> CGFloat {
        guard index > 0, !isDistributed, isActionRow(child) else { return 0 }
        return A2UIMetrics.actionRowExtraTopSpacing
    }

    /// 操作区：单个按钮，或只含按钮的一行
    private func isActionRow(_ child: Node) -> Bool {
        if child.type == "Button" { return true }
        guard child.type == "Row" else { return false }
        let rowChildren = child.renderedChildren(for: "children", in: catalogs, defaultCatalogID: defaultCatalogID)
        return !rowChildren.isEmpty && rowChildren.allSatisfy { $0.type == "Button" }
    }

    private var horizontalAlignment: HorizontalAlignment {
        switch align {
        case "start", "stretch": return .leading
        case "end": return .trailing
        case "center": return .center
        default: return .leading
        }
    }

    private var frameAlignment: Alignment {
        switch align {
        case "start", "stretch": return .leading
        case "end": return .trailing
        case "center": return .center
        default: return .leading
        }
    }

    private var childAlignment: Alignment {
        switch align {
        case "start", "stretch": return .leading
        case "end": return .trailing
        case "center": return .center
        default: return .leading
        }
    }
}

// MARK: - 定制 Divider：极淡细分割线

private struct LuluA2UIDivider: View {
    let node: Node

    private var axis: String {
        node.string(for: "axis") ?? "horizontal"
    }

    var body: some View {
        if axis == "vertical" {
            Rectangle()
                .fill(A2UIMetrics.headerDividerColor)
                .frame(width: 1)
        } else {
            Rectangle()
                .fill(A2UIMetrics.headerDividerColor)
                .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                .padding(.vertical, DS.Spacing.xxs)
        }
    }
}


/// 标记 Column 子项是否为操作区（按钮 / 按钮行）
private struct IsActionRow: LayoutValueKey {
    static let defaultValue = false
}

/// 卡片 Column 的竖排布局：不限宽测量时报自然宽度（不撑大内联卡片），定宽后有操作区则撑满；
/// 操作区贴右边缘，其余按 Column 对齐方式摆放；通过 `Layout.Cache` 复用子项尺寸避免嵌套布局乘法放大。
private struct ActionTrailingColumnLayout: Layout {
    let alignment: HorizontalAlignment
    let spacing: CGFloat

    struct Cache {
        var measuredWidth: CGFloat?
        var hasCachedMeasure = false
        var sizes: [CGSize] = []
        var totalSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.hasCachedMeasure = false
        cache.sizes.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if cache.hasCachedMeasure, cache.measuredWidth == proposal.width, cache.sizes.count == subviews.count {
            return cache.totalSize
        }
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        let height = sizes.map(\.height).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0))
        let natural = sizes.map(\.width).max() ?? 0
        // 有操作区时撑满给定宽度，按钮才能贴到卡片右边缘；不限宽测量时仍报自然宽度
        let hasAction = subviews.contains { $0[IsActionRow.self] }
        let resolvedWidth = (hasAction && proposal.width?.isFinite == true) ? max(proposal.width!, natural) : natural
        let total = CGSize(width: resolvedWidth, height: height)
        cache = Cache(measuredWidth: proposal.width, hasCachedMeasure: true, sizes: sizes, totalSize: total)
        return total
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let canReuseCache = cache.hasCachedMeasure
            && cache.sizes.count == subviews.count
            && cache.measuredWidth.map { abs($0 - bounds.width) <= 0.5 } == true
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = canReuseCache ? cache.sizes[index] : subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let x: CGFloat
            if subview[IsActionRow.self] || alignment == .trailing {
                x = bounds.maxX - size.width
            } else if alignment == .center {
                x = bounds.midX - size.width / 2
            } else {
                x = bounds.minX
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
            y += size.height + spacing
        }
    }
}
