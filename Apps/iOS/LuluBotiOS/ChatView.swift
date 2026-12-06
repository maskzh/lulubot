import LuluBotClient
import LuluBotCore
import LuluBotDesign
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 与单个 Bot 或群的对话：行模型（BotConversationModel）、行渲染（TranscriptRowBody）、群聊气泡与交互卡片与 Mac 共用，
/// 这里只放 iOS 的滚动容器、用户消息、附件、等待处理面板和输入框
struct ChatView: View {
    let session: EngineSession
    /// 会话 id：单聊为 Bot id，群聊为群 id
    let conversationId: String

    /// 对话模型缓存（与 Mac 共用）
    let models: ConversationModels
    @FocusState private var isComposerFocused: Bool
    @State private var isShowingDetail = Self.debugShowsDetail
    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []
    /// 已展开的长用户消息行 ID
    @State private var expandedUserMessageRowIds: Set<String> = []
    /// 正在快速查看的文件（已从 server 下载到本机）
    @State private var previewURL: URL?
    /// 消息列的内容宽度（长按预览整条回复时按它排版）
    @State private var rowWidth: CGFloat = 0
    /// 滚动状态（与 Mac 共用）
    @State private var scrollState = TranscriptScrollState()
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
    /// 思考态与面板行的 ID
    private static let thinkingRowId = "__thinking__"

    init(session: EngineSession, models: ConversationModels, conversationId: String) {
        self.session = session
        self.models = models
        self.conversationId = conversationId
    }

    private var model: BotConversationModel { models.model(for: conversationId) }

