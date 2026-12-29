import AppKit
import LuluBotClient
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 对话流的共享渲染件：链接打开、文件操作环境、单行视图与跳转脉冲（列表本体见 `TranscriptTableController`）
enum ChatTranscriptView {

    /// 按连接生成的 Mac 文件操作环境（打开 / 在访达中显示都走该连接的远程文件管理器）
    @MainActor
    static func fileLocationActions(remoteFiles: RemoteFiles) -> FileLocationActions {
        FileLocationActions(
            open: { remoteFiles.open($0) },
            reveal: { remoteFiles.reveal($0) }
        )
    }

    /// 构造与 AppState 和所属连接绑定的稳定 OpenURLAction（外层容器按生命周期只创建一次并注入 Environment）
    @MainActor
    static func makeOpenURLAction(state: AppState, connection: MacConnection) -> OpenURLAction {
        OpenURLAction { url in
            handleOpenURL(url, state: state, connection: connection)
        }
    }

    /// 统一处理对话流中的链接点击：制品按 kind 分派预览，file:// 走 Quick Look / Finder，其余交系统默认打开
    @MainActor
    private static func handleOpenURL(_ url: URL, state: AppState, connection: MacConnection) -> OpenURLAction.Result {
        let remoteFiles = connection.session.remoteFiles
        if let artifact = ArtifactReference.parse(url) {
            openArtifact(artifact, connection: connection)
            return .handled
        }
        guard url.isFileURL else {
            // 原生正文视图直接调用本 action，返回 .systemAction 没有系统兜底，要自己打开
            NSWorkspace.shared.open(url)
            return .handled
        }
        if remoteFiles.isRemote {
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            QuickLookPresenter.shared.preview(url: url, remoteFiles: remoteFiles) {
                connection.session.toast = L("「\(name)」不存在或已清理", "\"\(name)\" no longer exists")
            }
            return .handled
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            connection.session.toast = L("「\(name)」不存在或已移动", "\"\(name)\" does not exist or was moved")
            return .handled
        }
        if isDirectory.boolValue {
            NSWorkspace.shared.open(url)
        } else {
            QuickLookPresenter.shared.preview(url: url, remoteFiles: remoteFiles)
        }
        return .handled
    }

    /// 制品点击按 kind 分派：网页走沙箱预览窗，图片 / 视频 / 未知类型下载到缓存后交给 Quick Look
    @MainActor
    static func openArtifact(_ reference: ArtifactReference, connection: MacConnection) {
        let session = connection.session
        let meta = session.mirror.artifact(id: reference.id)
        switch ArtifactPresentation(kind: meta?.kind ?? "") {
        case .web:
            let target = reference.assetPath == nil ? (meta?.webReference(version: reference.version) ?? reference) : reference
            guard let url = session.resolveArtifactHTTPURL(for: target) else {
                session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
                return
            }
            ArtifactWebWindowController.shared.open(reference: target, url: url)
        case .image, .video, .file:
            let target = resolvedFileReference(reference, meta: meta)
            guard let url = session.resolveArtifactHTTPURL(for: target) else {
                session.toast = L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable")
                return
            }
            let title = meta?.title ?? reference.id
            let serverId = connection.id
            Task { @MainActor in
                guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else {
                    session.toast = L("无法打开「\(title)」", "Can't open \"\(title)\"")
                    return
                }
                QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
            }
        }
    }

    /// 解析制品资源引用：显式带资源路径时原样使用，否则优先取当前版本入口文件
    static func resolvedFileReference(_ reference: ArtifactReference, meta: ArtifactMeta?) -> ArtifactReference {
        if reference.assetPath != nil { return reference }
        if let fileRef = meta?.fileReference(version: reference.version) { return fileRef }
        return reference
    }
}

/// 空对话页：头像、名字与开场提示
struct TranscriptEmptyState: View {
    let state: AppState
    let connection: MacConnection
    let target: ChatTarget

    /// 空对话页头像直径
    private static let avatarSize: CGFloat = DS.Avatar.empty
    /// 斑点装饰区域相对头像的倍数
    private static let spotsScale: CGFloat = 3

