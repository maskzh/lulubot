import AppKit
import AgentBotCore
import SwiftUI

/// 高性能对话记录：
/// - 分窗渲染（默认最近 20 轮，顶部按需加载更早消息），兼顾 0px 锚点零抖动与长对话帧率
/// - 已完成历史轮次通过 `CompletedTurnView` 完全脱离 `AppState` 依赖并实现 `Equatable`，打字/思考时零重排
/// - 用户气泡内联渲染原子化 `@` 胶囊（原生 `TextRenderer` GPU 绘制），支持点击打开原文件或预览详情
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot

    /// 对话内容的最大阅读宽度
    static let readableWidth: CGFloat = 720
    /// 首次渲染默认展示的最近对话轮数（超出部分通过顶部按钮按需展开）
    private static let initialVisibleTurnLimit = 20
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var visibleTurnLimit = initialVisibleTurnLimit
    @State private var isAwayFromBottom = false
    @State private var hasAppeared = false

    private var allTasks: [DispatchTask] { state.tasks(for: bot.id) }
    private var visibleTasks: [DispatchTask] {
        if allTasks.count <= visibleTurnLimit { return allTasks }
        return Array(allTasks.suffix(visibleTurnLimit))
    }
    private var hiddenCount: Int {
        max(0, allTasks.count - visibleTasks.count)
    }
    private var lastCompletedId: String? {
        visibleTasks.last { $0.status == .completed }?.id
    }

    var body: some View {
        let displayed = visibleTasks
        if displayed.isEmpty {
            emptyState
        } else {
            let latestDoneId = lastCompletedId
            let knownNames = state.knownMentionNames
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if hiddenCount > 0 {
                            Button {
                                visibleTurnLimit += Self.initialVisibleTurnLimit
                            } label: {
                                Label("加载更早的 \(hiddenCount) 条消息", systemImage: "clock.arrow.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(.fill.tertiary, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 14)
                        }

                        ForEach(displayed.indices, id: \.self) { index in
                            let task = displayed[index]
                            let previous = index > 0 ? displayed[index - 1] : nil
                            if previous.map({ task.createdAt.timeIntervalSince($0.createdAt) > ChatTimeFormat.separatorGap }) ?? true {
                                Text(ChatTimeFormat.separator(task.createdAt))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, previous == nil ? 4 : 8)
                                    .padding(.bottom, 12)
                            }
                            if task.status.isPending {
                                PendingTurnView(
                                    state: state,
                                    bot: bot,
                                    task: task,
                                    legacyContext: state.context(for: task),
                                    mentionNames: knownNames
                                )
                                .id(task.id)
                                .padding(.bottom, 20)
                            } else {
                                CompletedTurnView(
                                    task: task,
                                    legacyContext: state.context(for: task),
                                    mentionNames: knownNames,
                                    isLatest: task.id == latestDoneId,
                                    onRetry: { state.retryTask(task) }
                                )
                                .equatable()
                                .id(task.id)
                                .padding(.bottom, 20)
                            }
                        }

                        ForEach(state.pendingQuestions(for: bot)) { question in
                            QuestionCard(state: state, bot: bot, question: question)
                                .padding(.bottom, 20)
                        }
                        if !(displayed.last?.status.isPending ?? false), state.status(of: bot).state == .blocked {
                            BlockedPromptCard(state: state, bot: bot, prompt: state.status(of: bot).blocked)
                                .padding(.bottom, 20)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorId)
                    }
                    .frame(maxWidth: Self.readableWidth)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let overflow = geometry.contentSize.height - geometry.visibleRect.height
                    guard overflow > 1 else { return false }
                    return geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
                } action: { _, away in
                    guard hasAppeared, isAwayFromBottom != away else { return }
                    isAwayFromBottom = away
                }
                .onAppear {
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    DispatchQueue.main.async { hasAppeared = true }
                }
                .onChange(of: bot.id) { _, _ in
                    visibleTurnLimit = Self.initialVisibleTurnLimit
                    isAwayFromBottom = false
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                }
                .onChange(of: displayed.last?.id) { _, _ in
                    guard hasAppeared else { return }
                    withAnimation(.snappy(duration: 0.22)) {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    }
                }
                .onChange(of: displayed.last?.status) { _, _ in
                    guard hasAppeared, !isAwayFromBottom else { return }
                    withAnimation(.snappy(duration: 0.22)) {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottom) {
                    if isAwayFromBottom {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .padding(.bottom, 8)
                        .help("回到底部")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.snappy(duration: 0.2), value: isAwayFromBottom)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: 10) {
                BotAvatar(bot: bot, size: 56)
                Text(bot.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(bot.summary ?? "输入消息开始对话，按 @ 可调用工具与上下文")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 进行中的对话轮次（仅此轮次观察实时状态）
private struct PendingTurnView: View {
    @Bindable var state: AppState
    let bot: Bot
    let task: DispatchTask
    let legacyContext: ContextEnvelope?
    let mentionNames: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UserMessageView(
                prompt: task.userFacingPrompt,
                segments: task.segments,
                legacyContext: legacyContext,
                mentionNames: mentionNames,
                date: task.createdAt
            )
            .equatable()
            AssistantThinkingView(
                state: state,
                bot: bot,
                startedAt: task.createdAt
            )
        }
    }
}

/// 已完结的历史轮次（完全不持有 AppState，Equatable 隔离实现打字/状态刷新零重排）
private struct CompletedTurnView: View, Equatable {
    let task: DispatchTask
    let legacyContext: ContextEnvelope?
    let mentionNames: [String]
    let isLatest: Bool
    let onRetry: () -> Void

    nonisolated static func == (lhs: CompletedTurnView, rhs: CompletedTurnView) -> Bool {
        lhs.task == rhs.task
            && lhs.legacyContext == rhs.legacyContext
            && lhs.isLatest == rhs.isLatest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UserMessageView(
                prompt: task.userFacingPrompt,
                segments: task.segments,
                legacyContext: legacyContext,
                mentionNames: mentionNames,
                date: task.createdAt
            )
            .equatable()

            switch task.status {
            case .completed:
                CompletedReplyView(
                    text: task.resultSummary ?? "",
                    date: task.completedAt ?? task.createdAt,
                    isLatest: isLatest
                )
                .equatable()
            case .failed:
                ReplyNoticeView(
                    symbol: "exclamationmark.triangle.fill",
                    tint: .red,
                    message: task.errorMessage ?? "投递失败",
                    onRetry: onRetry
                )
            case .cancelled:
                ReplyNoticeView(
                    symbol: "stop.circle",
                    tint: .secondary,
                    message: "已停止等待，可在终端中继续查看。",
                    onRetry: onRetry
                )
            case .queued, .running:
                EmptyView()
            }
        }
    }
}

// MARK: - 用户消息（一体化内联微胶囊 + 点击打开/预览）

/// 标记已发送气泡内同一内联胶囊的连续文本/图标 run，供 GPU `TextRenderer` 按语义色绘制圆角胶囊
private struct SentInlinePillAttribute: TextAttribute {
    let tokenId: String
    let kind: InlineToken.Kind
}

private extension InlineToken.Kind {
    var pillColor: Color {
        switch self {
        case .screenshot, .shortcuts: return .indigo
        case .image, .file, .url, .reminders: return .blue
        case .video: return .pink
        case .audio, .selection, .notes: return .orange
        case .calendar: return .red
        case .memory: return .purple
        case .tool, .skill, .bot: return BrandTheme.accent
        }
    }
}

/// 原生 SwiftUI GPU `TextRenderer`：为同一 `SentInlinePillAttribute` 分组绘制与输入框 1:1 一致的语义彩色微胶囊
private struct SentInlinePillTextRenderer: TextRenderer {
    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        for line in layout {
            let runs = Array(line)
            var index = 0
            while index < runs.count {
                if let attr = runs[index][SentInlinePillAttribute.self] {
                    var rect = runs[index].typographicBounds.rect
                    var end = index + 1
                    while end < runs.count, runs[end][SentInlinePillAttribute.self]?.tokenId == attr.tokenId {
                        rect = rect.union(runs[end].typographicBounds.rect)
                        end += 1
                    }
                    let pillRect = rect.insetBy(dx: -2.5, dy: -1.5)
                    let capsule = Capsule().path(in: pillRect)
                    let tint = attr.kind.pillColor
                    ctx.fill(capsule, with: .color(tint.opacity(0.16)))
                    ctx.stroke(capsule, with: .color(tint.opacity(0.34)), lineWidth: 0.75)
                    for j in index..<end {
                        ctx.draw(runs[j])
                    }
                    index = end
                } else {
                    ctx.draw(runs[index])
                    index += 1
                }
            }
        }
    }
}

