import LuluBotClient
import LuluBotCore
import LuluBotDesign
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 与单个 Bot 或群的对话：行模型（BotConversationModel）、行渲染（TranscriptRowBody）、群聊气泡与交互卡片与 Mac 共用，
/// 这里只放 iOS 的滚动容器、用户消息、附件、等待处理面板和输入框
struct ChatView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    /// 会话 id：单聊为 Bot id，群聊为群 id
    let conversationId: String

    @State private var model: BotConversationModel
    @State private var isSending = false
    @FocusState private var isComposerFocused: Bool
    @State private var isShowingDetail = Self.debugShowsDetail
    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []
    /// 正在快速查看的文件（已从 server 下载到本机）
    @State private var previewURL: URL?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 对话正文字号：取与 Mac 默认相同的档位（字号设置只在 Mac 上提供）
    static let chatFontSize: ChatFontSize = .medium
    /// 距底部多少以内算停在底部
    private static let nearBottomThreshold: CGFloat = 80
    /// 消息流底部锚点
    private static let bottomAnchor = "bottom"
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

    init(state: MobileState, session: EngineSession, conversationId: String) {
        self.state = state
        self.session = session
        self.conversationId = conversationId
        // 文件都在 server 上，与 Mac 远程模式一致视为存在，用到时再下载
        let model = BotConversationModel(botId: conversationId, fileExists: RemoteFiles.exists)
        model.invalidateLocalizedCache(chatFontSize: Self.chatFontSize)
        _model = State(initialValue: model)
    }

    private var mirror: EngineMirror { session.mirror }
    /// 草稿、附件与引用存在共享的 `ComposerDrafts`（与 Mac 同一套逻辑）
    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            conversation(target)
                .onAppear(perform: syncModel)
                .onChange(of: mirror.tasks(for: conversationId)) { model.update(tasks: $1) }
                .onChange(of: mirror.surfaces(for: conversationId)) { model.update(surfaces: $1) }
                // 系统字号变化：代码块等预编译内容按新字号重建
                .onChange(of: dynamicTypeSize) { model.invalidateLocalizedCache(chatFontSize: Self.chatFontSize) }
        } else {
            ContentUnavailableView(L("会话已删除", "Conversation Deleted"), systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private func syncModel() {
        model.update(tasks: mirror.tasks(for: conversationId))
        model.update(surfaces: mirror.surfaces(for: conversationId))
    }

    private func conversation(_ target: ChatTarget) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if model.hiddenCount > 0 {
                        loadMoreButton
                    }
                    ForEach(model.displayRows) { row in
                        rowView(row, proxy: proxy)
                            .id(row.id)
                    }
                    tailRow(target)
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                // 系统字号变化时整体重建，各行按新字号排版
                .id(dynamicTypeSize)
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.top, DS.Spacing.md)
            }
            .defaultScrollAnchor(.bottom)
            // 图片下载完成、卡片渲染完成等让内容变高时：原本在底部就继续贴住底部
            .onScrollGeometryChange(for: TranscriptScrollState.self) { geometry in
                TranscriptScrollState(
                    contentHeight: geometry.contentSize.height,
                    isNearBottom: geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - Self.nearBottomThreshold
                )
            } action: { old, new in
                if new.contentHeight > old.contentHeight, old.isNearBottom { scrollToBottom(proxy) }
            }
            // 正文里的文件链接指向 server 上的路径：下载后快速查看
            .environment(\.openURL, OpenURLAction { url in
                guard url.isFileURL else { return .systemAction }
                Task { previewURL = await RemoteFiles.shared.fetch(url) }
                return .handled
            })
            .quickLookPreview($previewURL)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.latestUserKey) { scrollToBottom(proxy) }
            .onChange(of: model.arrivedReplyId) { scrollToBottom(proxy) }
            .onChange(of: model.pendingCount) { old, new in
                if new > old { scrollToBottom(proxy) }
            }
        }
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: DS.Spacing.md) {
                if let bot = target.bot, mirror.status(of: bot).state == .blocked {
                    let status = mirror.status(of: bot)
                    BlockedPanel(prompt: status.blocked, message: status.message) { answer in
                        state.perform(answer.map { .answerBlocked(bot, text: $0) } ?? .respondToPermission(bot, allow: false))
                    } onAllow: {
                        state.perform(.respondToPermission(bot, allow: true))
                    }
                }
                // 等待作答的卡片以玻璃浮层盖在输入框上（同 Mac，滑入淡入自下而上）；输入框始终保留，被盖住时不可点
                let blockingSurfaces = mirror.members(of: target).flatMap(mirror.pendingBlockingSurfaces(for:))
                ZStack(alignment: .bottom) {
                    composer(target)
                        .opacity(blockingSurfaces.isEmpty ? 1 : 0)
                        .allowsHitTesting(blockingSurfaces.isEmpty)
                    if !blockingSurfaces.isEmpty {
                        BlockingSurfaceDock(surfaces: blockingSurfaces) { state.perform(.dismissSurface($0)) } onAction: { surface, name, context, data in
                            state.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(DS.Motion.standard, value: blockingSurfaces.map(\.id))
            }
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
        }
        .navigationDestination(isPresented: $isShowingDetail) {
            ConversationDetailView(state: state, session: session, conversationId: conversationId)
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
            if let startedAt = model.pendingStartDate {
                thinkingRow(bot, startedAt: startedAt)
                    .id(Self.thinkingRowId)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(DS.Motion.standard) { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
    }

    private var loadMoreButton: some View {
        Button {
            model.loadMore()
        } label: {
            Label(
                L("加载更早的 \(model.hiddenCount) 条消息", "Load \(model.hiddenCount) earlier messages"),
                systemImage: "clock.arrow.circlepath"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.xs)
            .background(.fill.tertiary, in: Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.bottom, DS.Spacing.xl)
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
            onRetryTask: { state.perform(.retryTask($0)) },
            onJumpToTarget: { target in
                guard let resolved = model.revealAndResolveRowId(for: target) else { return }
                withAnimation(DS.Motion.standard) { proxy.scrollTo(resolved.rowId, anchor: .center) }
            }
        ) {
            iOSRow(row)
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
    private func iOSRow(_ row: TranscriptDisplayRow) -> some View {
        switch row.kind {
        case .userMessage(let prompt, let segments, _, _, _, let attributedTexts):
            UserMessageBubble(text: (segments?.hasContent == true ? segments?.plainText : nil) ?? prompt, attributedTexts: attributedTexts, chatFontSize: Self.chatFontSize)
        case .groupReply(_, _, let blocks, let fallbackText, let items, let imagePixelSizes, _):
            if let sender = senderBot(for: row) {
                GroupReplyBubble(bot: sender) {
                    if blocks.isEmpty {
                        Text(fallbackText)
                            .font(.system(size: Self.chatFontSize.bodyPointSize))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(alignment: .leading, spacing: MarkdownView.blockSpacing) {
                            ForEach(Array(MentionHighlight.apply(blocks, names: mirror.bots.map(\.name)).enumerated()), id: \.offset) { _, block in
                                MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: Self.chatFontSize)
                            }
                        }
                    }
                    if !items.isEmpty {
                        RemoteAttachmentList(items: items)
                    }
                }
                .textSelection(.enabled)
            }
        case .replyAttachments(_, let items, _, _):
            RemoteAttachmentList(items: items)
        case .replyActions(_, let taskId, let text, let date, _):
            ReplyActionBar(text: text, date: date) {
                if drafts.quoteReply(taskId: taskId, text: text, for: conversationId) { isComposerFocused = true }
            }
        case .a2uiSurface(let surfaceId):
            if let surface = mirror.surface(id: surfaceId) {
                InlineA2UISurfaceCard(surface: surface) { name, context, data in
                    state.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            EmptyView()
        }
    }

    private func thinkingRow(_ bot: Bot, startedAt: Date) -> some View {
        let status = mirror.status(of: bot)
        let isWaitingForUser = status.state == .blocked || !mirror.pendingBlockingSurfaces(for: bot).isEmpty
        let label = isWaitingForUser ? L("等待你确认", "Waiting for you") : status.thinkingLabel(agentName: mirror.agent(for: bot)?.name)
        return ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, DS.Spacing.section)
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
            HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                addMenu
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
                    ComposerSendButton(canSubmit: drafts.hasContent(for: conversationId) && !isSending, canStop: pending != nil) {
                        send(to: target)
                    } onStop: {
                        if let group = target.group {
                            state.perform(.stopConversation(group.id))
                        } else if let pending {
                            state.perform(.cancelTask(pending))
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
        }
        // Menu 标签默认染成 App 强调色（品牌色），中性玻璃按钮改回主前景色
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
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
        isSending = true
        Task {
            await state.sendDraft(to: target)
            isSending = false
        }
    }
}

/// 用户消息气泡：与 Mac 同一外观（userBubbleSurface），链接由行模型预先标注
private struct UserMessageBubble: View {
    let text: String
    let attributedTexts: [String: AttributedString]
    let chatFontSize: ChatFontSize

    var body: some View {
        Group {
            if let attributed = attributedTexts[text] {
                Text(attributed).tint(BrandTheme.onAccent)
            } else {
                Text(text)
            }
        }
        .font(.system(size: chatFontSize.bodyPointSize))
        .foregroundStyle(BrandTheme.onAccent)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .userBubbleSurface()
        .contextMenu {
            Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(text) }
        }
        .padding(.leading, DS.Bubble.sideInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// Agent 停下来等待处理：权限请求可直接允许 / 拒绝，单行提问可直接作答，其余引导到电脑上处理
private struct BlockedPanel: View {
    let prompt: BotBlockedPrompt?
    let message: String?
    /// 作答（nil 表示拒绝权限请求）
    let onAnswer: (String?) -> Void
    let onAllow: () -> Void

    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            Label(title, systemImage: "hand.raised.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            if let detail = prompt?.message ?? message, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            switch prompt?.kind {
            case .permission?:
                HStack {
                    Button(L("拒绝", "Deny"), role: .destructive) { onAnswer(nil) }
                        .buttonStyle(.bordered)
                    Spacer()
                    Button(L("允许", "Allow"), action: onAllow)
                        .buttonStyle(.borderedProminent)
                }
            case .question? where !(prompt?.message?.hasPrefix(HerdrCoreRuntime.mcpFormMessagePrefix) ?? false):
                HStack {
                    TextField(L("回答", "Answer"), text: $answer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(submit)
                    Button(L("发送", "Send"), action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            default:
                Text(L("需要在电脑上的终端里处理", "Handle this in the terminal on your computer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DS.Spacing.xxl)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }

    private var title: String {
        switch prompt?.kind {
        case .permission?: return L("请求权限", "Permission Request")
        case .question?: return L("需要回答", "Question")
        case .auth?: return L("需要登录", "Sign-in Required")
        default: return L("等待处理", "Needs Attention")
        }
    }

    private func submit() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAnswer(text)
        answer = ""
    }
}

/// 消息流的滚动状态：内容高度与是否停在底部附近
private struct TranscriptScrollState: Equatable {
    var contentHeight: CGFloat
    var isNearBottom: Bool
}
