import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 输入框聚焦与失焦信号（隔离在独立状态对象内，避免把 @FocusState 抬到外层容器引发整页重算）
@MainActor
@Observable
final class ChatComposerFocusBridge {
    /// 递增时聚焦输入框（如右滑引用回复后）
    private(set) var focusRevision: UInt64 = 0
    /// 递增时收起键盘
    private(set) var dismissRevision: UInt64 = 0
    /// 当前是否聚焦（用于控制 @ 菜单显示）
    var isFocused = false
    /// 输入框编辑器代理：供 `@` 浮层在光标处精准插入胶囊
    @ObservationIgnored let mentionEditor = MentionEditorProxy()

    func requestFocus() {
        focusRevision &+= 1
    }

    func requestDismiss() {
        dismissRevision &+= 1
    }
}

/// 顶栏会话标题的共享手势参数
enum SessionHeaderGestureMetrics {
    /// 长按弹出话题列表的触发时长（秒）
    static let longPressDuration: TimeInterval = 0.45
}

/// 顶栏会话标题胶囊（独立子视图，只订阅顶栏所需的状态）；短按打开 Bot 详情，私聊长按弹出话题列表
struct ChatHeaderTitleView: View {
    let mirror: EngineMirror
    let conversationId: String
    /// 标题可用最大宽度（由导航栏宽度扣除左右按钮安全区得出）
    let maxWidth: CGFloat
    let onOpenDetail: () -> Void
    /// 话题列表入口仅私聊提供，项目/系统后台话题传 nil
    let onOpenThreads: (() -> Void)?

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            // 玻璃直接包住内容与同心边距，外层固定宽度居中：无论短标题还是标点处截断的长标题，胶囊都严格贴合内容
            applyThreadAction(
                content(for: target)
                    .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
                    .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
                    .frame(height: DS.Control.capsuleHeight)
                    .contentShape(.capsule)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .frame(width: maxWidth > 0 ? maxWidth : nil, alignment: .center)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(.default) { onOpenDetail() }
            )
        }
    }

    @ViewBuilder
    private func applyThreadAction<Content: View>(_ content: Content) -> some View {
        if let onOpenThreads {
            content.accessibilityAction(named: Text(L("会话列表", "Sessions"))) { onOpenThreads() }
        } else {
            content
        }
    }

    private func content(for target: ChatTarget) -> some View {
        let threadItems = ThreadSwitcherPresentation(mirror: mirror, bot: target.bot, threadId: conversationId).items
        return BotSessionHeader(
            bot: target.bot,
            status: mirror.status(of: target.thread, bot: target.bot),
            agent: mirror.agent(for: target.bot),
            threadTitle: target.thread.isDefault ? nil : target.thread.title,
            modelSummary: mirror.modelSummary(for: target.bot),
            enabledScheduleCount: mirror.enabledScheduleCount(for: target.bot),
            scheduleAlertLevel: mirror.scheduleAlertLevel(for: target.bot),
            scheduleAlertSummary: mirror.scheduleAlertSummary(for: target.bot),
            openThreadCount: threadItems.count,
            hasOtherThreadActivity: threadItems.contains {
                $0.thread.id != target.thread.id && ($0.isBusy || $0.unreadCount > 0)
            }
        )
    }
}

/// 「回到底部」按钮的隔离宿主状态：仅跨越远离阈值时更新，绝不联动聊天列表或输入区
@MainActor
@Observable
final class ChatScrollAwayState {
    var isAway = false
}

/// 「回到底部」浮层按钮宿主视图（隔离观察远离态与本会话未读数）
struct ChatJumpToBottomHostView: View {
    let mirror: EngineMirror
    let conversationId: String
    let scrollAway: ChatScrollAwayState
    let onTap: () -> Void

    var body: some View {
        let unreadCount = scrollAway.isAway ? mirror.unreadCount(for: conversationId) : 0
        TranscriptJumpToBottomButton(isVisible: scrollAway.isAway, unreadCount: unreadCount, onTap: onTap)
    }
}