private struct UserMessageView: View, Equatable {
    let prompt: String
    let segments: [MessageSegment]?
    let legacyContext: ContextEnvelope?
    let mentionNames: [String]
    let date: Date

    @State private var previewToken: InlineToken?

    static let bubbleRadius: CGFloat = 16
    private static let leadingInset: CGFloat = 80

    nonisolated static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
        lhs.prompt == rhs.prompt
            && lhs.segments == rhs.segments
            && lhs.legacyContext == rhs.legacyContext
            && lhs.date == rhs.date
    }

    private var tokenMap: [String: InlineToken] {
        guard let segments else { return [:] }
        return Dictionary(segments.inlineTokens.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func mediaItems(from segments: [MessageSegment]) -> [MediaReference] {
        segments.inlineTokens.compactMap { token in
            guard let ref = token.mediaReference,
                  FileManager.default.fileExists(atPath: ref.url.path) else {
                return nil
            }
            return ref
        }
    }

    private func bubbleSegments(from segments: [MessageSegment], renderedMediaIds: Set<String>) -> [MessageSegment] {
        guard !renderedMediaIds.isEmpty else { return segments }
        // 若媒体标签位于句中（前后都有非空正文），保留句中胶囊让语意连贯；若位于句首/句尾或单独发送，则仅保留上方富媒体卡片避免重复
        var trimmed = segments
        while let first = trimmed.first {
            switch first {
            case .token(let t) where renderedMediaIds.contains(t.id):
                trimmed.removeFirst()
            case .text(let s) where s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                trimmed.removeFirst()
            default:
                break
            }
            if trimmed.first == first { break }
        }
        while let last = trimmed.last {
            switch last {
            case .token(let t) where renderedMediaIds.contains(t.id):
                trimmed.removeLast()
            case .text(let s) where s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                trimmed.removeLast()
            default:
                break
            }
            if trimmed.last == last { break }
        }
        // 清理前导空白，避免气泡第一行出现多余空格
        if case .text(let leading) = trimmed.first {
            let cleaned = leading.drop(while: { $0 == " " })
            trimmed[0] = .text(String(cleaned))
        }
        return trimmed
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let segments, segments.hasContent {
                let media = mediaItems(from: segments)
                let remaining = bubbleSegments(from: segments, renderedMediaIds: Set(media.map(\.id)))
                if !media.isEmpty {
                    MediaAttachmentGallery(items: media, alignment: .trailing)
                }
                if remaining.hasContent {
                    inlineBubble(for: remaining)
                } else if media.isEmpty {
                    inlineBubble(for: segments)
                }
            } else {
                // 兼容历史旧任务（无 segments 字段）
                if let legacyContext {
                    let legacyMedia = legacyMediaItems(from: legacyContext)
                    if !legacyMedia.isEmpty {
                        MediaAttachmentGallery(items: legacyMedia, alignment: .trailing)
                    }
                    let nonMediaChips = legacyContext.chips.filter { $0.openURL == nil }
                    if !nonMediaChips.isEmpty {
                        FlowLayout(alignment: .trailing, spacing: 6) {
                            ForEach(nonMediaChips) { chip in
                                SentContextChip(chip: chip)
                            }
                        }
                    }
                }
                if !prompt.isEmpty {
                    Text(legacyStyledPrompt)
                        .foregroundStyle(.primary)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            BrandTheme.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
                                .strokeBorder(BrandTheme.accent.opacity(0.24), lineWidth: 0.75)
                        }
                        .help(date.formatted(date: .abbreviated, time: .shortened))
                        .contextMenu {
                            Button("拷贝", systemImage: "doc.on.doc") { copyToPasteboard(prompt) }
                        }
                }
            }
        }
        .padding(.leading, Self.leadingInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func inlineBubble(for segments: [MessageSegment]) -> some View {
        let hasTokens = !segments.inlineTokens.isEmpty
        Group {
            if hasTokens {
                // 含内联胶囊时由 GPU TextRenderer 绘制彩色胶囊（不叠加 .textSelection，避免 AppKit 接管导致 TextRenderer 失效）
                buildSegmentedText(from: segments)
                    .foregroundStyle(.primary)
                    .lineSpacing(6)
                    .textRenderer(SentInlinePillTextRenderer())
            } else {
                Text(segments.plainText)
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "agentbot-token",
                  let tokenId = url.host,
                  let token = tokenMap[tokenId] else {
                return .systemAction
            }
            handleTokenClick(token)
            return .handled
        })
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(
            BrandTheme.accent.opacity(0.14),
            in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
                .strokeBorder(BrandTheme.accent.opacity(0.24), lineWidth: 0.75)
        }
        .popover(
            isPresented: Binding(
                get: { previewToken != nil },
                set: { if !$0 { previewToken = nil } }
            ),
            arrowEdge: .top
        ) {
            if let token = previewToken {
                InlineTokenPreviewPopover(token: token)
            }
        }
        .help(date.formatted(date: .abbreviated, time: .shortened))
        .contextMenu {
            Button("拷贝", systemImage: "doc.on.doc") { copyToPasteboard(segments.plainText) }
        }
    }

    private func buildSegmentedText(from segments: [MessageSegment]) -> Text {
        segments.reduce(Text("")) { partial, segment in
            switch segment {
            case .text(let s):
                return Text("\(partial)\(s)")
            case .token(let token):
                let attr = SentInlinePillAttribute(tokenId: token.id, kind: token.kind)
                let tint = token.kind.pillColor
                let linkURL = (token.openURL != nil || token.detail != nil)
                    ? URL(string: "agentbot-token://\(token.id)")
                    : nil

                var leadingSpace = AttributedString("\u{00A0}")
                if let linkURL { leadingSpace.link = linkURL }

                var titleStr = AttributedString("\u{00A0}\(token.title)\u{00A0}")
                titleStr.font = .caption.weight(.medium)
                titleStr.foregroundColor = tint
                if let linkURL { titleStr.link = linkURL }

                let iconPart = Text(Image(systemName: token.symbol))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .customAttribute(attr)
                let padPart = Text(leadingSpace).customAttribute(attr)
                let titlePart = Text(titleStr).customAttribute(attr)

                return Text("\(partial)\u{2005}\(padPart)\(iconPart)\(titlePart)\u{2005}")
            }
        }
    }

    private func legacyMediaItems(from env: ContextEnvelope) -> [MediaReference] {
        var result: [MediaReference] = []
        if let path = env.screenshotTempPath, FileManager.default.fileExists(atPath: path) {
            result.append(MediaReference(id: "legacy-screenshot", kind: .image, title: "框选截图", url: URL(fileURLWithPath: path)))
        }
        for item in env.attachments where item.kind != .url && FileManager.default.fileExists(atPath: item.pathOrURL) {
            let url = URL(fileURLWithPath: item.pathOrURL)
            let kind = MediaFileClassifier.kind(forPath: item.pathOrURL)
            result.append(MediaReference(id: item.id, kind: kind, title: item.displayName, url: url))
        }
        return result
    }

    private func handleTokenClick(_ token: InlineToken) {
        switch token.kind {
        case .screenshot, .image, .video, .audio, .file, .url:
            if let url = token.openURL {
                if token.kind == .url || FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.open(url)
                    return
                }
            }
            if token.detail != nil { previewToken = token }
        case .selection, .reminders, .calendar, .notes, .shortcuts, .memory, .tool, .skill, .bot:
            if token.detail != nil || token.openURL != nil {
                previewToken = token
            }
        }
    }

    /// 兼容旧记录的纯文本 `@` 高亮
    private var legacyStyledPrompt: AttributedString {
        var attributed = AttributedString(prompt)
        let ranges = MentionParser.findInlineMentions(in: prompt, knownNames: mentionNames, matchUnknown: true)
        for range in ranges {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].font = .body.weight(.semibold)
            attributed[lower..<upper].foregroundColor = BrandTheme.accent
        }
        return attributed
    }
}

