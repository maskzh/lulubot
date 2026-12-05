import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 与单个 Bot 的对话：行模型（BotConversationModel）与行渲染（TranscriptRowBody）与 Mac 共用，
/// 这里只放 iOS 的滚动容器、用户消息与附件 / 卡片的占位、等待处理面板和输入框
struct ChatView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    let botId: String

    @State private var model: BotConversationModel
    @State private var draft = ""
    @State private var isSending = false
    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []
    /// 是否停在消息流底部附近
    @State private var isNearBottom = true
    /// 正在快速查看的文件（已从 server 下载到本机）
    @State private var previewURL: URL?

    /// 对话正文字号：取与 Mac 默认相同的档位（字号设置只在 Mac 上提供）
    static let chatFontSize: ChatFontSize = .medium
    /// 输入框文字左边距（与 Mac 输入框 14pt 同比）
    private static let composerTextLeading: CGFloat = 14 * DS.platformScale
    /// 输入框文字与发送按钮间距（与 Mac 输入框 6pt 同比）
    private static let composerSpacing: CGFloat = 6 * DS.platformScale
    /// 距底部多少以内算停在底部
    private static let nearBottomThreshold: CGFloat = 80
    /// 消息流底部锚点
    private static let bottomAnchor = "bottom"
    /// 思考态与面板行的 ID
    private static let thinkingRowId = "__thinking__"

    init(state: MobileState, session: EngineSession, botId: String) {
        self.state = state
        self.session = session
        self.botId = botId
        // 文件都在 server 上，与 Mac 远程模式一致视为存在，用到时再下载
        let model = BotConversationModel(botId: botId, fileExists: RemoteFiles.exists)
        model.invalidateLocalizedCache(chatFontSize: Self.chatFontSize)
        _model = State(initialValue: model)
    }

    private var mirror: EngineMirror { session.mirror }
    private var bot: Bot? { mirror.bots.first { $0.id == botId } }

    var body: some View {
        if let bot {
            conversation(bot)
                .onAppear { syncModel(bot) }
                .onChange(of: mirror.tasks(for: botId)) { model.update(tasks: $1) }
                .onChange(of: mirror.surfaces(for: botId)) { model.update(surfaces: $1) }
        } else {
            ContentUnavailableView(L("Bot 已删除", "Bot Deleted"), systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private func syncModel(_ bot: Bot) {
        model.update(tasks: mirror.tasks(for: botId))
        model.update(surfaces: mirror.surfaces(for: botId))
    }

    private func conversation(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if model.hiddenCount > 0 {
                        loadMoreButton
                    }
                    ForEach(model.displayRows) { row in
                        rowView(row, proxy: proxy)
                            .id(row.id)
                    }
                    if let startedAt = model.pendingStartDate {
                        thinkingRow(bot, status: status, startedAt: startedAt)
                            .id(Self.thinkingRowId)
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.top, DS.Spacing.md)
            }
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - Self.nearBottomThreshold
            } action: { _, near in
                isNearBottom = near
            }
            // 远程图片下载完成后行高变大：原本在底部就继续贴住底部
            .onChange(of: RemoteFiles.shared.revision) {
                if isNearBottom { scrollToBottom(proxy) }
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
                if status.state == .blocked {
                    BlockedPanel(prompt: status.blocked, message: status.message) { answer in
                        state.perform(answer.map { .answerBlocked(bot, text: $0) } ?? .respondToPermission(bot, allow: false))
                    } onAllow: {
                        state.perform(.respondToPermission(bot, allow: true))
                    }
                } else if !mirror.pendingBlockingSurfaces(for: bot).isEmpty {
                    notice(L("有一张卡片等待作答，请在电脑上的鹿鹿里处理", "A card is waiting for your answer in LuluBot on your computer"), systemImage: "rectangle.and.pencil.and.ellipsis")
                }
                composer(bot)
            }
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.bottom, DS.Spacing.md)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                BotSessionHeader(
                    bot: bot,
                    status: status,
                    agentName: mirror.agent(for: bot)?.name,
                    activeSubagentCount: mirror.subagents(for: bot).count
                )
                .padding(.horizontal, DS.Spacing.lg)
                .frame(height: DS.Control.capsuleHeight)
                .glassEffect(.regular, in: .capsule)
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
            .padding(.vertical, 5)
            .background(.fill.tertiary, in: Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 14)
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

    /// iOS 版本的平台行：用户消息、附件（从 server 下载）与交互卡片（引导到电脑查看）
    @ViewBuilder
    private func iOSRow(_ row: TranscriptDisplayRow) -> some View {
        switch row.kind {
        case .userMessage(let prompt, let segments, _, _, _, let attributedTexts):
            UserMessageBubble(text: (segments?.hasContent == true ? segments?.plainText : nil) ?? prompt, attributedTexts: attributedTexts, chatFontSize: Self.chatFontSize)
        case .replyAttachments(_, let items, _, _):
            RemoteAttachmentList(items: items)
        case .replyActions:
            Color.clear.frame(height: ReplyActionBarStyle.iconBoxSize)
        case .a2uiSurface:
            caption(L("交互卡片，请在电脑上查看", "Interactive card; view it on your computer"), systemImage: "rectangle.on.rectangle")
        default:
            EmptyView()
        }
    }

    private func thinkingRow(_ bot: Bot, status: BotRuntimeStatus, startedAt: Date) -> some View {
        let isWaitingForUser = status.state == .blocked || !mirror.pendingBlockingSurfaces(for: bot).isEmpty
        let label = isWaitingForUser ? L("等待你确认", "Waiting for you") : status.thinkingLabel(agentName: mirror.agent(for: bot)?.name)
        return ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, DS.Spacing.section)
    }

    private func caption(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    /// 与 Mac 输入框同一几何：玻璃胶囊（单行高 = capsuleHeight）+ 右侧发送 / 停止按钮，上下右边距一致
    private func composer(_ bot: Bot) -> some View {
        let pending = mirror.tasks(for: botId).last { $0.status.isPending }
        let canSend = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
        return HStack(alignment: .bottom, spacing: Self.composerSpacing) {
            TextField(L("发消息给 \(bot.name)", "Message \(bot.name)"), text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .padding(.vertical, DS.Control.composerButtonInset)
                .frame(minHeight: DS.Control.capsuleHeight)
                .padding(.leading, Self.composerTextLeading)
            ComposerSendButton(canSubmit: canSend, canStop: pending != nil) {
                send(to: bot)
            } onStop: {
                if let pending { state.perform(.cancelTask(pending)) }
            }
            .frame(height: DS.Control.capsuleHeight)
            .padding(.trailing, DS.Control.composerButtonInset)
        }
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: DS.Control.capsuleHeight / 2))
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Spacing.xl)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }

    private func send(to bot: Bot) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSending = true
        draft = ""
        Task {
            if !(await state.send(text, to: bot)) { draft = text }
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
        .padding(.leading, UserBubbleStyle.leadingInset)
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
