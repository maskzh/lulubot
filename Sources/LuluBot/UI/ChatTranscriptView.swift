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
            MacArtifactOpener.open(artifact, connection: connection) { connection.session.toast = $0 }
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

    var body: some View {
        // 属于某条回复的扁平行携带统一 replyId，把悬停热区覆盖到含上下留白的整行，跨块移动零缝隙
        if let replyId = row.kind.replyId {
            rowBody
                .modifier(
                    TranscriptJumpFlashModifier(
                        rowId: row.id,
                        replyId: replyId,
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
                    TranscriptJumpFlashModifier(
                        rowId: row.id,
                        replyId: nil,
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

/// 引用跳转高亮：框住内容块容器，用品牌浅底短闪并按 `DS.Motion.jumpFlash` 淡出
/// （独立观察 JumpHighlightTracker，不破坏外层 Equatable 隔离）
private struct TranscriptJumpFlashModifier: ViewModifier {
    let rowId: String
    let replyId: String?
    var tracker: JumpHighlightTracker

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 品牌浅底高亮不透明度：命中跳转目标时立即亮起，目标复位后淡出
    @State private var flashOpacity: Double = 0

    /// 当前行是否命中跳转目标
    private var isTargeted: Bool {
        tracker.highlightedTarget?.matches(rowId: rowId, replyId: replyId) == true
    }

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                    .fill(BrandTheme.subtleTintFill)
                    .opacity(flashOpacity)
                    .allowsHitTesting(false)
            }
            .onChange(of: tracker.pulseRevision, initial: true) { _, revision in
                guard revision > 0, isTargeted else { return }
                flashOpacity = 1
            }
            .onChange(of: isTargeted) { _, targeted in
                guard !targeted else { return }
                withAnimation(DS.Motion.resolve(DS.Motion.jumpFlash, reduceMotion: reduceMotion)) {
                    flashOpacity = 0
                }
            }
    }
}

extension AttachmentItem.Kind {
    var symbol: String {
        MediaFileClassifier.symbol(for: self)
    }
}