/// 点击已发送气泡内 `@` 标签后展示的轻量内容预览弹框
private struct InlineTokenPreviewPopover: View {
    let token: InlineToken

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: token.symbol)
                    .foregroundStyle(token.kind.pillColor)
                Text(token.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let url = token.openURL,
                   token.kind == .url || FileManager.default.fileExists(atPath: url.path) {
                    Button("打开") { NSWorkspace.shared.open(url) }
                        .controlSize(.small)
                }
                if let detail = token.detail, !detail.isEmpty {
                    Button("拷贝") { copyToPasteboard(detail) }
                        .controlSize(.small)
                }
            }

            if let detail = token.detail, !detail.isEmpty {
                ScrollView {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 300)
    }
}

/// 兼容历史旧任务附带的上下文标签（可点击打开原文件）
private struct SentContextChip: View {
    let chip: ContextChip

    var body: some View {
        if let url = chip.openURL {
            Button { NSWorkspace.shared.open(url) } label: { label }
                .buttonStyle(.plain)
                .help(chip.detail ?? chip.title)
        } else {
            label
                .help(chip.detail ?? chip.title)
        }
    }

    private var label: some View {
        Label(chip.title, systemImage: chip.symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 220)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.fill.tertiary, in: Capsule())
    }
}

// MARK: - Bot 回复

