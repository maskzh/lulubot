import LuluBotCore
import SwiftUI

/// 用户已发送消息气泡：正文由原生 `NativeInlineText` 排版，内联胶囊与文字同排（与输入框共用度量与绘制），
/// 点按 / 悬停 / 菜单按 `InlinePillActions` 执行
public struct UserMessageView: View, Equatable {
    let prompt: String
    let segments: [MessageSegment]?
    let date: Date
    var imSource: IMMessageSource? = nil
    var language: ResolvedLanguage = L10n.resolved
    var chatFontSize: ChatFontSize = .medium
    /// 后台预探测的本地文件可达性集合（nil 时回退内存缓存，body 热路径零 fileExists）
    var reachableFilePaths: Set<String>? = nil
    /// 后台预编译的用户消息文本段实体标注缓存（原文 -> 带链接样式的 AttributedString）
    var attributedTexts: [String: AttributedString] = [:]
    /// 长消息是否处于展开态
    var isExpanded: Bool = false
    var onToggleExpanded: () -> Void = {}
    var onJumpToQuote: (TranscriptJumpTarget) -> Void = { _ in }
    var onQuote: ((String) -> Void)? = nil

    public init(
        prompt: String,
        segments: [MessageSegment]?,
        date: Date,
        imSource: IMMessageSource? = nil,
        language: ResolvedLanguage = L10n.resolved,
        chatFontSize: ChatFontSize = .medium,
        reachableFilePaths: Set<String>? = nil,
        attributedTexts: [String: AttributedString] = [:],
        isExpanded: Bool = false,
        onToggleExpanded: @escaping () -> Void = {},
        onJumpToQuote: @escaping (TranscriptJumpTarget) -> Void = { _ in },
        onQuote: ((String) -> Void)? = nil
    ) {
        self.prompt = prompt
        self.segments = segments
        self.date = date
        self.imSource = imSource
        self.language = language
        self.chatFontSize = chatFontSize
        self.reachableFilePaths = reachableFilePaths
        self.attributedTexts = attributedTexts
        self.isExpanded = isExpanded
        self.onToggleExpanded = onToggleExpanded
        self.onJumpToQuote = onJumpToQuote
        self.onQuote = onQuote
    }

    #if os(macOS)
    /// 供布局测试直接以指定悬停态初始化，验证悬停操作栏几何位置
    init(
        prompt: String,
        segments: [MessageSegment]?,
        date: Date,
        isInitiallyHovering: Bool,
        onQuote: ((String) -> Void)? = nil
    ) {
        self.init(prompt: prompt, segments: segments, date: date, onQuote: onQuote)
        _isHoveringRow = State(initialValue: isInitiallyHovering)
    }
    #endif

    /// 气泡圆角（与输入框胶囊同曲率）
    static let bubbleRadius: CGFloat = DS.Radius.bubble
    /// 折叠态底部柔和渐隐遮罩高度
    private static let collapseFadeHeight: CGFloat = 44
    /// 折叠渐隐遮罩中段（55% 处）的气泡底色不透明度
    private static let collapseFadeMidOpacity: Double = 0.75
    /// IM 来源角标相对气泡左上角的外移量（气泡同时下移同样距离，角标不越出行顶）
    private static let imBadgeOffset: CGFloat = DS.Spacing.xs
    /// 展开/收起按钮与内容区的顶部间距
    private static let collapseToggleTopSpacing: CGFloat = DS.Spacing.sm
    /// Mac 悬停操作栏距气泡底缘的对齐内边距（使单行 36pt 气泡时垂直居中，多行贴近底行）
    private static let hoverActionBottomInset: CGFloat = (DS.Control.capsuleHeight - DS.Control.replyActionSize) / 2
    /// Mac 悬停操作栏固定槽位宽度（与气泡左间距相加严格等于 `DS.Bubble.userLeadingInset`）
    private static let hoverActionSlotWidth: CGFloat = DS.Bubble.userLeadingInset - DS.Spacing.xs

    @State private var measuredContentHeight: CGFloat?
    /// 气泡菜单「选择文本」的请求序号（iOS 递增一次就全选一次正文）
    @State private var selectAllRevision = 0
    #if os(macOS)
    @State private var isHoveringRow = false
    #endif

