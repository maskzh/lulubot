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
                    .padding(.horizontal, DS.Spacing.lg)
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
/// - 阻断卡片层、@ 菜单层、草稿胶囊层、纯文本输入框、发送/停止按钮各自拆分为独立子视图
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

/// 仅负责判断阻断面板是否盖住输入框（不直接持有 TextField 绑定）
private struct ChatDockOverlayContainer: View {
    let session: EngineSession
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let blockedBot = target.bot.flatMap { mirror.botStatuses[$0.id]?.state == .blocked ? $0 : nil }
        let blockingSurfaces = mirror.members(of: target).flatMap(mirror.pendingBlockingSurfaces(for:))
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

/// 底部输入主体：@ 菜单 + 胶囊条 + 「+」按钮 + 输入胶囊
private struct ChatComposerContainer: View {
    let session: EngineSession
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            ChatMentionMenuSection(session: session, target: target, focusBridge: focusBridge)
            ChatTokenChipsSection(session: session, conversationId: target.id)
            // 不与输入胶囊共用 GlassEffectContainer，避免 Menu 展开时与输入框产生玻璃层穿透
            HStack(alignment: .bottom, spacing: DS.Control.composerAddButtonSpacing) {
                addMenu
                    .zIndex(1)
                HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                    ChatComposerTextField(
                        drafts: session.drafts,
                        conversationId: target.id,
                        placeholder: L("发消息给 \(target.name)", "Message \(target.name)"),
                        focusBridge: focusBridge
                    )
                    ChatComposerActionButton(session: session, target: target)
                        .frame(height: DS.Control.capsuleHeight)
                        .padding(.trailing, DS.Control.composerButtonInset)
                }
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: DS.Control.capsuleHeight / 2))
            }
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

/// 独立文本框：只订阅本会话纯文本与焦点信号，完全隔离引擎运行态与发送按钮状态变化
private struct ChatComposerTextField: View {
    let drafts: ComposerDrafts
    let conversationId: String
    let placeholder: String
    let focusBridge: ChatComposerFocusBridge

    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: Binding(
            get: { drafts.editableText(for: conversationId) },
            set: { drafts.setEditableText($0, for: conversationId) }
        ), axis: .vertical)
            .focused($isFocused)
            .lineLimit(1...6)
            .padding(.vertical, DS.Control.composerButtonInset)
            .frame(minHeight: DS.Control.capsuleHeight)
            .padding(.leading, DS.Control.composerTextInset)
            .onChange(of: isFocused) { _, focused in
                focusBridge.isFocused = focused
            }
            .onChange(of: focusBridge.focusRevision) { _, _ in
                isFocused = true
            }
            .onChange(of: focusBridge.dismissRevision) { _, _ in
                isFocused = false
            }
    }
}

/// 独立发送 / 停止按钮：隔离 pending 与 sending 状态订阅，切换时不触发同排 TextField 重建
private struct ChatComposerActionButton: View {
    let session: EngineSession
    let target: ChatTarget

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }
    private var conversationId: String { target.id }

    var body: some View {
        let pending = mirror.tasks(for: conversationId).last { $0.status.isPending }
        let isSending = session.sendingConversationIds.contains(conversationId)
        let canSubmit = drafts.hasContent(for: conversationId) && !isSending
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

/// 独立 @ 菜单层
private struct ChatMentionMenuSection: View {
    let session: EngineSession
    let target: ChatTarget
    let focusBridge: ChatComposerFocusBridge

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        let mentionQuery = focusBridge.isFocused ? drafts.draft(for: target.id).activeMentionQuery?.query : nil
        Group {
            if let mentionQuery {
                MentionMenuView(
                    items: MentionParser.filter(mirror.mentionCatalog(for: target), query: mentionQuery),
                    bots: mirror.bots,
                    selectedIndex: nil,
                    scrollRevision: 0,
                    onHover: { _ in },
                    onSelect: { drafts.insertInlineToken(InlineToken.fromMention($0), replacingActiveQuery: true, for: target.id) }
                )
            }
        }
        .animation(DS.Motion.quick, value: mentionQuery != nil)
    }
}

/// 草稿里的胶囊（引用、选中文字、附件、链接、@）：点附件原生预览、点链接浏览器打开、点引用/选区弹原文浮层，点 × 移除并清理载荷
private struct ChatTokenChipsSection: View {
    let session: EngineSession
    let conversationId: String

    /// 发送/上传进行中时移除图标的弱化不透明度
    private static let disabledRemoveOpacity: Double = 0.35

    @State private var presentedTokenDetail: InlineToken?
    @Environment(\.openURL) private var openURL

    private var drafts: ComposerDrafts { session.drafts }

    var body: some View {
        let tokens = drafts.draft(for: conversationId).segments.inlineTokens
        let isSending = session.sendingConversationIds.contains(conversationId)
        if !tokens.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Spacing.sm) {
                    ForEach(tokens) { token in
                        HStack(spacing: 0) {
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
                                    .opacity(isSending ? Self.disabledRemoveOpacity : 1)
                                    .frame(
                                        minWidth: DS.Control.composerChipRemoveWidth,
                                        minHeight: DS.Control.composerChipMinHeight
                                    )
                                    .padding(.trailing, DS.Spacing.sm)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isSending)
                            .accessibilityLabel(L("移除", "Remove"))
                        }
                        .font(.subheadline)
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
    }

    private func tokenChipLabel(_ token: InlineToken) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: token.symbol)
                .foregroundStyle(DS.SemanticColor.color(for: token.kind))
            Text(token.title)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.leading, DS.Spacing.lg)
        .padding(.trailing, DS.Spacing.xs)
        .frame(minHeight: DS.Control.composerChipMinHeight)
        .contentShape(Rectangle())
    }
}