/// 已完成的回复（Equatable 隔离：状态刷新与打字时不再触发历史 Markdown 重排抖动）
private struct CompletedReplyView: View, Equatable {
    let text: String
    let date: Date
    let isLatest: Bool

    @State private var isHovering = false

    nonisolated static func == (lhs: CompletedReplyView, rhs: CompletedReplyView) -> Bool {
        lhs.text == rhs.text && lhs.date == rhs.date && lhs.isLatest == rhs.isLatest
    }

    private var extractedAttachments: [MediaReference] {
        // 复用 MarkdownCache 零重复解析，排除已在正文中内联展示的独立图片块
        let blocks = MarkdownCache.blocks(for: text)
        var inlineImageURLs = Set<URL>()
        func collectImages(_ list: [MarkdownBlock]) {
            for b in list {
                switch b {
                case .image(_, let url):
                    inlineImageURLs.insert(url.standardizedFileURL)
                case .blockQuote(let children):
                    collectImages(children)
                case .list(_, _, let items):
                    for item in items { collectImages(item.blocks) }
                default:
                    break
                }
            }
        }
        collectImages(blocks)
        return MediaReferenceExtractor.extract(from: text, excludingURLs: inlineImageURLs)
    }

    var body: some View {
        let attachments = extractedAttachments
        VStack(alignment: .leading, spacing: 8) {
            MarkdownView(text)
            if !attachments.isEmpty {
                MediaAttachmentGallery(items: attachments, alignment: .leading)
            }
            ReplyActionBar(text: text, date: date)
                .opacity(isHovering || isLatest ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// 回复下方的操作栏：拷贝与完成时间（固定尺寸图标框，切换对勾零抖动）
private struct ReplyActionBar: View {
    let text: String
    let date: Date

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize: CGFloat = 18

    var body: some View {
        HStack(spacing: 4) {
            Button {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(copied ? .semibold : .regular))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Rectangle())
            }
            .help(copied ? "已拷贝" : "拷贝")

            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, 4)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Grok 风格极简思考加载指示器（无玻璃框体 + 极简旋转细环 + 纯文字扫光 + 轻计时）

/// Grok 风格无框思考态：极简单色细环 + 流光状态文字 + 轻量耗时（固定 24pt 高度，零抖动）
private struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = state.status(of: bot)
        if status.state == .blocked {
            BlockedPromptCard(state: state, bot: bot, prompt: status.blocked)
        } else {
            HStack(spacing: 6) {
                ShimmeringStatusText(text: statusLabel(for: status))
                    .id(statusLabel(for: status))
                    .transition(.opacity)
                ElapsedTimerBadge(since: startedAt)
            }
            .frame(height: 24, alignment: .leading)
            .animation(.easeInOut(duration: 0.2), value: statusLabel(for: status))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(bot.name) \(statusLabel(for: status))")
        }
    }

    private func statusLabel(for status: BotRuntimeStatus) -> String {
        switch status.state {
        case .working:
            if let msg = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return msg
            }
            return "思考中"
        case .offline:
            return "正在启动 \(state.agent(for: bot)?.name ?? "Agent")"
        case .running, .idle, .blocked:
            return "思考中"
        }
    }
}

/// 极简扫光状态文字（浅色/深色模式自适应单色高光，纯 GPU 位移不触发布局重算）
private struct ShimmeringStatusText: View {
    let text: String
    @State private var sweep = false

