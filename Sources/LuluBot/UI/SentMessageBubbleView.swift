import AppKit
import LuluBotCore
import SwiftUI

/// 用户已发送消息气泡（与输入框 1:1 对齐的纯 SwiftUI 内联微胶囊：悬停提示详情，点按交由系统 Quick Look / 浏览器打开）
struct UserMessageView: View, Equatable {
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
    var onMissingFile: (String) -> Void = { _ in }
    var onJumpToQuote: (String) -> Void = { _ in }

    /// 气泡圆角（与输入框胶囊同曲率）
    static let bubbleRadius: CGFloat = DS.Radius.bubble
    /// 气泡左侧最小留白，保证用户消息靠右对齐
    private static let leadingInset: CGFloat = 80
    /// 气泡内容水平内边距
    private static let horizontalPadding: CGFloat = 13
    /// 气泡内容垂直内边距
    private static let verticalPadding: CGFloat = 9
    /// 折叠态底部柔和渐隐遮罩高度
    private static let collapseFadeHeight: CGFloat = 44
    /// 展开/收起按钮与内容区的顶部间距
    private static let collapseToggleTopSpacing: CGFloat = DS.Spacing.sm

    @State private var measuredContentHeight: CGFloat?

    nonisolated static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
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

    var body: some View {
        let resolved = effectiveSegments
        if resolved.hasContent {
            let collapsePlan = UserMessageCollapse.makePlan(for: resolved)
            let isCollapsible = UserMessageCollapse.shouldCollapse(
                measuredHeight: measuredContentHeight,
                isTruncatedForPreview: collapsePlan.isTruncatedForPreview
            )
            let isCollapsed = isCollapsible && !isExpanded
            let displaySegments = isCollapsed ? collapsePlan.collapsedSegments : resolved

            VStack(alignment: .leading, spacing: 0) {
                SentMessageContentView(
                    segments: displaySegments,
                    chatFontSize: chatFontSize,
                    reachableFilePaths: reachableFilePaths,
                    attributedTexts: attributedTexts,
                    onMissingFile: onMissingFile,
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
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, Self.verticalPadding)
            .background(
                BrandTheme.userBubbleFill,
                in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
            )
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
            .contextMenu {
                // 无论当前是否处于折叠/预览截断态，拷贝始终输出完整原文
                Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(resolved.plainText) }
            }
            .padding(.leading, Self.leadingInset)
            .frame(maxWidth: .infinity, alignment: .trailing)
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
    let onMissingFile: (String) -> Void
    let onJumpToQuote: (String) -> Void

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
        .textSelection(.enabled)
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
                        FlowLayout(horizontalSpacing: 5, verticalSpacing: DS.Spacing.sm) {
                            ForEach(items) { item in
                                switch item {
                                case .token(let token):
                                    SentInlinePillView(
                                        token: token,
                                        reachableFilePaths: reachableFilePaths,
                                        onMissingFile: onMissingFile,
                                        onJumpToQuote: onJumpToQuote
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

/// 已发送气泡内的单个原子微胶囊：与输入框 1:1 视觉一致；点击附件调用 macOS 官方 Quick Look（QLPreviewPanel），链接交由默认浏览器打开
private struct SentInlinePillView: View {
    let token: InlineToken
    let reachableFilePaths: Set<String>?
    let onMissingFile: (String) -> Void
    let onJumpToQuote: (String) -> Void

    @State private var isHoveringPill = false

    /// 气泡是实心品牌色，微胶囊统一用白色前景，不再按类型着色
    private var tint: Color { BrandTheme.onAccent }

    private var rawURL: URL? {
        token.openURL
    }

    /// `.quote` 胶囊指向的原回复任务 ID
    private var quoteTaskId: String? {
        guard token.kind == .quote, let taskId = token.sourceTaskId, !taskId.isEmpty else {
            return nil
        }
        return taskId
    }

    private var isInteractive: Bool {
        rawURL != nil || quoteTaskId != nil
    }

    /// 渲染期只读预探测集合或内存缓存，绝不在 body 中调用 FileManager.fileExists
    private var isReachableURL: Bool {
        guard let url = rawURL else { return false }
        if token.kind == .url { return true }
        if let reachableFilePaths { return reachableFilePaths.contains(url.path) }
        return MediaAssetCache.shared.cachedReachablePaths(from: [url.path]).reachable.contains(url.path)
    }

    var body: some View {
        Group {
            if let url = rawURL {
                Button {
                    // 点击交互时才实时核验一次磁盘存在性
                    let existsNow = token.kind == .url || FileManager.default.fileExists(atPath: url.path)
                    if existsNow {
                        QuickLookPresenter.shared.preview(url: url)
                    } else {
                        MediaAssetCache.shared.storeReachability(false, forPath: url.path)
                        onMissingFile(token.title)
                    }
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
            } else if let taskId = quoteTaskId {
                Button {
                    onJumpToQuote(taskId)
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
            } else {
                pillBody
            }
        }
        .onHover { isHoveringPill = $0 }
        .help(rawURL != nil && !isReachableURL ? L("原文件已移动或删除", "Original file was moved or deleted") : (token.detail ?? token.title))
        .contextMenu {
            if let url = rawURL {
                if url.isFileURL, isReachableURL {
                    Button(L("快速查看", "Quick Look"), systemImage: "eye") {
                        QuickLookPresenter.shared.preview(url: url)
                    }
                    Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") {
                        NSWorkspace.shared.open(url)
                    }
                    Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } else if !url.isFileURL {
                    Button(L("在浏览器中打开", "Open in Browser"), systemImage: "safari") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button(L("拷贝路径", "Copy Path"), systemImage: "doc.on.doc") {
                    copyToPasteboard(url.isFileURL ? url.path : url.absoluteString)
                }
            }
        }
    }

    private var pillBody: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: token.symbol)
                .font(.caption2.weight(.semibold))
            Text(token.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: 216)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(isHoveringPill && isInteractive ? 0.22 : 0.15), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(0.32), lineWidth: DS.Stroke.hairline)
        }
        .contentShape(Capsule())
    }
}
