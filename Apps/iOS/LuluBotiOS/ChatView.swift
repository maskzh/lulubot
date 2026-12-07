import LuluBotClient
import LuluBotCore
import LuluBotDesign
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 与单个 Bot 或群的对话：行模型（BotConversationModel）、行渲染（TranscriptRowBody）、群聊气泡与交互卡片与 Mac 共用，
/// 这里只放 iOS 的滚动容器、用户消息、附件、等待处理面板和输入框；
/// 消息列表、顶栏与底部输入区各自独立成子视图，避免滚动、聚焦或状态刷新触发整页重算
struct ChatView: View {
    let session: EngineSession
    /// 会话 id：单聊为 Bot id，群聊为群 id
    let conversationId: String
    /// 对话模型缓存（与 Mac 共用）
    let models: ConversationModels
    /// 点击顶栏头像胶囊打开详情页（由外层 `ConversationNavigationHost` 推入同一导航栈）
    let onOpenDetail: () -> Void

    @FocusState private var isComposerFocused: Bool
    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoItems: [PhotosPickerItem] = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 对话正文字号：取与 Mac 默认相同的档位（字号设置只在 Mac 上提供）
    static let chatFontSize = ChatFontSize.mobile
    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_DETAIL 让打开的会话直接进入详细信息（截图验收用）
    private static var debugShowsDetail: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_DETAIL"] != nil
        #else
        false
        #endif
    }

    init(session: EngineSession, models: ConversationModels, conversationId: String, onOpenDetail: @escaping () -> Void = {}) {
        self.session = session
        self.models = models
        self.conversationId = conversationId
        self.onOpenDetail = onOpenDetail
    }

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        let model = models.model(for: conversationId)
        if let target = mirror.target(for: conversationId) {
            ChatTranscriptList(
                session: session,
                target: target,
                model: model,
                dynamicTypeSize: dynamicTypeSize,
                onFocusComposer: { isComposerFocused = true }
            )
            .onAppear {
                if Self.debugShowsDetail { onOpenDetail() }
            }
            // 系统字号变化：代码块等预编译内容按新字号重建
            .onChange(of: dynamicTypeSize) { models.invalidateRendering(chatFontSize: Self.chatFontSize) }
            .safeAreaBar(edge: .bottom) {
                ChatBottomDock(
                    session: session,
                    target: target,
                    isComposerFocused: $isComposerFocused,
                    onPickPhotos: { isPhotoPickerPresented = true },
                    onPickFiles: { isFileImporterPresented = true }
                )
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    // 同「信息」App：点顶部头像进入详细信息
                    Button {
                        onOpenDetail()
                    } label: {
                        ChatHeaderContent(mirror: mirror, target: target)
                            .padding(.horizontal, DS.Spacing.lg)
                            .frame(height: DS.Control.capsuleHeight)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
                // 群聊没有对应操作，只给单聊
                if let bot = target.bot {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button(L("用 Rex 打开", "Open in Rex"), systemImage: "apple.terminal.on.rectangle") { session.openInRex(bot) }
                            Button(L("开启新话题", "New Topic"), systemImage: "plus.bubble") { session.perform(.resetBotContext(bot)) }
                            if !bot.isLead {
                                Button(L("设为 Lead", "Set as Lead"), systemImage: "star") { session.perform(.makeLead(bot)) }
                            }
                        } label: {
                            Label(L("更多", "More"), systemImage: "ellipsis")
                        }
                    }
                }
            }
            .photosPicker(isPresented: $isPhotoPickerPresented, selection: $photoItems, matching: .any(of: [.images, .videos]))
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                photoItems = []
                Task { await addPhotos(items) }
            }
            .fileImporter(isPresented: $isFileImporterPresented, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { addFiles(urls) }
            }
        } else {
            ContentUnavailableView(L("会话已删除", "Conversation Deleted"), systemImage: "person.crop.circle.badge.xmark")
        }
    }

    // MARK: - 附件

    /// 本机暂存待上传附件的目录
    private static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LuluBotUploads", isDirectory: true)
    }

    private func stagingURL(named name: String) -> URL {
        let directory = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            let isVideo = type?.conforms(to: .movie) ?? false
            let url = stagingURL(named: "\(isVideo ? "video" : "photo").\(ext)")
            guard (try? data.write(to: url)) != nil else { continue }
            drafts.addAttachment(ContextAttachment(kind: isVideo ? .video : .image, displayName: url.lastPathComponent, pathOrURL: url.path, isTemporary: true), for: conversationId)
        }
    }

    private func addFiles(_ urls: [URL]) {
        for source in urls {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let url = stagingURL(named: source.lastPathComponent)
            guard (try? FileManager.default.copyItem(at: source, to: url)) != nil else { continue }
            drafts.addAttachment(ContextAttachment(kind: MediaFileClassifier.kind(forPath: url.path), displayName: source.lastPathComponent, pathOrURL: url.path, isTemporary: true), for: conversationId)
        }
    }
}

