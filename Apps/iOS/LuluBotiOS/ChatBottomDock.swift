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

    func requestFocus() {
        focusRevision &+= 1
    }

    func requestDismiss() {
        dismissRevision &+= 1
    }
}

/// 顶栏 Bot / 群聊胶囊按钮（独立子视图，只订阅顶栏所需的状态）
struct ChatHeaderCapsuleView: View {
    let mirror: EngineMirror
    let conversationId: String
    let onOpenDetail: () -> Void

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            Button(action: onOpenDetail) {
                content(for: target)
                    .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
                    .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
                    .frame(height: DS.Control.capsuleHeight)
                    .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func content(for target: ChatTarget) -> some View {
        switch target {
        case .bot(let bot):
            BotSessionHeader(
                bot: bot,
                status: mirror.status(of: bot),
                agentName: mirror.agent(for: bot)?.name,
                enabledScheduleCount: mirror.enabledScheduleCount(for: bot),
                scheduleAlertLevel: mirror.scheduleAlertLevel(for: bot),
                scheduleAlertSummary: mirror.scheduleAlertSummary(for: bot)
            )
        case .group(let group):
            GroupSessionHeader(
                group: group,
                members: mirror.members(of: group),
                busyCount: mirror.busyMembers(of: group).count
            )
        }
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
/// - 输入框本身零订阅 mirror.botActivities / botStatuses / tasks，思考态高频刷新不触碰文本框
struct ChatBottomDock: View {
    let session: EngineSession
    let conversationId: String
    let focusBridge: ChatComposerFocusBridge
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void
    let onHeightChange: (CGFloat) -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        if let target = mirror.target(for: conversationId) {
            ChatDockOverlayContainer(
                session: session,
                target: target,
                focusBridge: focusBridge,
                onPickPhotos: onPickPhotos,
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
        target.bot.flatMap { mirror.botStatuses[$0.id]?.state == .blocked ? $0 : nil }
    }

    @MainActor
    static func blockingSurfaces(mirror: EngineMirror, target: ChatTarget) -> [BotSurface] {
        mirror.members(of: target).flatMap(mirror.pendingBlockingSurfaces(for:))
    }

    @MainActor
    static func isCovered(mirror: EngineMirror, target: ChatTarget) -> Bool {
        blockedBot(mirror: mirror, target: target) != nil || !blockingSurfaces(mirror: mirror, target: target).isEmpty
    }
}

/// 仅负责判断阻断面板是否盖住输入框（不直接持有 TextField 绑定）
private struct ChatDockOverlayContainer: View {
    let session: EngineSession
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let blockedBot = ChatDockBlockingState.blockedBot(mirror: mirror, target: target)
        let blockingSurfaces = ChatDockBlockingState.blockingSurfaces(mirror: mirror, target: target)
        let isCovered = blockedBot != nil || !blockingSurfaces.isEmpty

        ZStack(alignment: .bottom) {
            ChatComposerContainer(
                session: session,
                target: target,
                focusBridge: focusBridge,
                onPickPhotos: onPickPhotos,
                onPickFiles: onPickFiles
            )
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)

            if let blockedBot {
                let terminalAction = mirror.sessionTerminalEntry(platform: .iOS).map { entry in
                    SessionTerminalAction(entry: entry) { session.openInRex(blockedBot) }
                }
                BlockedPromptDock(BlockedPromptCard(
                    bot: blockedBot,
                    prompt: mirror.botStatuses[blockedBot.id]?.blocked,
                    agentName: mirror.agent(for: blockedBot)?.name,
                    onRespond: { session.perform(.respondToPermission(blockedBot, allow: $0)) },
                    onAnswer: { session.perform(.answerBlocked(blockedBot, text: $0)) },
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
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void

    @State private var voice = ChatVoiceInput()

    var body: some View {
        // 不与输入胶囊共用 GlassEffectContainer，避免 Menu 展开时与输入框产生玻璃层穿透
        HStack(alignment: .bottom, spacing: DS.Control.composerAddButtonSpacing) {
            addMenu
                .zIndex(1)
            HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                ChatComposerInputHost(
                    drafts: session.drafts,
                    conversationId: target.id,
                    placeholder: L("发消息给 \(target.name)", "Message \(target.name)"),
                    focusBridge: focusBridge,
                    isTranscribing: session.transcribingConversationIds.contains(target.id),
                    onVoiceHold: { [session, voice, conversationId = target.id] event in
                        voice.handle(event, session: session, conversationId: conversationId)
                    }
                )
                ChatComposerActionButton(session: session, target: target, voice: voice)
                    .frame(height: DS.Control.capsuleHeight)
                    .padding(.trailing, DS.Control.composerButtonInset)
            }
            .frame(minHeight: DS.Control.capsuleHeight)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: DS.Control.capsuleHeight / 2))
        }
        // 录音浮层悬在输入区上方，不参与布局；画在玻璃容器之外
        .overlay(alignment: .top) {
            ChatVoiceRecordingHUD(voice: voice)
                .alignmentGuide(.top) { $0[.bottom] + DS.Spacing.md }
        }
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
            onTapToken: handleTokenTap,
            onPasteImage: handlePasteImage,
            isTranscribing: isTranscribing,
            onVoiceHold: onVoiceHold
        )
        .opacity(isTranscribing ? 0 : 1)
        .overlay {
            if isTranscribing { ChatVoiceTranscribingLabel() }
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

            let attachment = ContextAttachment(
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
    let target: ChatTarget
    let voice: ChatVoiceInput

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }
    private var conversationId: String { target.id }

    var body: some View {
        let pending = mirror.tasks(for: conversationId).last { $0.status.isPending }
        let isSending = session.sendingConversationIds.contains(conversationId)
        let canSubmit = drafts.hasContent(for: conversationId) && !isSending
        let kind = ComposerActionResolver.kind(
            canSubmit: canSubmit,
            canStop: pending != nil,
            isSending: isSending,
            canTranscribeVoice: session.canTranscribeVoice
        )
        if kind == .voice {
            // 空草稿、无进行中任务且语音可用：发送箭头换成按住说话
            ChatVoiceHoldButton(size: DS.Control.composerButtonSize) { event in
                voice.handle(event, session: session, conversationId: conversationId)
            }
        } else {
            ComposerSendButton(canSubmit: canSubmit, canStop: pending != nil, isSending: isSending) {
                ConversationShortcuts.donate(target, mirror: mirror)
                Task { await session.submitDraft(to: target) }
            } onStop: {
                if let group = target.group {
                    session.perform(.stopConversation(group.id))
                } else if let pending {
                    session.perform(.cancelTask(pending))
                }
            }
        }
    }
}

/// 按住说话按钮：外观同停止按钮（玻璃圆形、主前景色）；按住录音、松手识别，移出圆形后松手即取消
private struct ChatVoiceHoldButton: View {
    let size: CGFloat
    let onEvent: (VoiceHoldEvent) -> Void

    @State private var isHolding = false

    var body: some View {
        Image(systemName: "waveform")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isHolding {
                            isHolding = true
                            onEvent(.began)
                        }
                        onEvent(.moved(isInside: Self.contains(value.location, size: size)))
                    }
                    .onEnded { _ in
                        isHolding = false
                        onEvent(.ended)
                    }
            )
            .accessibilityLabel(L("按住说话", "Hold to Talk"))
    }

    /// 手势坐标是否仍落在圆形按钮内（移出后松手即取消）
    private static func contains(_ location: CGPoint, size: CGFloat) -> Bool {
        let radius = size / 2
        let dx = location.x - radius
        let dy = location.y - radius
        return dx * dx + dy * dy <= radius * radius
    }
}


