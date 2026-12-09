import LuluBotCore
import SwiftUI

/// 用户已发送消息气泡（与输入框 1:1 对齐的纯 SwiftUI 内联微胶囊：悬停提示详情，点按交由系统 Quick Look / 浏览器打开）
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
    /// 展开/收起按钮与内容区的顶部间距
    private static let collapseToggleTopSpacing: CGFloat = DS.Spacing.sm
    /// Mac 悬停操作栏距气泡底缘的对齐内边距（使单行 36pt 气泡时垂直居中，多行贴近底行）
    private static let hoverActionBottomInset: CGFloat = (DS.Control.capsuleHeight - DS.Control.replyActionSize) / 2
    /// Mac 悬停操作栏固定槽位宽度（与气泡左间距相加严格等于 `DS.Bubble.userLeadingInset`）
    private static let hoverActionSlotWidth: CGFloat = DS.Bubble.userLeadingInset - DS.Spacing.xs

    @State private var measuredContentHeight: CGFloat?
    #if os(macOS)
    @State private var bubbleAnchor = WindowAnchorProbe.Box()
    @State private var isHoveringRow = false
    #else
    @State private var presentedDetailToken: InlineToken?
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
                SentMessageContentView(
                    segments: displaySegments,
                    chatFontSize: chatFontSize,
                    reachableFilePaths: reachableFilePaths,
                    attributedTexts: attributedTexts,
                    onJumpToQuote: onJumpToQuote,
                    onInspectToken: inspectToken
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
                                .init(color: BrandTheme.userBubbleFill.opacity(0.75), location: 0.55),
                                .init(color: BrandTheme.userBubbleFill, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Self.collapseFadeHeight)
                        .allowsHitTesting(false)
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
            #if os(macOS)
            .background(WindowAnchorProbe(box: bubbleAnchor))
            #else
            .popover(item: $presentedDetailToken, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) { token in
                if let text = token.previewableDetailText {
                    InlineTokenDetailView(token: token, text: text)
                        .presentationCompactAdaptation(.popover)
                }
            }
            #endif
            .overlay(alignment: .topLeading) {
                if let imSource {
                    IMChannelStickerBadge(kind: imSource.channelKind)
                        .offset(x: -5, y: -5)
                        .help(L("来自\(imSource.channelKind.displayName)", "via \(imSource.channelKind.displayName)"))
                        .accessibilityLabel(L("来自\(imSource.channelKind.displayName)", "via \(imSource.channelKind.displayName)"))
                }
            }
            .padding(.top, imSource == nil ? 0 : 5)
            .help(date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale)))
            .userBubbleContextMenu(text: resolved.plainText, onQuote: onQuote)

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

    /// 弹出文本型标签原文浮层（与用户消息气泡右对齐）
    private func inspectToken(_ token: InlineToken, text: String) {
        #if os(macOS)
        guard let anchorView = bubbleAnchor.view, let window = anchorView.window else { return }
        let windowRect = anchorView.convert(anchorView.bounds, to: nil)
        let screenRect = window.convertToScreen(windowRect)
        InlineTokenDetailPresenter.shared.toggle(
            token: token,
            text: text,
            anchorScreenRect: screenRect,
            in: window,
            alignment: .trailing,
            preferredEdge: .below
        )
        #else
        presentedDetailToken = token
        #endif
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
        Button(action: action) {
            HStack(spacing: DS.Spacing.xs) {
                Text(isExpanded ? L("收起", "Show less") : L("展开", "Show more"))
                    .font(.subheadline.weight(.medium))
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(BrandTheme.onAccent.opacity(isHovering ? 1 : Self.restingForegroundOpacity))
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, Self.verticalPadding)
            .background(
                BrandTheme.onAccent.opacity(isHovering ? Self.hoverBackgroundOpacity : 0),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.leading, -Self.horizontalPadding)
        .onHover { hovering in
            withAnimation(DS.Motion.hover) { isHovering = hovering }
        }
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

/// 纯 SwiftUI 段落渲染：按显式换行拆行，行内由 `FlowLayout` 混排微胶囊与正文，零 AppKit 层级穿透
private struct SentMessageContentView: View {
    let segments: [MessageSegment]
    let chatFontSize: ChatFontSize
    let reachableFilePaths: Set<String>?
    let attributedTexts: [String: AttributedString]
    let onJumpToQuote: (TranscriptJumpTarget) -> Void
    let onInspectToken: (InlineToken, String) -> Void

    private enum LineItem: Identifiable {
        case text(id: String, value: String)
        case token(InlineToken)

        var id: String {
            switch self {
            case .text(let id, _): return id
            case .token(let t): return "tok-\(t.id)"
            }
        }
    }

    private var lines: [[LineItem]] {
        var result: [[LineItem]] = [[]]
        var textCounter = 0

        func appendText(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            result[result.count - 1].append(.text(id: "txt-\(textCounter)", value: trimmed))
            textCounter += 1
        }

        for segment in segments {
            switch segment {
            case .token(let token):
                result[result.count - 1].append(.token(token))
            case .text(let s):
                let parts = s.split(separator: "\n", omittingEmptySubsequences: false)
                for (idx, part) in parts.enumerated() {
                    if idx > 0 { result.append([]) }
                    appendText(String(part))
                }
            }
        }
        return result.filter { !$0.isEmpty }
    }

    /// 优先使用后台预编译的带链接 AttributedString（品牌色底上白色 + 下划线），未命中缓存时回退纯文本
    @ViewBuilder
    private func textSegmentView(_ value: String) -> some View {
        Group {
            if let attributed = attributedTexts[value] {
                Text(attributed)
                    .tint(BrandTheme.onAccent)
            } else {
                Text(value)
            }
        }
        .font(.system(size: chatFontSize.bodyPointSize))
        .foregroundStyle(BrandTheme.onAccent)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
        .chatTextSelection()
    }

    var body: some View {
        let parsedLines = lines
        if segments.inlineTokens.isEmpty {
            textSegmentView(segments.plainText)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                ForEach(Array(parsedLines.enumerated()), id: \.offset) { _, items in
                    if items.count == 1, case .text(_, let value) = items[0] {
                        textSegmentView(value)
                    } else {
                        FlowLayout(horizontalSpacing: DS.Spacing.sm, verticalSpacing: DS.Spacing.xs) {
                            ForEach(items) { item in
                                switch item {
                                case .token(let token):
                                    SentInlinePillView(
                                        token: token,
                                        reachableFilePaths: reachableFilePaths,
                                        onJumpToQuote: onJumpToQuote,
                                        onInspectToken: onInspectToken
                                    )
                                case .text(_, let value):
                                    textSegmentView(value)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// 已发送气泡内的单个原子微胶囊：与输入框 1:1 视觉一致；点按经环境 `openURL` 打开（各端在那里决定 Quick Look、下载或交给浏览器）
private struct SentInlinePillView: View {
    let token: InlineToken
    let reachableFilePaths: Set<String>?
    let onJumpToQuote: (TranscriptJumpTarget) -> Void
    let onInspectToken: (InlineToken, String) -> Void

    @State private var isHoveringPill = false
    @Environment(\.openURL) private var openURL
    @Environment(\.fileLocationActions) private var fileLocationActions

    /// 气泡是实心品牌色，微胶囊统一用白色前景，不再按类型着色
    private var tint: Color { BrandTheme.onAccent }

    private var rawURL: URL? {
        token.openURL
    }

    /// `.quote` 胶囊指向的原消息跳转目标
    private var quoteTarget: TranscriptJumpTarget? {
        token.quoteJumpTarget
    }

    /// 文本型胶囊（`.selection` / `.quote`）携带的可查看原文
    private var previewableText: String? {
        token.previewableDetailText
    }

    private var isInteractive: Bool {
        rawURL != nil || quoteTarget != nil || previewableText != nil
    }

    /// 渲染期只读预探测集合或内存缓存，绝不在 body 中调用 FileManager.fileExists
    private var isReachableURL: Bool {
        guard let url = rawURL else { return false }
        if token.kind == .url { return true }
        if let reachableFilePaths { return reachableFilePaths.contains(url.path) }
        return MediaMetadataCache.shared.cachedReachablePaths(from: [url.path]).reachable.contains(url.path)
    }

    var body: some View {
        Group {
            if let url = rawURL {
                Button {
                    openURL(url)
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .linkPointer()
            } else if let target = quoteTarget {
                Button {
                    onJumpToQuote(target)
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .linkPointer()
            } else if let text = previewableText {
                Button {
                    onInspectToken(token, text)
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .linkPointer()
            } else {
                pillBody
            }
        }
        .onHover { isHoveringPill = $0 }
        .help(rawURL != nil && !isReachableURL ? L("原文件已移动或删除", "Original file was moved or deleted") : (token.detail ?? token.title))
        .contextMenu {
            if let text = previewableText {
                Button(L("查看原文", "View Full Text"), systemImage: "text.quote") {
                    onInspectToken(token, text)
                }
                Button(L("拷贝原文", "Copy Text"), systemImage: "doc.on.doc") {
                    copyToPasteboard(text)
                }
            }
            if let url = rawURL {
                if url.isFileURL, isReachableURL {
                    Button(L("快速查看", "Quick Look"), systemImage: "eye") { openURL(url) }
                    if let fileLocationActions {
                        Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") {
                            fileLocationActions.open(url)
                        }
                        Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                            fileLocationActions.reveal(url)
                        }
                    }
                } else if !url.isFileURL {
                    Button(L("在浏览器中打开", "Open in Browser"), systemImage: "safari") { openURL(url) }
                }
                Button(L("拷贝路径", "Copy Path"), systemImage: "doc.on.doc") {
                    copyToPasteboard(url.isFileURL ? url.path : url.absoluteString)
                }
            }
        }
    }

    private var pillBody: some View {
        HStack(spacing: DS.Control.composerInlinePillIconGap) {
            Image(systemName: token.symbol)
                .font(.system(size: DS.Control.inlinePillIconSize, weight: .semibold))
            Text(token.title)
                .font(.system(size: DS.Control.inlinePillFontSize, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: DS.Control.inlinePillMaxWidth)
        .padding(.horizontal, DS.Control.inlinePillHorizontalPadding)
        .padding(.vertical, DS.Control.inlinePillVerticalPadding)
        .frame(minHeight: DS.Control.inlinePillVisualHeight)
        .background(tint.opacity(isHoveringPill && isInteractive ? 0.22 : 0.15), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(0.32), lineWidth: DS.Stroke.hairline)
        }
        .frame(minHeight: DS.Control.inlinePillMinHeight)
        .contentShape(Capsule())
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

    /// 用户气泡右键 / 长按菜单（Mac 与 iOS 共用）：支持拷贝与引用
    @ViewBuilder
    func userBubbleContextMenu(text: String, onQuote: ((String) -> Void)?) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            contextMenu {
                Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(text) }
                if let onQuote {
                    Button(L("引用", "Quote"), systemImage: InlineToken.quoteSymbol) { onQuote(trimmed) }
                }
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

    @State private var copied = false
    /// 拷贝成功打勾反馈的保持时长
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    /// 单个操作图标按钮尺寸（与 `ReplyActionBar` 一致）
    private static let iconBoxSize = DS.Control.replyActionSize

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(spacing: 0) {
                Button {
                    copyToPasteboard(text)
                    copied = true
                    Task {
                        try? await Task.sleep(for: Self.copiedFeedbackDuration)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(copied ? .semibold : .regular))
                        .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                        .contentShape(Circle())
                }
                .hoverIconButton()
                .help(copied ? L("已拷贝", "Copied") : L("拷贝", "Copy"))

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