    var body: some View {
        Text(text)
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .overlay {
                GeometryReader { proxy in
                    let w = max(proxy.size.width, 40)
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .primary.opacity(0.75), location: 0.5),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: w * 0.65)
                    .offset(x: sweep ? w * 1.15 : -w * 0.85)
                }
                .mask {
                    Text(text)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
            }
            .onAppear {
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                    sweep = true
                }
            }
    }
}

/// 独立 1 秒周期耗时计数（超过 3 秒后淡入，等宽数字零水平抖动）
private struct ElapsedTimerBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since)))
            if seconds >= 3 {
                Text(formatted(seconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
            }
        }
    }

    private func formatted(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }
}

/// Bot 在等待用户处理（OSC 7501 blocked）：提问可直接回答，授权可允许或拒绝，其余在终端中处理
struct BlockedPromptCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let prompt: BotBlockedPrompt?

    @State private var answer = ""

    private static let cornerRadius: CGFloat = 12
    private var kind: BotBlockedPrompt.Kind { prompt?.kind ?? .unknown }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            if let message = prompt?.message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch kind {
            case .question:
                HStack(spacing: 8) {
                    TextField("输入回答", text: $answer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendAnswer)
                    Button("发送", action: sendAnswer)
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .permission:
                HStack(spacing: 8) {
                    Button("允许") { state.respondToPermission(bot, allow: true) }
                        .buttonStyle(.borderedProminent)
                    Button("拒绝") { state.respondToPermission(bot, allow: false) }
                    Spacer()
                    terminalButton
                }
            case .auth, .unknown:
                terminalButton
            }
            if kind == .question {
                terminalButton
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.orange.opacity(0.4))
        }
    }

    private var terminalButton: some View {
        Button("在终端中处理", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
            .buttonStyle(.borderless)
            .controlSize(.small)
    }

    private var title: String {
        switch kind {
        case .question: return "\(bot.name) 在问你"
        case .permission: return "\(bot.name) 请求授权"
        case .auth: return "\(bot.name) 需要登录"
        case .unknown: return "\(bot.name) 在等你处理"
        }
    }

    private var symbol: String {
        switch kind {
        case .question: return "questionmark.bubble.fill"
        case .permission: return "hand.raised.fill"
        case .auth: return "key.fill"
        case .unknown: return "exclamationmark.bubble.fill"
        }
    }

    private func sendAnswer() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        state.answerBlocked(bot, text: text)
        answer = ""
    }
}