// MARK: - 隔离的消息列表（只订阅本会话 model 与滚动状态，与输入框、顶栏解耦）

private struct ChatTranscriptList: View {
    let session: EngineSession
    let target: ChatTarget
    let model: BotConversationModel
    let dynamicTypeSize: DynamicTypeSize
    let onFocusComposer: () -> Void

    /// 思考态与面板行的 ID
    private static let thinkingRowId = "__thinking__"

    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []
    /// 已展开的长用户消息行 ID
    @State private var expandedUserMessageRowIds: Set<String> = []
    /// 正在应用内预览的 Artifact（经 BuiltInTailnet 回环或直连加载）
    @State private var presentedArtifact: ArtifactReference?
    /// 滚动状态（与 Mac 共用）
    @State private var scrollState: TranscriptScrollState

    init(
        session: EngineSession,
        target: ChatTarget,
        model: BotConversationModel,
        dynamicTypeSize: DynamicTypeSize,
        onFocusComposer: @escaping () -> Void
    ) {
        self.session = session
        self.target = target
        self.model = model
        self.dynamicTypeSize = dynamicTypeSize
        self.onFocusComposer = onFocusComposer
        _scrollState = State(initialValue: TranscriptScrollState(initialArrivedReplyId: model.arrivedReplyId))
    }

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if model.hiddenCount > 0 {
                    LoadEarlierButton(hiddenCount: model.hiddenCount) { model.loadMore() }
                        .listRowInsets(EdgeInsets(top: DS.Spacing.md, leading: DS.Spacing.xxl, bottom: 0, trailing: DS.Spacing.xxl))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                let replySources = model.replySources
                let rows = model.displayRows
                ForEach(rows) { row in
                    let isFirst = model.hiddenCount == 0 && row.id == rows.first?.id
                    let senderBot = senderBot(for: row)
                    let surface: BotSurface? = if case .a2uiSurface(let surfaceId) = row.kind { mirror.surface(id: surfaceId) } else { nil }
                    let mentionNames: [String] = if case .groupReply = row.kind { mirror.bots.map(\.name) } else { [] }
                    let isProcessExpanded = row.kind.replyId.map(expandedProcessReplyIds.contains) ?? false
                    let isUserMessageExpanded: Bool = if case .userMessage = row.kind { expandedUserMessageRowIds.contains(row.id) } else { false }
                    let quotableReply: ReplySource? = row.kind.replyId
                        .flatMap { replySources[$0] }
                        .flatMap { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }

                    ChatRowCell(
                        row: row,
                        senderBot: senderBot,
                        surface: surface,
                        mentionNames: mentionNames,
                        chatFontSize: ChatView.chatFontSize,
                        isProcessExpanded: isProcessExpanded,
                        isUserMessageExpanded: isUserMessageExpanded,
                        onToggleProcess: toggleProcess,
                        onToggleUserMessageExpanded: toggleUserMessageExpanded,
                        onRetryTask: { session.perform(.retryTask($0)) },
                        onJumpToTarget: { scrollState.jump(to: $0, model: model, proxy: proxy) },
                        onSurfaceAction: { surface, name, context, data in
                            session.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                        }
                    )
                    .equatable()
                    // 右滑回复直接引用（支持完全滑动直接触发）
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        if let quotableReply {
                            Button {
                                if drafts.quoteReply(taskId: quotableReply.taskId, text: quotableReply.text, for: target.id) {
                                    onFocusComposer()
                                }
                            } label: {
                                Label(L("引用", "Quote"), systemImage: InlineToken.quoteSymbol)
                            }
                            .tint(BrandTheme.accent)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: isFirst ? DS.Spacing.md : 0, leading: DS.Spacing.xxl, bottom: 0, trailing: DS.Spacing.xxl))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .id(row.id)
                }
                ChatTailRow(session: session, target: target, model: model)
                    .listRowInsets(EdgeInsets(top: 0, leading: DS.Spacing.xxl, bottom: 0, trailing: DS.Spacing.xxl))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .id(Self.thinkingRowId)
                Color.clear
                    .frame(height: 1)
                    .id(TranscriptScrollState.bottomAnchorId)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 1)
            // 系统字号变化时整体重建，各行按新字号排版
            .id(dynamicTypeSize)
            .transcriptScrolling(scrollState, model: model, proxy: proxy)
            // 同「信息」App：顶部导航与底部输入框都不铺底色，内容滚到下面时用系统柔和虚化过渡
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            // 正文与用户消息气泡里的链接：artifact:// 走应用内沙箱预览（兼容内置 Tailscale 隧道），file:// 下载后快速查看
            .environment(\.openURL, OpenURLAction { url in
                if let artifact = ArtifactReference.parse(url) {
                    presentedArtifact = artifact
                    return .handled
                }
                guard url.isFileURL else { return .systemAction }
                Task { await RemoteMedia.previewRemote(url) }
                return .handled
            })
            .sheet(item: $presentedArtifact) { artifact in
                if let httpURL = session.resolveArtifactHTTPURL(for: artifact) {
                    ArtifactViewerContent(
                        reference: artifact,
                        url: httpURL,
                        externalURL: session.resolveArtifactExternalURL(for: artifact),
                        onClose: { presentedArtifact = nil }
                    )
                    .presentationDragIndicator(.visible)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .bottom) { TranscriptJumpToBottomButton(state: scrollState, proxy: proxy) }
        }
    }

    /// 展开/收起过程：禁用 List 事务动画，避免与 UICollectionView 自适应行高和钉底锚点冲突产生抖动
    private func toggleProcess(_ replyId: String) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if expandedProcessReplyIds.contains(replyId) {
                expandedProcessReplyIds.remove(replyId)
            } else {
                expandedProcessReplyIds.insert(replyId)
            }
        }
    }

    private func toggleUserMessageExpanded(_ rowId: String) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if expandedUserMessageRowIds.contains(rowId) {
                expandedUserMessageRowIds.remove(rowId)
            } else {
                expandedUserMessageRowIds.insert(rowId)
            }
        }
    }

    private func senderBot(for row: TranscriptDisplayRow) -> Bot? {
        switch row.kind {
        case .botPill(let senderId, _, _), .groupReply(_, let senderId, _, _, _, _, _):
            return mirror.bots.first { $0.id == senderId }
        case .notice(let task) where task.isGroupMemberTask:
            return mirror.bots.first { $0.id == task.botId }
        default:
            return nil
        }
    }
}