    private var mirror: EngineMirror { session.mirror }
    /// 草稿、附件与引用存在共享的 `ComposerDrafts`（与 Mac 同一套逻辑）
    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            conversation(target)
                // 系统字号变化：代码块等预编译内容按新字号重建
                .onChange(of: dynamicTypeSize) { models.invalidateRendering(chatFontSize: Self.chatFontSize) }
        } else {
            ContentUnavailableView(L("会话已删除", "Conversation Deleted"), systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private func conversation(_ target: ChatTarget) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 用 VStack 而非 LazyVStack：首次最多显示 20 轮且已后台预编译；
                // iOS 26 上 LazyVStack 配合 defaultScrollAnchor(.bottom) 在含超高卡片/表格时估算偏移会错乱导致首屏空白
                VStack(alignment: .leading, spacing: 0) {
                    if model.hiddenCount > 0 {
                        LoadEarlierButton(hiddenCount: model.hiddenCount) { model.loadMore() }
                    }
                    let replySources = model.replySources
                    ForEach(model.displayRows) { row in
                        rowView(row, proxy: proxy)
                            .replyMenu(row.kind.replyId.flatMap { replySources[$0] }) {
                                replyPreview(replyId: row.kind.replyId, proxy: proxy)
                            } onQuote: { source in
                                if drafts.quoteReply(taskId: source.taskId, text: source.text, for: conversationId) { isComposerFocused = true }
                            }
                            .id(row.id)
                    }
                    tailRow(target)
                    Color.clear.frame(height: 1).id(TranscriptScrollState.bottomAnchorId)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
                // 系统字号变化时整体重建，各行按新字号排版
                .id(dynamicTypeSize)
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.top, DS.Spacing.md)
            }
            .transcriptScrolling(scrollState, model: model, proxy: proxy)
            // 同「信息」App：顶部导航与底部输入框都不铺底色，内容滚到下面时用系统柔和虚化过渡
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            // 正文里的文件链接指向 server 上的路径：下载后快速查看
            .environment(\.openURL, OpenURLAction { url in
                guard url.isFileURL else { return .systemAction }
                Task { previewURL = await RemoteFiles.shared.fetch(url) }
                return .handled
            })
            .quickLookPreview($previewURL)
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .bottom) { TranscriptJumpToBottomButton(state: scrollState, proxy: proxy) }
        }
        .safeAreaBar(edge: .bottom) {
            // 等待处理的授权 / 提问与等待作答的卡片，都以玻璃浮层盖在输入框上（同 Mac，滑入淡入自下而上）；输入框始终保留，被盖住时不可点
            let blockedBot = target.bot.flatMap { mirror.status(of: $0).state == .blocked ? $0 : nil }
            let blockingSurfaces = mirror.members(of: target).flatMap(mirror.pendingBlockingSurfaces(for:))
            let isCovered = blockedBot != nil || !blockingSurfaces.isEmpty
            ZStack(alignment: .bottom) {
                composer(target)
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
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                // 同「信息」App：点顶部头像进入详细信息
                Button {
                    isShowingDetail = true
                } label: {
                    header(target)
                        .padding(.horizontal, DS.Spacing.lg)
                        .frame(height: DS.Control.capsuleHeight)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
            }
            // 群聊没有终端会话，只给单聊
            if let bot = target.bot {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(L("用 Rex 打开", "Open in Rex"), systemImage: "apple.terminal.on.rectangle") { session.openInRex(bot) }
                    } label: {
                        Label(L("更多", "More"), systemImage: "ellipsis")
                    }
                }
            }
        }
        .navigationDestination(isPresented: $isShowingDetail) {
            ConversationDetailView(session: session, conversationId: conversationId)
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
    }

    @ViewBuilder
    private func header(_ target: ChatTarget) -> some View {
        switch target {
        case .bot(let bot):
            BotSessionHeader(
                bot: bot,
                status: mirror.status(of: bot),
                agentName: mirror.agent(for: bot)?.name,
                activeSubagentCount: mirror.subagents(for: bot).count
            )
        case .group(let group):
            GroupSessionHeader(group: group, members: mirror.members(of: group), busyCount: mirror.busyMembers(of: group).count)
        }
    }

    /// 时间线末尾（与 Mac 一致）：群聊为正在回应的成员，单聊为思考态，没有进行中任务时为等待作答的卡片
    @ViewBuilder
    private func tailRow(_ target: ChatTarget) -> some View {
        switch target {
        case .group(let group):
            let busy = mirror.busyMembers(of: group)
            if !busy.isEmpty {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    ForEach(busy, id: \.bot.id) { GroupTypingRow(bot: $0.bot) }
                }
                .padding(.bottom, DS.Spacing.section)
                .id(Self.thinkingRowId)
            }
        case .bot(let bot):
            // 与 Mac 一致：思考态下方挂正在运行的子 Agent；没有进行中任务时子 Agent 仍在跑也照常显示
            let subagents = mirror.subagents(for: bot)
            if let startedAt = model.pendingStartDate {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    thinkingRow(bot, startedAt: startedAt)
                    subagentPanel(subagents)
                }
                .padding(.bottom, DS.Spacing.section)
                .id(Self.thinkingRowId)
            } else if !subagents.isEmpty {
                subagentPanel(subagents)
                    .padding(.bottom, DS.Spacing.section)
                    .id(Self.thinkingRowId)
            }
        }
    }

    /// 长按时抬起的预览：整条回复（属于它的各个分块按原样拼起来），与拷贝 / 引用的范围一致
    private func replyPreview(replyId: String?, proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.displayRows.filter { $0.kind.replyId != nil && $0.kind.replyId == replyId }) { row in
                rowView(row, proxy: proxy)
            }
        }
        .frame(width: rowWidth, alignment: .leading)
        .padding(DS.Spacing.xl)
        .background(.background)
    }

    private func rowView(_ row: TranscriptDisplayRow, proxy: ScrollViewProxy) -> some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot(for: row),
            chatFontSize: Self.chatFontSize,
            isProcessExpanded: row.kind.replyId.map(expandedProcessReplyIds.contains) ?? false,
            onToggleProcess: { replyId in
                withAnimation(DS.Motion.quick) {
                    if expandedProcessReplyIds.contains(replyId) {
                        expandedProcessReplyIds.remove(replyId)
                    } else {
                        expandedProcessReplyIds.insert(replyId)
                    }
                }
            },
            onRetryTask: { session.perform(.retryTask($0)) },
            onJumpToTarget: { scrollState.jump(to: $0, model: model, proxy: proxy) }
        ) {
            iOSRow(row, proxy: proxy)
        }
        .transcriptRowSpacing(row)
        .frame(maxWidth: .infinity, alignment: .leading)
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

    /// iOS 版本的平台行：用户消息、群成员发言、附件（从 server 下载）与交互卡片
    @ViewBuilder
    private func iOSRow(_ row: TranscriptDisplayRow, proxy: ScrollViewProxy) -> some View {
        switch row.kind {
        case .userMessage(let prompt, let segments, let date, let imSource, let reachableFilePaths, let attributedTexts):
            // 与 Mac 同一个气泡：内联引用 / 附件胶囊、长消息折叠、IM 来源角标
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                imSource: imSource,
                chatFontSize: Self.chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                isExpanded: expandedUserMessageRowIds.contains(row.id),
                onToggleExpanded: {
                    withAnimation(DS.Motion.quick) {
                        if expandedUserMessageRowIds.contains(row.id) {
                            expandedUserMessageRowIds.remove(row.id)
                        } else {
                            expandedUserMessageRowIds.insert(row.id)
                        }
                    }
                },
                onJumpToQuote: { scrollState.jump(to: .reply(taskId: $0), model: model, proxy: proxy) }
            )
        case .groupReply(_, _, let blocks, let fallbackText, let items, let imagePixelSizes, _):
            if let sender = senderBot(for: row) {
                GroupReplyBubble(bot: sender) {
                    GroupReplyContent(blocks: blocks, fallbackText: fallbackText, mentionNames: mirror.bots.map(\.name), imagePixelSizes: imagePixelSizes, chatFontSize: Self.chatFontSize) {
                        if !items.isEmpty {
                            RemoteAttachmentList(items: items)
                        }
                    }
                }
            }
        case .replyAttachments(_, let items, _, _):
            RemoteAttachmentList(items: items)
        case .a2uiSurface(let surfaceId):
            if let surface = mirror.surface(id: surfaceId) {
                InlineA2UISurfaceCard(surface: surface) { name, context, data in
                    session.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            EmptyView()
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

    // MARK: - 输入框

    /// 与 Mac 输入框同一几何：左侧玻璃「+」+ 玻璃胶囊（单行高 = capsuleHeight）+ 右侧发送 / 停止按钮，上下右边距一致；
    /// 引用、附件、@ 的胶囊排在输入框上方，@ 菜单与 Mac 同一组件
    private func composer(_ target: ChatTarget) -> some View {
        let pending = mirror.tasks(for: conversationId).last { $0.status.isPending }
        let tokens = drafts.draft(for: conversationId).segments.inlineTokens
        let mentionQuery = isComposerFocused ? drafts.draft(for: conversationId).activeMentionQuery?.query : nil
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
            // 同「信息」App：「+」与输入框放进同一个玻璃容器保留黏连融合；.glassEffect 放在 Menu 的 label 内并提高 Menu 层级，避免展开菜单压在输入框上时穿透
            GlassEffectContainer(spacing: DS.Spacing.sm) {
                HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                    addMenu
                        .zIndex(1)
                    HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                        TextField(L("发消息给 \(target.name)", "Message \(target.name)"), text: Binding(
                            get: { drafts.editableText(for: conversationId) },
                            set: { drafts.setEditableText($0, for: conversationId) }
                        ), axis: .vertical)
                            .focused($isComposerFocused)
                            .lineLimit(1...6)
                            .padding(.vertical, DS.Control.composerButtonInset)
                            .frame(minHeight: DS.Control.capsuleHeight)
                            .padding(.leading, DS.Control.composerTextInset)
                        ComposerSendButton(canSubmit: drafts.hasContent(for: conversationId) && !session.sendingConversationIds.contains(conversationId), canStop: pending != nil) {
                            send(to: target)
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
        }
        .animation(DS.Motion.quick, value: mentionQuery != nil)
    }

    /// 与 Mac 输入框左侧同款的圆形玻璃「+」：添加照片或文件
    private var addMenu: some View {
        Menu {
            Button(L("照片", "Photos"), systemImage: "photo.on.rectangle") { isPhotoPickerPresented = true }
            Button(L("文件", "Files"), systemImage: "folder") { isFileImporterPresented = true }
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: DS.Control.capsuleHeight, height: DS.Control.capsuleHeight)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        // Menu 标签默认染成 App 强调色（品牌色），中性玻璃按钮改回主前景色
        .tint(.primary)
        .accessibilityLabel(L("添加内容", "Add Content"))
    }

    /// 草稿里的胶囊（引用、附件、@）：点 × 移除，载荷随之清理
    private func tokenChips(_ tokens: [InlineToken]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(tokens) { token in
                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: token.symbol)
                            .foregroundStyle(DS.SemanticColor.color(for: token.kind))
                        Text(token.title)
                            .lineLimit(1)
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

    private func send(to target: ChatTarget) {
        // 登记到系统，分享面板顶部会推荐这个会话
        ConversationShortcuts.donate(target, mirror: mirror)
        Task { await session.submitDraft(to: target) }
    }
}


private extension View {
    /// 同「信息」App：长按回复弹出拷贝 / 引用，菜单标题为回复时间；不是回复的行不加菜单
    @ViewBuilder
    func replyMenu<Preview: View>(
        _ source: ReplySource?,
        @ViewBuilder preview: @escaping () -> Preview,
        onQuote: @escaping (ReplySource) -> Void
    ) -> some View {
        if let source {
            contextMenu {
                Section(source.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale))) {
                    Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(source.text) }
                    if !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(L("引用", "Quote"), systemImage: InlineToken.quoteSymbol) { onQuote(source) }
                    }
                }
            } preview: {
                preview()
            }
        } else {
            self
        }
    }
}