/// ask_user 问卷：每个问题可选选项（单选 / 多选）或自由输入，全部作答后提交
struct QuestionCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let question: BotQuestion

    @State private var selections: [Int: Set<String>] = [:]
    @State private var customAnswers: [Int: String] = [:]

    private static let cornerRadius: CGFloat = 12
    private static let optionCornerRadius: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("\(bot.name) 在问你", systemImage: "questionmark.bubble.fill")
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            ForEach(Array(question.items.enumerated()), id: \.offset) { index, item in
                itemView(index: index, item: item)
            }
            HStack(spacing: 8) {
                Button("提交", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isComplete)
                Button("不回答") { state.dismissQuestion(question) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(BrandTheme.accent.opacity(0.4))
        }
    }

    private func itemView(index: Int, item: BotQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let header = item.header, !header.isEmpty {
                    Text(header)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.fill.secondary, in: Capsule())
                }
                if item.multiSelect {
                    Text("可多选")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(item.question)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(item.options, id: \.label) { option in
                optionRow(index: index, item: item, option: option)
            }
            TextField(item.options.isEmpty ? "输入回答" : "其他（可选）", text: customBinding(index))
                .textFieldStyle(.roundedBorder)
                .onSubmit { if isComplete { submit() } }
        }
    }

    private func optionRow(index: Int, item: BotQuestion.Item, option: BotQuestion.Option) -> some View {
        let isSelected = selections[index, default: []].contains(option.label)
        return Button {
            toggle(option.label, at: index, multiSelect: item.multiSelect)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol(selected: isSelected, multiSelect: item.multiSelect))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: Self.optionCornerRadius, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func symbol(selected: Bool, multiSelect: Bool) -> String {
        multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle")
    }

    private func toggle(_ label: String, at index: Int, multiSelect: Bool) {
        var current = selections[index, default: []]
        if multiSelect {
            if current.contains(label) { current.remove(label) } else { current.insert(label) }
        } else {
            current = current.contains(label) ? [] : [label]
        }
        selections[index] = current
    }

    private func customBinding(_ index: Int) -> Binding<String> {
        Binding(get: { customAnswers[index, default: ""] }, set: { customAnswers[index] = $0 })
    }

    private func answer(for index: Int) -> [String] {
        let item = question.items[index]
        let chosen = item.options.map(\.label).filter { selections[index, default: []].contains($0) }
        let custom = customAnswers[index, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        return chosen + (custom.isEmpty ? [] : [custom])
    }

    private var isComplete: Bool {
        question.items.indices.allSatisfy { !answer(for: $0).isEmpty }
    }

    private func submit() {
        guard isComplete else { return }
        state.answerQuestion(question, answers: question.items.indices.map(answer(for:)))
    }
}

/// 失败或已停止时的提示 + 重试
private struct ReplyNoticeView: View {
    let symbol: String
    let tint: Color
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(message)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button("重试", action: onRetry)
                .controlSize(.small)
        }
    }
}