// MARK: - 独立 Equatable 行单元（仅可视行由 List 懒物化，未变化行零重算）

private struct ChatRowCell: View, Equatable {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let surface: BotSurface?
    let mentionNames: [String]
    let chatFontSize: ChatFontSize
    let isProcessExpanded: Bool
    let isUserMessageExpanded: Bool
    let onToggleProcess: (String) -> Void
    let onToggleUserMessageExpanded: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let onSurfaceAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    nonisolated static func == (lhs: ChatRowCell, rhs: ChatRowCell) -> Bool {
        lhs.row == rhs.row
            && lhs.senderBot == rhs.senderBot
            && lhs.surface == rhs.surface
            && lhs.mentionNames == rhs.mentionNames
            && lhs.chatFontSize == rhs.chatFontSize
            && lhs.isProcessExpanded == rhs.isProcessExpanded
            && lhs.isUserMessageExpanded == rhs.isUserMessageExpanded
    }

    var body: some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot,
            chatFontSize: chatFontSize,
            isProcessExpanded: isProcessExpanded,
            onToggleProcess: onToggleProcess,
            onRetryTask: onRetryTask,
            onJumpToTarget: onJumpToTarget
        ) {
            iOSRow
        }
        .transcriptRowSpacing(row)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var iOSRow: some View {
        switch row.kind {
        case .userMessage(let prompt, let segments, let date, let imSource, let reachableFilePaths, let attributedTexts):
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                imSource: imSource,
                chatFontSize: chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                isExpanded: isUserMessageExpanded,
                onToggleExpanded: { onToggleUserMessageExpanded(row.id) },
                onJumpToQuote: { onJumpToTarget(.reply(taskId: $0)) }
            )
            .equatable()
        case .groupReply(_, _, let blocks, let fallbackText, let items, let imagePixelSizes, _):
            if let senderBot {
                GroupReplyBubble(bot: senderBot) {
                    GroupReplyContent(blocks: blocks, fallbackText: fallbackText, mentionNames: mentionNames, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize) {
                        if !items.isEmpty {
                            RemoteAttachmentList(items: items)
                        }
                    }
                }
            }
        case .replyAttachments(_, let items, _, _):
            RemoteAttachmentList(items: items)
        case .a2uiSurface:
            if let surface {
                InlineA2UISurfaceCard(surface: surface) { name, context, data in
                    onSurfaceAction(surface, name, context, data)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            EmptyView()
        }
    }
}