    nonisolated public static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
        lhs.prompt == rhs.prompt
            && lhs.segments == rhs.segments
            && lhs.date == rhs.date
            && lhs.imSource == rhs.imSource
            && lhs.language == rhs.language
            && lhs.chatFontSize == rhs.chatFontSize
            && lhs.reachableFilePaths == rhs.reachableFilePaths
            && lhs.attributedTexts == rhs.attributedTexts
            && lhs.isExpanded == rhs.isExpanded
    }

    private var effectiveSegments: [MessageSegment] {
        if let segments, segments.hasContent { return segments }
        return prompt.isEmpty ? [] : [.text(prompt)]
    }

    public var body: some View {
        let resolved = effectiveSegments
        if resolved.hasContent {
            let collapsePlan = UserMessageCollapse.makePlan(for: resolved)
            let isCollapsible = UserMessageCollapse.shouldCollapse(
                measuredHeight: measuredContentHeight,
                isTruncatedForPreview: collapsePlan.isTruncatedForPreview
            )
            let isCollapsed = isCollapsible && !isExpanded
            let displaySegments = isCollapsed ? collapsePlan.collapsedSegments : resolved

            let bubble = VStack(alignment: .leading, spacing: 0) {
                NativeInlineText(
                    segments: displaySegments,
                    chatFontSize: chatFontSize,
                    attributedTexts: attributedTexts,
                    reachableFilePaths: reachableFilePaths,
                    selectAllRevision: selectAllRevision,
                    onJumpToQuote: onJumpToQuote
                )
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    guard !collapsePlan.isTruncatedForPreview else { return }
                    if measuredContentHeight != height {
                        measuredContentHeight = height
                    }
                }
                .frame(maxHeight: isCollapsed ? UserMessageCollapse.defaultMaxHeight : nil, alignment: .top)
                .clipped()
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    if isCollapsed {
                        LinearGradient(
                            stops: [
                                .init(color: BrandTheme.userBubbleFill.opacity(0), location: 0),
                                .init(color: BrandTheme.userBubbleFill.opacity(Self.collapseFadeMidOpacity), location: 0.55),
                                .init(color: BrandTheme.userBubbleFill, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Self.collapseFadeHeight)
                        .allowsHitTesting(false)
                        .transition(.identity)
                    }
                }

                if isCollapsible {
                    UserMessageCollapseToggleButton(
                        isExpanded: isExpanded,
                        action: onToggleExpanded
                    )
                    .padding(.top, Self.collapseToggleTopSpacing)
                }
            }
            .userBubbleSurface()
            .overlay(alignment: .topLeading) {
                if let imSource {
                    IMChannelStickerBadge(kind: imSource.channelKind)
                        .offset(x: -Self.imBadgeOffset, y: -Self.imBadgeOffset)
                        .help(L("来自\(imSource.channelKind.displayName)", "via \(imSource.channelKind.displayName)"))
                        .accessibilityLabel(L("来自\(imSource.channelKind.displayName)", "via \(imSource.channelKind.displayName)"))
                }
            }
            .padding(.top, imSource == nil ? 0 : Self.imBadgeOffset)
            .help(TranscriptTimestamp.contextMenuTitle(date))
            .userBubbleContextMenu(text: resolved.plainText, date: date, onQuote: onQuote, onSelectText: { selectAllRevision += 1 })

            #if os(macOS)
            HStack(alignment: .bottom, spacing: DS.Spacing.xs) {
                ZStack(alignment: .bottomTrailing) {
                    if isHoveringRow {
                        UserMessageHoverActionBar(
                            text: resolved.plainText,
                            onQuote: onQuote
                        )
                        .fixedSize()
                        .padding(.bottom, Self.hoverActionBottomInset)
                        .transition(.opacity)
                    }
                }
                .frame(width: Self.hoverActionSlotWidth, alignment: .bottomTrailing)
                .animation(DS.Motion.hover, value: isHoveringRow)

                bubble
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
            .onHover { isHoveringRow = $0 }
            #else
            bubble
                .padding(.leading, DS.Bubble.userLeadingInset)
                .frame(maxWidth: .infinity, alignment: .trailing)
            #endif
        }
    }
}

/// 焦糖色用户气泡底部的「展开 / 收起」按钮（白色高对比前景，悬停提亮并叠加轻白胶囊底）
private struct UserMessageCollapseToggleButton: View {
    let isExpanded: Bool
    let action: () -> Void

    /// 静止态前景不透明度
    private static let restingForegroundOpacity: Double = 0.88
    /// 悬停态白色胶囊底不透明度
    private static let hoverBackgroundOpacity: Double = 0.14
    /// 胶囊水平内边距（负向抵消左边距以与正文左缘对齐）
    private static let horizontalPadding: CGFloat = DS.Spacing.md
    /// 胶囊垂直内边距
    private static let verticalPadding: CGFloat = DS.Spacing.xxs

    @State private var isHovering = false