/// 底部输入区与等待处理浮层（挂载在原生 UIViewController 的 keyboardLayoutGuide 上，与键盘帧同步）：
/// - 阻断卡片层、内联富文本输入框、发送/停止按钮各自拆分为独立子视图
/// - `@` 提及候选弹窗由 `ChatMentionOverlayController` 承载在高于 UINavigationBar 的顶层容器，避免被顶栏遮挡且不撑高底栏
/// - 输入框本身零订阅 mirror.threadActivities / threadStatuses / tasks，思考态高频刷新不触碰文本框
struct ChatBottomDock: View {
    let session: EngineSession
    let serverId: String
    let conversationId: String
    let focusBridge: ChatComposerFocusBridge
    let voice: VoiceInputController
    let onPickPhotos: () -> Void
    let onTakePhoto: () -> Void
    let onPickFiles: () -> Void
    let onHeightChange: (CGFloat) -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            ChatDockOverlayContainer(
                session: session,
                serverId: serverId,
                target: target,
                focusBridge: focusBridge,
                voice: voice,
                onPickPhotos: onPickPhotos,
                onTakePhoto: onTakePhoto,
                onPickFiles: onPickFiles
            )
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.bottom, DS.Spacing.md)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        }
    }
}

/// 统一判断底部输入框是否正被权限授权/提问阻断浮层覆盖（供输入区与顶层 `@` 菜单共用）
enum ChatDockBlockingState {
    @MainActor
    static func blockedBot(mirror: EngineMirror, target: ChatTarget) -> Bot? {
        mirror.status(ofThread: target.id).state == .blocked ? target.bot : nil
    }

    @MainActor
    static func blockingSurfaces(mirror: EngineMirror, target: ChatTarget) -> [BotSurface] {
        mirror.pendingBlockingSurfaces(forThread: target.id)
    }

    @MainActor
    static func isCovered(mirror: EngineMirror, target: ChatTarget) -> Bool {
        blockedBot(mirror: mirror, target: target) != nil || !blockingSurfaces(mirror: mirror, target: target).isEmpty
    }
}

/// 仅负责判断阻断面板是否盖住输入框（不直接持有 TextField 绑定）
private struct ChatDockOverlayContainer: View {
    let session: EngineSession
    let serverId: String
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let voice: VoiceInputController
    let onPickPhotos: () -> Void
    let onTakePhoto: () -> Void
    let onPickFiles: () -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let blockedBot = ChatDockBlockingState.blockedBot(mirror: mirror, target: target)
        let blockingSurfaces = ChatDockBlockingState.blockingSurfaces(mirror: mirror, target: target)
        let isCovered = blockedBot != nil || !blockingSurfaces.isEmpty

        ZStack(alignment: .bottom) {
            ChatComposerContainer(
                session: session,
                serverId: serverId,
                target: target,
                focusBridge: focusBridge,
                voice: voice,
                onPickPhotos: onPickPhotos,
                onTakePhoto: onTakePhoto,
                onPickFiles: onPickFiles
            )
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)