// MARK: - 上下文标签（仅兼容历史旧任务渲染）

struct ContextChip: Identifiable {
    let id: String
    let symbol: String
    let title: String
    var detail: String?
    var openURL: URL?
}

extension ContextEnvelope {
    var chips: [ContextChip] {
        var result: [ContextChip] = []
        if let text = selectedText, !text.isEmpty {
            let source = appName.map { "\($0) 中" } ?? ""
            result.append(ContextChip(
                id: "selection",
                symbol: "text.quote",
                title: "\(source)选中的 \(text.count) 字",
                detail: String(text.prefix(300))
            ))
        }
        if let path = screenshotTempPath {
            result.append(ContextChip(
                id: "screenshot",
                symbol: "crop",
                title: "框选截图",
                openURL: URL(fileURLWithPath: path)
            ))
        }
        for item in attachments {
            let url = item.kind == .url ? URL(string: item.pathOrURL) : URL(fileURLWithPath: item.pathOrURL)
            result.append(ContextChip(
                id: item.id,
                symbol: item.kind.symbol,
                title: item.displayName,
                detail: item.pathOrURL,
                openURL: url
            ))
        }
        return result
    }
}

extension ContextAttachment.Kind {
    var symbol: String {
        MediaFileClassifier.symbol(for: self)
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