    var body: some View {
        Button {
            isHovering = false
            action()
        } label: {
            HStack(spacing: DS.Spacing.xs) {
                Text(isExpanded ? L("收起", "Show less") : L("展开", "Show more"))
                    .font(.subheadline.weight(.medium))
                    .contentTransition(.identity)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .contentTransition(.identity)
            }
            .fixedSize()
            .foregroundStyle(BrandTheme.onAccent.opacity(isHovering ? 1 : Self.restingForegroundOpacity))
            // 禁止外层行高动画或悬停事务把「展开 / 收起」文字与箭头带入淡入淡出交叉过渡
            .transaction { $0.animation = nil }
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, Self.verticalPadding)
            .background {
                Capsule()
                    .fill(BrandTheme.onAccent.opacity(isHovering ? Self.hoverBackgroundOpacity : 0))
                    .animation(DS.Motion.hover, value: isHovering)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(NoFadeToggleButtonStyle())
        .padding(.leading, -Self.horizontalPadding)
        .onHover { isHovering = $0 }
    }
}

/// 展开 / 收起专用按钮样式：规避 `.plain` 按下变暗、松手淡入导致的文字闪烁
private struct NoFadeToggleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// 贴在用户消息气泡左上角的 IM 来源小贴纸（柔白模切底 + 双层投影，适配明暗主题）
private struct IMChannelStickerBadge: View {
    let kind: IMChannelKind
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        IMChannelBrandIcon(kind: kind, size: 12)
            .offset(x: 0.5, y: 0.5)
            .frame(width: 19, height: 19)
            .background(isDark ? Color(white: 0.92) : .white, in: Circle())
            .overlay(
                Circle().strokeBorder(Color.black.opacity(isDark ? 0.28 : 0.08), lineWidth: DS.Stroke.thin)
            )
            .shadow(color: .black.opacity(isDark ? 0.35 : 0.14), radius: 1, y: 0.5)
            .shadow(color: .black.opacity(isDark ? 0.25 : 0.10), radius: 3, y: 1.5)
    }
}

/// 文件的「在默认应用中打开 / 在访达中显示」：只有 Mac 注入，iOS 不提供；
/// 遵守 `Equatable`（按稳定身份令牌判等），避免外层重绘时击穿对话流子视图的 `.equatable()` 隔离。
public struct FileLocationActions: Equatable, Sendable {
    private final class Identity: Sendable {}

    private let identity = Identity()
    public let open: @MainActor @Sendable (URL) -> Void
    public let reveal: @MainActor @Sendable (URL) -> Void

    public init(open: @escaping @MainActor @Sendable (URL) -> Void, reveal: @escaping @MainActor @Sendable (URL) -> Void) {
        self.open = open
        self.reveal = reveal
    }

    public static func == (lhs: FileLocationActions, rhs: FileLocationActions) -> Bool {
        lhs.identity === rhs.identity
    }
}

extension EnvironmentValues {
    @Entry public var fileLocationActions: FileLocationActions?
}

extension View {
    /// 可点元素的指针样式（仅 Mac 有指针）
    @ViewBuilder
    func linkPointer() -> some View {
        #if os(macOS)
        pointerStyle(.link)
        #else
        self
        #endif
    }

    /// 用户气泡右键 / 长按菜单（Mac 与 iOS 共用）：支持拷贝与引用；iOS 长按留给菜单，划词经「选择文本」进入
    @ViewBuilder
    func userBubbleContextMenu(text: String, date: Date, onQuote: ((String) -> Void)?, onSelectText: (() -> Void)? = nil) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            nativeContextActions(cornerRadius: DS.Radius.bubble) {
                var elements: [MenuElement] = [
                    .action(title: L("拷贝", "Copy"), icon: .systemImage("doc.on.doc")) { copyToPasteboard(text) }
                ]
                if let onQuote {
                    elements.append(.action(title: L("引用", "Quote"), icon: .systemImage(InlineToken.quoteSymbol)) {
                        onQuote(trimmed)
                    })
                }
                #if os(iOS)
                if let onSelectText {
                    elements.append(.action(title: L("选择文本", "Select Text"), icon: .systemImage("text.cursor")) {
                        onSelectText()
                    })
                }
                return MenuModel(title: TranscriptTimestamp.contextMenuTitle(date), elements: elements)
                #else
                return MenuModel(elements: elements)
                #endif
            }
        } else {
            self
        }
    }
}

#if os(macOS)
/// macOS 用户消息气泡左侧悬停操作栏（拷贝 / 引用，与 `ReplyActionBar` 同源设计，总宽严格落在 `DS.Bubble.userLeadingInset` 内）
private struct UserMessageHoverActionBar: View {
    let text: String
    let onQuote: ((String) -> Void)?

    /// 单个操作图标按钮尺寸（与 `ReplyActionBar` 一致）
    private static let iconBoxSize = DS.Control.replyActionSize

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(spacing: 0) {
                CopyIconButton(text: text, size: Self.iconBoxSize)

                if let onQuote {
                    Button { onQuote(trimmed) } label: {
                        Image(systemName: InlineToken.quoteSymbol)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                            .contentShape(Circle())
                    }
                    .hoverIconButton()
                    .accessibilityLabel(L("引用", "Quote"))
                    .help(L("引用", "Quote"))
                }
            }
            .buttonStyle(.plain)
        }
    }
}
#endif

/// 外部 IM 渠道品牌图标（矢量 Assets）
public struct IMChannelBrandIcon: View {
    let kind: IMChannelKind
    var size: CGFloat = 14

    public init(kind: IMChannelKind, size: CGFloat = 14) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        switch kind {
        case .feishu:
            Image("IMFeishu")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
        }
    }
}