    var body: some View {
        ContentUnavailableView {
            VStack(spacing: DS.Spacing.lg) {
                BotAvatar(bot: target.bot, size: Self.avatarSize)
                    .background { FawnSpots().frame(width: Self.avatarSize * Self.spotsScale, height: Self.avatarSize * Self.spotsScale) }
                Text(target.bot.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        } description: {
            Text(target.bot.summary ?? L("输入消息开始对话，按 @ 可调用工具与上下文", "Type a message to start chatting. Press @ for tools and context."))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 扁平单行渲染（完全脱离 AppState，顶层 Equatable 隔离）

struct FlatTranscriptRowView: View, Equatable {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    /// 内联 A2UI 卡片数据（仅 `.a2uiSurface` 行有）
    let surface: BotSurface?
    /// 历史归档卡片只读渲染
    let isSurfaceReadOnly: Bool
    let language: ResolvedLanguage
    let chatFontSize: ChatFontSize
    let isRowExpanded: Bool
    let hoverTracker: ReplyHoverTracker
    let highlightTracker: JumpHighlightTracker
    let onToggleRowExpanded: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onQuoteMessage: (String, QuotedMessage.Source, String?, String) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let onMissingFile: (String) -> Void
    let onSurfaceAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    nonisolated static func == (lhs: FlatTranscriptRowView, rhs: FlatTranscriptRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.senderBot == rhs.senderBot
            && lhs.surface == rhs.surface
            && lhs.isSurfaceReadOnly == rhs.isSurfaceReadOnly
            && lhs.language == rhs.language
            && lhs.chatFontSize == rhs.chatFontSize
            && lhs.isRowExpanded == rhs.isRowExpanded
    }

    private var pulseStyle: TranscriptJumpPulseModifier.Style {
        if case .userMessage = row.kind {
            return .userBubble
        }
        return .leadingMessage
    }

    var body: some View {
        // 属于某条回复的扁平行携带统一 replyId，把悬停热区覆盖到含上下留白的整行，跨块移动零缝隙
        if let replyId = row.kind.replyId {
            rowBody
                .modifier(
                    TranscriptJumpPulseModifier(
                        rowId: row.id,
                        replyId: replyId,
                        style: pulseStyle,
                        tracker: highlightTracker
                    )
                )
                .transcriptRowSpacing(row)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hoverTracker.setHovering($0, rowId: row.id, replyId: replyId) }
        } else {
            rowBody
                .modifier(
                    TranscriptJumpPulseModifier(
                        rowId: row.id,
                        replyId: nil,
                        style: pulseStyle,
                        tracker: highlightTracker
                    )
                )
                .transcriptRowSpacing(row)
        }
    }

    private var rowBody: some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot,
            chatFontSize: chatFontSize,
            onRetryTask: onRetryTask,
            onJumpToTarget: onJumpToTarget
        ) {
            macRow
        }
    }

    /// 依赖 Mac 能力的行：带内联胶囊的用户消息、附件（Quick Look）、交互卡片与悬停操作栏
    @ViewBuilder
    private var macRow: some View {
        switch row.kind {
        case .userMessage(let taskId, let followUpId, let prompt, let segments, let date, let imSource, let reachableFilePaths, let attributedTexts):
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                imSource: imSource,
                language: language,
                chatFontSize: chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                isExpanded: isRowExpanded,
                onToggleExpanded: { onToggleRowExpanded(row.id) },
                onJumpToQuote: onJumpToTarget,
                onQuote: { text in
                    onQuoteMessage(taskId, .user, followUpId, text)
                }
            )
            .equatable()

        case .replyAttachments(_, let items, let imagePixelSizes, let fileSubtitles):
            MediaAttachmentGallery(
                items: items,
                alignment: .leading,
                imagePixelSizes: imagePixelSizes,
                fileSubtitles: fileSubtitles
            )
            .equatable()

        case .replyActions(let replyId, let taskId, let text, let date, let process):
            HoverReplyActionBar(
                replyId: replyId,
                text: text,
                date: date,
                process: process,
                hoverTracker: hoverTracker,
                onQuote: { onQuoteMessage(taskId, .reply, nil, text) }
            )

        case .a2uiSurface:
            if let surface {
                InlineA2UISurfaceCard(surface: surface, isReadOnly: isSurfaceReadOnly) { actionName, context, data in
                    onSurfaceAction(surface, actionName, context, data)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        default:
            EmptyView()
        }
    }
}

/// 跳转脉冲关键帧状态
private struct JumpPulseKeyframes {
    /// 缩放比例（仅右对齐用户气泡使用）
    var scale: CGFloat = 1
    /// 水平轻推偏移（仅左对齐助手回复使用）
    var offsetX: CGFloat = 0
    /// 呼吸不透明度（左对齐助手回复与减弱动态效果模式使用）
    var opacity: Double = 1
    /// 轻柔提亮幅度（仅右对齐用户气泡使用）
    var brightness: Double = 0
    /// 品牌色光晕不透明度（仅右对齐用户气泡使用）
    var glowOpacity: Double = 0
}

/// 跳转定位后的消息本体双拍轻弹脉冲（独立观察 JumpHighlightTracker，不破坏外层 Equatable 隔离）
private struct TranscriptJumpPulseModifier: ViewModifier {
    /// 脉冲样式：区分右对齐用户气泡与左对齐助手回复
    enum Style {
        case userBubble
        case leadingMessage
    }

    /// 第一拍上扬时长（秒）
    private static let firstBeatRiseDuration: TimeInterval = 0.14
    /// 第一拍回落时长（秒）
    private static let firstBeatSettleDuration: TimeInterval = 0.20
    /// 第二拍上扬时长（秒）
    private static let secondBeatRiseDuration: TimeInterval = 0.12
    /// 第二拍回落时长（秒）
    private static let secondBeatSettleDuration: TimeInterval = 0.26

    /// 用户气泡第一拍放大比例
    private static let userFirstScale: CGFloat = 1.03
    /// 用户气泡第一拍轻微回弹比例
    private static let userSettleScale: CGFloat = 0.996
    /// 用户气泡第二拍放大比例
    private static let userSecondScale: CGFloat = 1.016
    /// 用户气泡第一拍提亮幅度
    private static let userFirstBrightness: Double = 0.15
    /// 用户气泡两拍间保持的轻提亮幅度
    private static let userMidBrightness: Double = 0.04
    /// 用户气泡第二拍提亮幅度
    private static let userSecondBrightness: Double = 0.10
    /// 用户气泡第一拍光晕不透明度
    private static let userFirstGlowOpacity: Double = 0.32
    /// 用户气泡两拍间光晕不透明度
    private static let userMidGlowOpacity: Double = 0.10
    /// 用户气泡第二拍光晕不透明度
    private static let userSecondGlowOpacity: Double = 0.20
    /// 用户气泡光晕模糊半径
    private static let userGlowRadius: CGFloat = 8

    /// 左对齐消息第一拍水平轻推距离
    private static let leadingFirstOffsetX: CGFloat = 4
    /// 左对齐消息第二拍水平轻推距离
    private static let leadingSecondOffsetX: CGFloat = 2
    /// 左对齐消息第一拍呼吸不透明度
    private static let leadingFirstOpacity: Double = 0.55
    /// 左对齐消息第二拍呼吸不透明度
    private static let leadingSecondOpacity: Double = 0.78

    /// 减弱动态效果模式下的第一拍不透明度
    private static let reduceMotionFirstOpacity: Double = 0.60
    /// 减弱动态效果模式下的第二拍不透明度
    private static let reduceMotionSecondOpacity: Double = 0.80

    let rowId: String
    let replyId: String?
    let style: Style
    var tracker: JumpHighlightTracker

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 仅当本行命中跳转目标时递增，驱动单次关键帧动画（自动清除高亮时不变，避免二次触发）
    @State private var pulseTrigger: UInt64 = 0
    /// 是否正在播放脉冲动画：常态为 false，避免对数百条普通列表行常驻 5 轨 keyframeAnimator 与 shadow/brightness 图层
    @State private var isAnimatingPulse = false
    /// 脉冲总时长 + 余量（秒），结束后卸载关键帧动画容器回归零开销常态
    private static let pulseCleanupDelay: Duration = .milliseconds(800)

    func body(content: Content) -> some View {
        Group {
            if isAnimatingPulse {
                let glowRadius = Self.userGlowRadius
                content
                    .keyframeAnimator(initialValue: JumpPulseKeyframes(), trigger: pulseTrigger) { view, value in
                        view
                            .scaleEffect(value.scale, anchor: .trailing)
                            .offset(x: value.offsetX)
                            .opacity(value.opacity)
                            .brightness(value.brightness)
                            .shadow(
                                color: value.glowOpacity > 0 ? BrandTheme.accent.opacity(value.glowOpacity) : .clear,
                                radius: value.glowOpacity > 0 ? glowRadius : 0
                            )
                    } keyframes: { _ in
                        let isUserBubble = !reduceMotion && style == .userBubble
                        let isLeadingMessage = !reduceMotion && style == .leadingMessage
                        let firstOpacity = reduceMotion
                            ? Self.reduceMotionFirstOpacity
                            : (isLeadingMessage ? Self.leadingFirstOpacity : 1)
                        let secondOpacity = reduceMotion
                            ? Self.reduceMotionSecondOpacity
                            : (isLeadingMessage ? Self.leadingSecondOpacity : 1)

                        KeyframeTrack(\.scale) {
                            CubicKeyframe(isUserBubble ? Self.userFirstScale : 1, duration: Self.firstBeatRiseDuration)
                            SpringKeyframe(isUserBubble ? Self.userSettleScale : 1, duration: Self.firstBeatSettleDuration, spring: .snappy)
                            CubicKeyframe(isUserBubble ? Self.userSecondScale : 1, duration: Self.secondBeatRiseDuration)
                            SpringKeyframe(1, duration: Self.secondBeatSettleDuration, spring: .snappy)
                        }
                        KeyframeTrack(\.offsetX) {
                            CubicKeyframe(isLeadingMessage ? Self.leadingFirstOffsetX : 0, duration: Self.firstBeatRiseDuration)
                            SpringKeyframe(0, duration: Self.firstBeatSettleDuration, spring: .snappy)
                            CubicKeyframe(isLeadingMessage ? Self.leadingSecondOffsetX : 0, duration: Self.secondBeatRiseDuration)
                            SpringKeyframe(0, duration: Self.secondBeatSettleDuration, spring: .snappy)
                        }
                        KeyframeTrack(\.opacity) {
                            CubicKeyframe(firstOpacity, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(1, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(secondOpacity, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(1, duration: Self.secondBeatSettleDuration)
                        }
                        KeyframeTrack(\.brightness) {
                            CubicKeyframe(isUserBubble ? Self.userFirstBrightness : 0, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(isUserBubble ? Self.userMidBrightness : 0, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(isUserBubble ? Self.userSecondBrightness : 0, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(0, duration: Self.secondBeatSettleDuration)
                        }
                        KeyframeTrack(\.glowOpacity) {
                            CubicKeyframe(isUserBubble ? Self.userFirstGlowOpacity : 0, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(isUserBubble ? Self.userMidGlowOpacity : 0, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(isUserBubble ? Self.userSecondGlowOpacity : 0, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(0, duration: Self.secondBeatSettleDuration)
                        }
                    }
            } else {
                content
            }
        }
        .onChange(of: tracker.pulseRevision, initial: true) { _, revision in
            guard revision > 0,
                  pulseTrigger != revision,
                  tracker.highlightedTarget?.matches(rowId: rowId, replyId: replyId) == true else {
                return
            }
            isAnimatingPulse = true
            pulseTrigger = revision
        }
        .task(id: pulseTrigger) {
            guard isAnimatingPulse else { return }
            try? await Task.sleep(for: Self.pulseCleanupDelay)
            guard !Task.isCancelled else { return }
            isAnimatingPulse = false
        }
    }
}

extension AttachmentItem.Kind {
    var symbol: String {
        MediaFileClassifier.symbol(for: self)
    }
}