// MARK: - 独立末尾状态行（思考中 / 子 Agent / 群成员正在回应）

private struct ChatTailRow: View {
    let session: EngineSession
    let target: ChatTarget
    let model: BotConversationModel

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        switch target {
        case .group(let group):
            let busy = mirror.busyMembers(of: group)
            if !busy.isEmpty {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    ForEach(busy, id: \.bot.id) { GroupTypingRow(bot: $0.bot) }
                }
                .padding(.bottom, DS.Spacing.section)
            }
        case .bot(let bot):
            let subagents = mirror.subagents(for: bot)
            if let startedAt = model.pendingStartDate {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    thinkingRow(bot, startedAt: startedAt)
                    subagentPanel(subagents)
                }
                .padding(.bottom, DS.Spacing.section)
            } else if !subagents.isEmpty {
                subagentPanel(subagents)
                    .padding(.bottom, DS.Spacing.section)
            }
        }
    }

    private func thinkingRow(_ bot: Bot, startedAt: Date) -> some View {
        let status = mirror.status(of: bot)
        let isWaitingForUser = mirror.isWaitingForUser(bot)
        let label = status.thinkingLabel(agentName: mirror.agent(for: bot)?.name, isWaitingForUser: isWaitingForUser)
        return ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subagentPanel(_ subagents: [SubagentTerminalInfo]) -> some View {
        SubagentActivityPanel(
            subagents: subagents,
            agent: { mirror.agent(for: $0) },
            onStop: { session.perform(.stopSubagent(name: $0.name)) }
        ) { _ in EmptyView() }
    }
}

// MARK: - 独立顶栏胶囊

private struct ChatHeaderContent: View {
    let mirror: EngineMirror
    let target: ChatTarget

    var body: some View {
        switch target {
        case .bot(let bot):
            BotSessionHeader(
                bot: bot,
                status: mirror.status(of: bot),
                agentName: mirror.agent(for: bot)?.name,
                activeSubagentCount: mirror.subagents(for: bot).count,
                enabledScheduleCount: mirror.enabledScheduleCount(for: bot),
                scheduleAlertLevel: mirror.scheduleAlertLevel(for: bot),
                scheduleAlertSummary: mirror.scheduleAlertSummary(for: bot)
            )
        case .group(let group):
            GroupSessionHeader(group: group, members: mirror.members(of: group), busyCount: mirror.busyMembers(of: group).count)
        }
    }
}

// MARK: - 独立底部输入区与等待处理浮层

private struct ChatBottomDock: View {
    let session: EngineSession
    let target: ChatTarget
    let isComposerFocused: FocusState<Bool>.Binding
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void