            if let blockedBot {
                let terminalAction = mirror.sessionTerminalEntry(platform: .iOS).map { entry in
                    SessionTerminalAction(entry: entry) { session.openInRex(blockedBot, threadId: target.id) }
                }
                BlockedPromptDock(BlockedPromptCard(
                    bot: blockedBot,
                    prompt: mirror.status(ofThread: target.id).blocked,
                    agentName: mirror.agent(for: blockedBot)?.name,
                    onRespond: { session.perform(.respondToPermission(threadId: target.id, allow: $0)) },
                    onAnswer: { session.perform(.answerBlocked(threadId: target.id, text: $0)) },
                    terminalAction: terminalAction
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
    }
}

/// 底部输入主体：「+」按钮 + 内联富文本输入胶囊
private struct ChatComposerContainer: View {
    let session: EngineSession
    let serverId: String
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let voice: VoiceInputController
    let onPickPhotos: () -> Void
    let onTakePhoto: () -> Void
    let onPickFiles: () -> Void

    var body: some View {
        // 融合距离等于两者间距：静止时分开，按压放大时才粘连
        GlassEffectContainer(spacing: DS.Control.composerAddButtonSpacing) {
            HStack(alignment: .bottom, spacing: DS.Control.composerAddButtonSpacing) {
                ComposerAddMenu(onPickPhotos: onPickPhotos, onTakePhoto: onTakePhoto, onPickFiles: onPickFiles)
                    .frame(width: DS.Control.capsuleHeight, height: DS.Control.capsuleHeight)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .zIndex(1)
                HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                    ChatComposerInputHost(
                        drafts: session.drafts,
                        conversationId: target.id,
                        placeholder: L("发消息给 \(target.bot.name)", "Message \(target.bot.name)"),
                        focusBridge: focusBridge,
                        isTranscribing: session.transcribingConversationIds.contains(target.id),
                        onVoiceHold: { [session, serverId, voice, target] event in
                            voice.handle(event, session: session, conversationId: target.id) {
                                ConversationShortcuts.donate(target, serverId: serverId, remoteFiles: session.remoteFiles)
                                await session.submitDraft(to: target)
                            }
                        }
                    )
                    ChatComposerActionButton(session: session, serverId: serverId, target: target, voice: voice)
                        .frame(height: DS.Control.capsuleHeight)
                        .padding(.trailing, DS.Control.composerButtonInset)
                        // 发送按钮优先占用固定宽度，防止超长内联胶囊撑宽输入框时被挤压
                        .layoutPriority(1)
                }
                .frame(minHeight: DS.Control.capsuleHeight)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: DS.Control.capsuleHeight / 2))
            }
        }
    }
}

/// 「+」菜单用 UIKit 按钮承载：SwiftUI 的 Menu 每逢视图更新都会刷新展开中的菜单，替换掉正被按住的菜单项，
/// 会话运行中（输入栏频繁更新）点选项松手时就会失效；UIKit 菜单只在创建时设置一次
private struct ComposerAddMenu: UIViewRepresentable {
    let onPickPhotos: () -> Void
    let onTakePhoto: () -> Void
    let onPickFiles: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let symbol = UIImage.SymbolConfiguration(textStyle: .body).applying(UIImage.SymbolConfiguration(weight: .semibold))
        button.setImage(UIImage(systemName: "plus", withConfiguration: symbol), for: .normal)
        button.tintColor = .label
        button.showsMenuAsPrimaryAction = true
        // 底部按钮向上展开的 UIMenu 会按倒序展示，数组首项落在最底部（视觉最后一项）
        button.menu = NativeMenuBuilder.uiMenu(MenuModel(elements: [
            .action(title: L("拍照", "Camera"), icon: .systemImage("camera")) { [onTakePhoto] in onTakePhoto() },
            .action(title: L("照片", "Photos"), icon: .systemImage("photo.on.rectangle")) { [onPickPhotos] in onPickPhotos() },
            .action(title: L("文件", "Files"), icon: .systemImage("doc")) { [onPickFiles] in onPickFiles() }
        ]))
        button.accessibilityLabel = L("添加内容", "Add Content")
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {}
}

/// 独立内联富文本输入宿主：只订阅本会话草稿与焦点信号，完全隔离引擎运行态与发送按钮状态变化
private struct ChatComposerInputHost: View {
    let drafts: ComposerDrafts
    let conversationId: String
    let placeholder: String
    let focusBridge: ChatComposerFocusBridge
    let isTranscribing: Bool
    let onVoiceHold: (VoiceHoldEvent) -> Void

    @State private var textHeight: CGFloat = ChatComposerTextView.preferredMinTotalHeight
    @State private var presentedTokenDetail: InlineToken?
    @Environment(\.openURL) private var openURL