    @State private var presentedTokenDetail: InlineToken?
    @Environment(\.openURL) private var openURL

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }
    private var conversationId: String { target.id }

    var body: some View {
        let blockedBot = target.bot.flatMap { mirror.status(of: $0).state == .blocked ? $0 : nil }
        let blockingSurfaces = mirror.members(of: target).flatMap(mirror.pendingBlockingSurfaces(for:))
        let isCovered = blockedBot != nil || !blockingSurfaces.isEmpty
        ZStack(alignment: .bottom) {
            composer
                .opacity(isCovered ? 0 : 1)
                .allowsHitTesting(!isCovered)
            if let blockedBot {
                BlockedPromptDock(BlockedPromptCard(
                    bot: blockedBot,
                    prompt: mirror.status(of: blockedBot).blocked,
                    agentName: mirror.agent(for: blockedBot)?.name,
                    onRespond: { session.perform(.respondToPermission(blockedBot, allow: $0)) },
                    onAnswer: { session.perform(.answerBlocked(blockedBot, text: $0)) }
                ))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !blockingSurfaces.isEmpty {
                BlockingSurfaceDock(surfaces: blockingSurfaces) { session.perform(.dismissSurface($0)) } onAction: { surface, name, context, data in
                    session.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(DS.Motion.standard, value: blockedBot?.id)
        .animation(DS.Motion.standard, value: blockingSurfaces.map(\.id))
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.bottom, DS.Spacing.md)
    }

    private var composer: some View {
        let pending = mirror.tasks(for: conversationId).last { $0.status.isPending }
        let tokens = drafts.draft(for: conversationId).segments.inlineTokens
        let mentionQuery = isComposerFocused.wrappedValue ? drafts.draft(for: conversationId).activeMentionQuery?.query : nil
        return VStack(alignment: .leading, spacing: DS.Spacing.md) {
            if let mentionQuery {
                MentionMenuView(
                    items: MentionParser.filter(mirror.mentionCatalog(for: target), query: mentionQuery),
                    bots: mirror.bots,
                    selectedIndex: nil,
                    scrollRevision: 0,
                    onHover: { _ in },
                    onSelect: { drafts.insertInlineToken(InlineToken.fromMention($0), replacingActiveQuery: true, for: conversationId) }
                )
            }
            if !tokens.isEmpty {
                tokenChips(tokens)
            }
            // 不与输入胶囊共用 GlassEffectContainer，避免 Menu 原地变形展开时与输入框产生玻璃层穿透
            HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                addMenu
                    .zIndex(1)
                HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                    TextField(L("发消息给 \(target.name)", "Message \(target.name)"), text: Binding(
                        get: { drafts.editableText(for: conversationId) },
                        set: { drafts.setEditableText($0, for: conversationId) }
                    ), axis: .vertical)
                        .focused(isComposerFocused)
                        .lineLimit(1...6)
                        .padding(.vertical, DS.Control.composerButtonInset)
                        .frame(minHeight: DS.Control.capsuleHeight)
                        .padding(.leading, DS.Control.composerTextInset)
                    ComposerSendButton(canSubmit: drafts.hasContent(for: conversationId) && !session.sendingConversationIds.contains(conversationId), canStop: pending != nil) {
                        send()
                    } onStop: {
                        if let group = target.group {
                            session.perform(.stopConversation(group.id))
                        } else if let pending {
                            session.perform(.cancelTask(pending))
                        }
                    }
                    .frame(height: DS.Control.capsuleHeight)
                    .padding(.trailing, DS.Control.composerButtonInset)
                }
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: DS.Control.capsuleHeight / 2))
            }
        }
        .animation(DS.Motion.quick, value: mentionQuery != nil)
    }

    private var addMenu: some View {
        Menu {
            Button(L("照片", "Photos"), systemImage: "photo.on.rectangle") { onPickPhotos() }
            Button(L("文件", "Files"), systemImage: "folder") { onPickFiles() }
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: DS.Control.capsuleHeight, height: DS.Control.capsuleHeight)
                .contentShape(Circle())
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(L("添加内容", "Add Content"))
    }

    /// 草稿里的胶囊（引用、选中文字、附件、链接、@）：点附件原生预览、点链接浏览器打开、点引用/选区弹原文浮层，点 × 移除并清理载荷
    private func tokenChips(_ tokens: [InlineToken]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(tokens) { token in
                    HStack(spacing: DS.Spacing.xs) {
                        if let url = token.openURL {
                            Button {
                                if url.isFileURL {
                                    RemoteMedia.previewLocal(url, displayName: token.title)
                                } else {
                                    openURL(url)
                                }
                            } label: {
                                tokenChipLabel(token)
                            }
                            .buttonStyle(.plain)
                        } else if token.previewableDetailText != nil {
                            Button {
                                presentedTokenDetail = token
                            } label: {
                                tokenChipLabel(token)
                            }
                            .buttonStyle(.plain)
                        } else {
                            tokenChipLabel(token)
                        }
                        Button {
                            drafts.removeInlineToken(id: token.id, for: conversationId)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("移除", "Remove"))
                    }
                    .font(.subheadline)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.sm)
                    .glassEffect(.regular, in: .capsule)
                }
            }
        }
        .scrollClipDisabled()
        .popover(item: $presentedTokenDetail, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) { token in
            if let text = token.previewableDetailText {
                InlineTokenDetailView(token: token, text: text)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }

    private func tokenChipLabel(_ token: InlineToken) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: token.symbol)
                .foregroundStyle(DS.SemanticColor.color(for: token.kind))
            Text(token.title)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private func send() {
        ConversationShortcuts.donate(target, mirror: mirror)
        Task { await session.submitDraft(to: target) }
    }
}