    var body: some View {
        let minTextHeight = ChatComposerTextView.preferredMinTotalHeight
        let displayedTextHeight = max(textHeight, minTextHeight)

        ChatComposerTextView(
            draft: drafts.draft(for: conversationId),
            measuredHeight: $textHeight,
            placeholder: placeholder,
            focusBridge: focusBridge,
            onSegmentsChanged: { segments in
                drafts.syncFromEditor(segments, for: conversationId)
            },
            onMentionQueryChanged: { match in
                drafts.updateActiveMentionQuery(match, for: conversationId)
            },
            onTapToken: handleTokenTap,
            onPasteImage: handlePasteImage,
            isTranscribing: isTranscribing,
            onVoiceHold: onVoiceHold
        )
        .opacity(isTranscribing ? 0 : 1)
        .overlay {
            if isTranscribing { VoiceTranscribingLabel() }
        }
        .frame(maxWidth: .infinity)
        .frame(height: displayedTextHeight)
        .textDetailPopover(token: $presentedTokenDetail)
    }

    private func handleTokenTap(_ token: InlineToken, rect: CGRect) {
        if let url = token.openURL {
            if url.isFileURL {
                RemoteMedia.previewLocal(url, displayName: token.title)
            } else {
                openURL(url)
            }
        } else if token.previewableDetailText != nil {
            presentedTokenDetail = token
        }
    }

    private func handlePasteImage(_ image: UIImage) -> Bool {
        guard let rawData = image.pngData() else { return false }
        let targetId = conversationId
        let drafts = drafts
        Task.detached(priority: .userInitiated) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LuluBotUploads", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let optimized = ImageUploadOptimizer.optimize(
                data: rawData,
                originalExtension: "png",
                policy: .photoPickerPolicy
            )
            let dataToWrite = optimized?.data ?? rawData
            let ext = optimized?.fileExtension ?? "png"
            let destination = directory.appendingPathComponent("pasted.\(ext)")
            guard (try? dataToWrite.write(to: destination, options: .atomic)) != nil else { return }

            let attachment = AttachmentItem(
                kind: .image,
                displayName: destination.lastPathComponent,
                pathOrURL: destination.path,
                isTemporary: true
            )
            await MainActor.run {
                drafts.addAttachment(attachment, for: targetId)
            }
        }
        return true
    }
}

/// 独立发送 / 停止 / 语音按钮：隔离 pending 与 sending 状态订阅，切换时不触发同排 TextField 重建
private struct ChatComposerActionButton: View {
    let session: EngineSession
    let serverId: String
    let target: ChatTarget
    let voice: VoiceInputController

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }
    private var conversationId: String { target.id }

    var body: some View {
        let pending = mirror.tasks(for: conversationId).last { $0.status.isPending }
        let isSending = session.sendingConversationIds.contains(conversationId)
            || session.transcribingConversationIds.contains(conversationId)
        let canSubmit = drafts.hasContent(for: conversationId) && !isSending
        let kind = ComposerActionResolver.kind(
            canSubmit: canSubmit,
            canStop: pending != nil,
            isSending: isSending,
            canTranscribeVoice: session.canTranscribeVoice
        )
        let isRecording = voice.isRecording(conversationId)
        // 立即发送菜单：有进行中任务时提供（副标题按 Agent 区分）
        let sendNowHint = pending != nil ? mirror.agent(for: target.bot)?.integration.sendNowHint : nil
        if isRecording || kind == .voice {
            // 空草稿、无进行中任务且语音可用：发送箭头换成语音按钮（点一下开始，再点一下结束；录音中保持红色）
            VoiceToggleButton(size: DS.Control.composerButtonSize, isRecording: isRecording) {
                voice.toggle(session: session, conversationId: conversationId)
            }
        } else {
            ComposerSendButton(
                canSubmit: canSubmit,
                canStop: pending != nil,
                isSending: isSending,
                sendNowHint: sendNowHint,
                onSubmit: {
                    ConversationShortcuts.donate(target, serverId: serverId, remoteFiles: session.remoteFiles)
                    Task { await session.submitDraft(to: target) }
                },
                onSubmitNow: {
                    ConversationShortcuts.donate(target, serverId: serverId, remoteFiles: session.remoteFiles)
                    Task { await session.submitDraft(to: target, sendNow: true) }
                }
            ) {
                if let pending {
                    session.perform(.cancelTask(pending))
                }
            }
        }
    }
}



