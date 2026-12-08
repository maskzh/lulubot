import Foundation
import LuluBotCore
import SwiftUI

/// 单个时间线条目的后台预编译渲染载荷：主线程渲染热路径严格零磁盘 I/O、零正则、零 Markdown 解析
public struct PreparedTranscriptItem: Identifiable, Equatable {
    public let timelineItem: TranscriptTimelineItem
    /// 已解析并预着色行内代码的 Markdown 块（仅回复条目非空）
    public let markdownBlocks: [MarkdownBlock]
    /// 回复附带的媒体/文件引用（已在后台完成正则提取与文件存在性过滤）
    public let attachments: [MediaReference]
    /// 该条目内所有本地图片（内联图 + 附件图）的像素尺寸（path -> pixelSize）
    public let imagePixelSizes: [String: CGSize]
    /// 该条目内所有本地文件引用的可达性（path -> exists），避免气泡与卡片在主线程调 fileExists
    public let reachableFilePaths: Set<String>
    /// 文件卡片副标题缓存（path -> "PDF · 1.2 MB"），避免在主线程调 attributesOfItem
    public let fileSubtitles: [String: String]
    /// 用户消息文本段的实体标注缓存（原文 -> 带链接样式的 AttributedString）
    public let userAttributedTexts: [String: AttributedString]
    /// 是否已完成全部后台预编译（未完成的占位项不可在后续刷新中被直接复用）
    public let isFullyPrepared: Bool

    public var id: String { timelineItem.id }

    public init(
        timelineItem: TranscriptTimelineItem,
        markdownBlocks: [MarkdownBlock],
        attachments: [MediaReference],
        imagePixelSizes: [String: CGSize],
        reachableFilePaths: Set<String>,
        fileSubtitles: [String: String],
        userAttributedTexts: [String: AttributedString],
        isFullyPrepared: Bool
    ) {
        self.timelineItem = timelineItem
        self.markdownBlocks = markdownBlocks
        self.attachments = attachments
        self.imagePixelSizes = imagePixelSizes
        self.reachableFilePaths = reachableFilePaths
        self.fileSubtitles = fileSubtitles
        self.userAttributedTexts = userAttributedTexts
        self.isFullyPrepared = isFullyPrepared
    }
}

/// 扁平化的单行列表渲染项：将长回复按顶层 Markdown 块拆分为细粒度 List 行，避免滚入长回复时单帧实例化整棵子树
public struct TranscriptDisplayRow: Identifiable, Equatable {
    /// 主动推送消息在扁平多行中的位置，用于绘制连续且首尾圆角闭合的左侧竖条
    public enum ProactiveBarPosition: Equatable {
        /// 单行（首尾均圆角）
        case single
        /// 首行（顶部圆角，底部延伸覆盖行间距）
        case first
        /// 中间行（上下无圆角，连续覆盖行间距）
        case middle
        /// 末行（顶部衔接上行，底部圆角且不延伸到与下条消息的空隙）
        case last
    }

    public enum Kind: Equatable {
        case timeSeparator(date: Date, isFirst: Bool)
        case reset(date: Date)
        case botPill(senderBotId: String, isReply: Bool, text: String)
        case userMessage(taskId: String, followUpId: String?, prompt: String, segments: [MessageSegment]?, date: Date, imSource: IMMessageSource?, reachableFilePaths: Set<String>, attributedTexts: [String: AttributedString])
        /// 主动推送 / 定时任务回复的顶部来源标签行
        case proactiveHeader(replyId: String, label: String?)
        case replyHeader(replyId: String, taskId: String, quote: String?, steps: [TaskStep], startedAt: Date, finishedAt: Date)
        /// 群聊成员的发言：头像 + 名字 + 整条气泡（不拆块、不显示过程）
        case groupReply(replyId: String, senderBotId: String, blocks: [MarkdownBlock], fallbackText: String, attachments: [MediaReference], imagePixelSizes: [String: CGSize], fileSubtitles: [String: String])
        case replyBlock(replyId: String, block: MarkdownBlock, imagePixelSizes: [String: CGSize])
        case replyFallbackText(replyId: String, text: String)
        case replyAttachments(replyId: String, items: [MediaReference], imagePixelSizes: [String: CGSize], fileSubtitles: [String: String])
        /// Bot 回复中发布的 Artifact 作品卡片（isIndented 用于群聊气泡对齐）
        case replyArtifacts(replyId: String, items: [ArtifactLink], isIndented: Bool)
        /// isIndented：群聊里与气泡左缘对齐（让出头像位）
        case replyActions(replyId: String, taskId: String, text: String, date: Date, isIndented: Bool)
        case notice(task: DispatchTask)
        /// 内联 A2UI 交互卡片（interactive 卡片及已提交/已取消的 blocking 卡片留痕）
        case a2uiSurface(surfaceId: String)

        /// 属于某条回复的行返回该回复 ID
        public var replyId: String? {
            switch self {
            case .proactiveHeader(let id, _),
                 .replyHeader(let id, _, _, _, _, _),
                 .groupReply(let id, _, _, _, _, _, _),
                 .replyBlock(let id, _, _),
                 .replyFallbackText(let id, _),
                 .replyAttachments(let id, _, _, _),
                 .replyArtifacts(let id, _, _),
                 .replyActions(let id, _, _, _, _):
                return id
            default:
                return nil
            }
        }
    }

    public let id: String
    public let kind: Kind
    public let bottomPadding: CGFloat
    /// 主动推送消息的左侧竖条位置（nil 表示普通消息）
    public var proactiveBar: ProactiveBarPosition? = nil
    /// 挂在某条回复下的卡片所属回复 ID：不算回复正文（长按不出复制菜单），但收到回复时与正文一起参与滚动定位
    public var anchorReplyId: String? = nil

    /// 收到回复时参与滚动定位的回复 ID：回复正文行与挂在它下面的卡片
    public var scrollReplyId: String? { kind.replyId ?? anchorReplyId }

    /// 可右滑引用联动的消息分组 ID：Bot 回复按整条回复归组，用户消息与追发各自独立成组
    public var quoteGroupId: String? {
        if let replyId = kind.replyId { return replyId }
        if case .userMessage = kind { return id }
        return nil
    }

    public init(id: String, kind: Kind, bottomPadding: CGFloat, proactiveBar: ProactiveBarPosition? = nil) {
        self.id = id
        self.kind = kind
        self.bottomPadding = bottomPadding
        self.proactiveBar = proactiveBar
    }
}

/// 对话行构建：把预编译条目按统一间距展平成细粒度行，并插入内联交互卡片（Mac 与 iOS 共用）
public enum TranscriptRowBuilder {
    /// 将预编译条目展平为细粒度行（保持与原排版像素级一致的间距），并插入内联 A2UI 交互卡片
    /// - Parameter showsReplyActions: 回复下方是否常驻操作栏行（Mac 悬停显示，占位；iOS 改为长按菜单，不占位）。
    ///   占位时正文与操作栏之间留 `md`、操作栏后留条目间隔；不占位时回复最后一行直接留条目间隔
    public static func rows(
        _ items: [PreparedTranscriptItem],
        surfaces: [BotSurface],
        hasHiddenHistory: Bool = false,
        showsReplyActions: Bool = true
    ) -> [TranscriptDisplayRow] {
        var rows: [TranscriptDisplayRow] = []
        rows.reserveCapacity(items.count * 3)

        let placement = TranscriptSurfacePlacement.plan(
            items: items.map(\.timelineItem),
            surfaces: surfaces,
            hasHiddenHistory: hasHiddenHistory
        )
        var emittedSurfaceIds = Set<String>()

        func appendSurfaces(_ list: [BotSurface], bottomPadding: CGFloat, anchorReplyId: String? = nil) {
            for surface in list where emittedSurfaceIds.insert(surface.id).inserted {
                var row = TranscriptDisplayRow(
                    id: "surface-\(surface.id)",
                    kind: .a2uiSurface(surfaceId: surface.id),
                    bottomPadding: bottomPadding
                )
                row.anchorReplyId = anchorReplyId
                rows.append(row)
            }
        }

        if !placement.leading.isEmpty {
            appendSurfaces(placement.leading, bottomPadding: DS.Spacing.lg)
        }

        for (index, item) in items.enumerated() {
            let timeline = item.timelineItem
            let entryBottom: CGFloat = switch timeline.bottomSpacing {
            case .sm: DS.Spacing.sm
            case .md: DS.Spacing.md
            case .lg: DS.Spacing.lg
            case .section: DS.Spacing.section
            }

            if let sepDate = timeline.timeSeparatorDate {
                rows.append(TranscriptDisplayRow(
                    id: "sep-\(item.id)",
                    kind: .timeSeparator(date: sepDate, isFirst: timeline.isFirstEntry),
                    bottomPadding: 0
                ))
            }

            switch timeline.entry {
            case .reset(let task):
                rows.append(TranscriptDisplayRow(
                    id: item.id,
                    kind: .reset(date: task.createdAt),
                    bottomPadding: 0
                ))

            case .user(let task):
                if let senderId = task.senderBotId {
                    rows.append(TranscriptDisplayRow(
                        id: item.id,
                        kind: .botPill(senderBotId: senderId, isReply: task.fromBotId == nil, text: task.userFacingPrompt),
                        bottomPadding: entryBottom
                    ))
                } else if task.isSystemMessage {
                    // 卡片回调只投递给 Bot，不在对话流里占一行：交互反馈由卡片自身的「已提交」给出
                } else {
                    rows.append(TranscriptDisplayRow(
                        id: item.id,
                        kind: .userMessage(
                            taskId: task.id,
                            followUpId: nil,
                            prompt: task.userFacingPrompt,
                            segments: task.segments,
                            date: task.createdAt,
                            imSource: task.imSource,
                            reachableFilePaths: item.reachableFilePaths,
                            attributedTexts: item.userAttributedTexts
                        ),
                        bottomPadding: entryBottom
                    ))
                }
                if task.reply == nil, let linked = placement.byTaskId[task.id], !linked.isEmpty {
                    appendSurfaces(linked, bottomPadding: entryBottom)
                }

            case .followUp(let task, let followUp):
                rows.append(TranscriptDisplayRow(
                    id: item.id,
                    kind: .userMessage(
                        taskId: task.id,
                        followUpId: followUp.id,
                        prompt: followUp.userFacingPrompt,
                        segments: followUp.segments,
                        date: followUp.createdAt,
                        imSource: task.imSource,
                        reachableFilePaths: item.reachableFilePaths,
                        attributedTexts: item.userAttributedTexts
                    ),
                    bottomPadding: entryBottom
                ))

            case .reply(let task, let reply, let quote, let postIndex):
                let isPost = postIndex != nil
                let steps = isPost ? [] : task.steps
                let showsActions = !isPost && showsReplyActions
                let hasAttachments = !item.attachments.isEmpty
                let artifacts = ArtifactReference.extractLinks(from: reply.text)
                let hasArtifacts = !artifacts.isEmpty
                // 不占位操作栏时，正式回复收尾即任务结束，直接留任务间隔（与 Mac 操作栏区块之后的观感一致）
                let entryBottom = (showsReplyActions || isPost) ? entryBottom : DS.Spacing.section

                if task.isGroupMemberTask {
                    rows.append(TranscriptDisplayRow(
                        id: "\(item.id)-grp",
                        kind: .groupReply(
                            replyId: item.id,
                            senderBotId: task.botId,
                            blocks: item.markdownBlocks,
                            fallbackText: reply.text,
                            attachments: item.attachments,
                            imagePixelSizes: item.imagePixelSizes,
                            fileSubtitles: item.fileSubtitles
                        ),
                        bottomPadding: (hasArtifacts || showsActions) ? DS.Spacing.sm : entryBottom
                    ))
                    if hasArtifacts {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-art",
                            kind: .replyArtifacts(replyId: item.id, items: artifacts, isIndented: true),
                            bottomPadding: showsActions ? DS.Spacing.xs : entryBottom
                        ))
                    }
                    if showsActions {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-act",
                            kind: .replyActions(replyId: item.id, taskId: task.id, text: reply.text, date: reply.createdAt, isIndented: true),
                            bottomPadding: entryBottom
                        ))
                    }
                } else {
                    let replyRowStart = rows.count
                    let isProactiveReply = task.isProactive && !isPost
                    if isProactiveReply {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-proactive",
                            kind: .proactiveHeader(replyId: item.id, label: task.label),
                            bottomPadding: DS.Spacing.sm
                        ))
                    }
                    if quote != nil || !steps.isEmpty {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-hdr",
                            kind: .replyHeader(
                                replyId: item.id,
                                taskId: task.id,
                                quote: quote,
                                steps: steps,
                                startedAt: task.createdAt,
                                finishedAt: reply.createdAt
                            ),
                            bottomPadding: DS.Spacing.sm
                        ))
                    }

                    if !item.markdownBlocks.isEmpty {
                        let lastBlockIdx = item.markdownBlocks.count - 1
                        for (idx, block) in item.markdownBlocks.enumerated() {
                            let isLastBlock = idx == lastBlockIdx
                            let pad: CGFloat = isLastBlock
                                ? ((hasAttachments || hasArtifacts || showsActions) ? DS.Spacing.md : entryBottom)
                                : MarkdownView.blockSpacing
                            rows.append(TranscriptDisplayRow(
                                id: "\(item.id)-b\(idx)",
                                kind: .replyBlock(replyId: item.id, block: block, imagePixelSizes: item.imagePixelSizes),
                                bottomPadding: pad
                            ))
                        }
                    } else if !reply.text.isEmpty {
                        let pad: CGFloat = (hasAttachments || hasArtifacts || showsActions) ? DS.Spacing.md : entryBottom
                        // 与预编译后的第一块同 ID：回填时原地更新，不整批换行（换行会让钉底的滚动位置停在空白处）
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-b0",
                            kind: .replyFallbackText(replyId: item.id, text: reply.text),
                            bottomPadding: pad
                        ))
                    }

                    if hasAttachments {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-att",
                            kind: .replyAttachments(
                                replyId: item.id,
                                items: item.attachments,
                                imagePixelSizes: item.imagePixelSizes,
                                fileSubtitles: item.fileSubtitles
                            ),
                            bottomPadding: (hasArtifacts || showsActions) ? DS.Spacing.md : entryBottom
                        ))
                    }

                    if hasArtifacts {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-art",
                            kind: .replyArtifacts(replyId: item.id, items: artifacts, isIndented: false),
                            bottomPadding: showsActions ? DS.Spacing.md : entryBottom
                        ))
                    }

                    // 左侧竖条仅覆盖可见内容行（不含内联卡片与悬停才显示的操作栏），使竖条在正文/附件底部干净收口
                    if isProactiveReply, rows.count > replyRowStart {
                        let lastIndex = rows.count - 1
                        for rowIndex in replyRowStart...lastIndex {
                            if replyRowStart == lastIndex {
                                rows[rowIndex].proactiveBar = .single
                            } else if rowIndex == replyRowStart {
                                rows[rowIndex].proactiveBar = .first
                            } else if rowIndex == lastIndex {
                                rows[rowIndex].proactiveBar = .last
                            } else {
                                rows[rowIndex].proactiveBar = .middle
                            }
                        }
                    }

                    if !isPost {
                        var linked = placement.byTaskId[task.id] ?? []
                        for sid in reply.surfaceIds ?? [] {
                            if let found = placement.inlineById[sid], !linked.contains(where: { $0.id == sid }) {
                                linked.append(found)
                            }
                        }
                        if !linked.isEmpty {
                            appendSurfaces(linked, bottomPadding: showsActions ? DS.Spacing.md : entryBottom, anchorReplyId: item.id)
                        }
                    }

                    if showsActions {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-act",
                            kind: .replyActions(
                                replyId: item.id,
                                taskId: task.id,
                                text: reply.text,
                                date: reply.createdAt,
                                isIndented: false
                            ),
                            bottomPadding: entryBottom
                        ))
                    }
                    if task.reply == nil, let linked = placement.byTaskId[task.id], !linked.isEmpty {
                        appendSurfaces(linked, bottomPadding: entryBottom)
                    }
                }

            case .notice(let task):
                rows.append(TranscriptDisplayRow(
                    id: item.id,
                    kind: .notice(task: task),
                    bottomPadding: entryBottom
                ))
            }

            if let chronologicalSurfaces = placement.afterItemIndex[index], !chronologicalSurfaces.isEmpty {
                appendSurfaces(chronologicalSurfaces, bottomPadding: DS.Spacing.lg)
            }
        }

        return rows
    }
}

/// 主动推送消息的左侧品牌色竖条（Callout 风格，跨扁平多行无缝衔接并在首尾形成圆角端帽）
public struct ProactiveCalloutModifier: ViewModifier {
    let position: TranscriptDisplayRow.ProactiveBarPosition?

    public init(position: TranscriptDisplayRow.ProactiveBarPosition?) {
        self.position = position
    }

    public func body(content: Content) -> some View {
        if let position {
            let topRadius: CGFloat = (position == .first || position == .single) ? DS.Proactive.barCornerRadius : 0
            let bottomRadius: CGFloat = (position == .last || position == .single) ? DS.Proactive.barCornerRadius : 0
            content
                .padding(.leading, DS.Proactive.contentIndent)
                .overlay(alignment: .leading) {
                    UnevenRoundedRectangle(
                        topLeadingRadius: topRadius,
                        bottomLeadingRadius: bottomRadius,
                        bottomTrailingRadius: bottomRadius,
                        topTrailingRadius: topRadius,
                        style: .continuous
                    )
                    .fill(DS.Proactive.barColor)
                    .frame(width: DS.Proactive.barWidth)
                }
        } else {
            content
        }
    }
}

/// 群聊里成员发言上方的发言人：小头像 + 名字
public struct GroupReplySender: View {
    let bot: Bot

    public init(bot: Bot) {
        self.bot = bot
    }

    private static let avatarSize: CGFloat = DS.Avatar.sm

    public var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            BotAvatar(bot: bot, size: Self.avatarSize)
            Text(bot.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// 行底部间距与主动消息左侧竖条：非末行把间距包进竖条，使多行竖条连续无断缝；末行间距在竖条外，避免拖出空隙
    public func transcriptRowSpacing(_ row: TranscriptDisplayRow) -> some View {
        let extendsBar = row.proactiveBar == .first || row.proactiveBar == .middle
        return padding(.bottom, extendsBar ? row.bottomPadding : 0)
            .modifier(ProactiveCalloutModifier(position: row.proactiveBar))
            .padding(.bottom, extendsBar ? 0 : row.bottomPadding)
    }
}

/// 对话行正文：通用行在这里渲染；依赖平台能力的行（用户消息、群聊发言、附件、交互卡片、回复操作栏）由各端的 platformRow 渲染
public struct TranscriptRowBody<PlatformRow: View>: View {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let chatFontSize: ChatFontSize
    let isProcessExpanded: Bool
    let onToggleProcess: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let platformRow: () -> PlatformRow

    public init(
        row: TranscriptDisplayRow,
        senderBot: Bot?,
        chatFontSize: ChatFontSize,
        isProcessExpanded: Bool,
        onToggleProcess: @escaping (String) -> Void,
        onRetryTask: @escaping (DispatchTask) -> Void,
        onJumpToTarget: @escaping (TranscriptJumpTarget) -> Void,
        @ViewBuilder platformRow: @escaping () -> PlatformRow
    ) {
        self.row = row
        self.senderBot = senderBot
        self.chatFontSize = chatFontSize
        self.isProcessExpanded = isProcessExpanded
        self.onToggleProcess = onToggleProcess
        self.onRetryTask = onRetryTask
        self.onJumpToTarget = onJumpToTarget
        self.platformRow = platformRow
    }

    /// 新话题分割线上下留白
    private static var resetVerticalPadding: CGFloat { DS.Spacing.xl }

    public var body: some View {
        switch row.kind {
        case .timeSeparator(let date, let isFirst):
            TranscriptTimeSeparator(date: date, isFirst: isFirst)

        case .reset(let date):
            ContextResetDivider(date: date)
                .padding(.vertical, Self.resetVerticalPadding)

        case .botPill(_, let isReply, let text):
            BotMessagePill(sender: senderBot, isReply: isReply, text: text)

        case .proactiveHeader(_, let label):
            ProactiveMessageHeader(label: label)

        case .replyHeader(let replyId, let taskId, let quote, let steps, let startedAt, let finishedAt):
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                if let quote {
                    ReplyQuoteLabel(quote: quote) {
                        onJumpToTarget(.userMessage(taskId: taskId))
                    }
                }
                if !steps.isEmpty {
                    TaskProcessDisclosure(
                        steps: steps,
                        startedAt: startedAt,
                        finishedAt: finishedAt,
                        isExpanded: isProcessExpanded,
                        onToggle: { onToggleProcess(replyId) }
                    )
                }
            }

        case .replyBlock(_, let block, let imagePixelSizes):
            MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatTextSelection()

        case .replyFallbackText(_, let text):
            Text(text)
                .font(.system(size: chatFontSize.bodyPointSize))
                .lineSpacing(DS.Typography.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatTextSelection()

        case .replyArtifacts(_, let items, let isIndented):
            ArtifactCardStack(items: items)
                .padding(.leading, isIndented ? GroupBubbleStyle.contentIndent : 0)

        case .notice(let task):
            // 群聊里标明是哪位成员的状态
            HStack(spacing: DS.Spacing.sm) {
                Spacer(minLength: 0)
                if let senderBot {
                    GroupReplySender(bot: senderBot)
                }
                TaskStatusFooter(task: task) { onRetryTask(task) }
            }

        case .userMessage, .groupReply, .replyAttachments, .replyActions, .a2uiSurface:
            platformRow()
        }
    }
}

/// 一条可引用历史消息的原文出处（Bot 回复、用户主消息、单聊追发与群聊用户发言共用）
public struct QuoteSource: Equatable {
    public let taskId: String
    public let source: QuotedMessage.Source
    public let followUpId: String?
    public let text: String
    public let date: Date

    public init(
        taskId: String,
        source: QuotedMessage.Source,
        followUpId: String? = nil,
        text: String,
        date: Date
    ) {
        self.taskId = taskId
        self.source = source
        self.followUpId = followUpId
        self.text = text
        self.date = date
    }
}

extension TranscriptRowBuilder {
    /// 按引用分组 ID 索引可引用消息原文（Bot 正式回复、用户主消息、单聊追发与群聊发言）；空内容与 post 补发不收录
    public static func quoteSources(_ items: [PreparedTranscriptItem]) -> [String: QuoteSource] {
        var result: [String: QuoteSource] = [:]
        for item in items {
            switch item.timelineItem.entry {
            case .reply(let task, let reply, _, nil):
                let trimmed = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                result[item.id] = QuoteSource(
                    taskId: task.id,
                    source: .reply,
                    text: reply.text,
                    date: reply.createdAt
                )
            case .user(let task) where task.senderBotId == nil && !task.isSystemMessage:
                let text = userMessageQuoteText(prompt: task.userFacingPrompt, segments: task.segments)
                guard !text.isEmpty else { continue }
                result[item.id] = QuoteSource(
                    taskId: task.id,
                    source: .user,
                    text: text,
                    date: task.createdAt
                )
            case .followUp(let task, let followUp):
                let text = userMessageQuoteText(prompt: followUp.userFacingPrompt, segments: followUp.segments)
                guard !text.isEmpty else { continue }
                result[item.id] = QuoteSource(
                    taskId: task.id,
                    source: .user,
                    followUpId: followUp.id,
                    text: text,
                    date: followUp.createdAt
                )
            default:
                break
            }
        }
        return result
    }

    /// 提取用户消息的可引用可读文本（有结构化片段时按 `@标题` 展开，与气泡展示/拷贝口径一致）
    public static func userMessageQuoteText(prompt: String, segments: [MessageSegment]?) -> String {
        let raw: String
        if let segments, segments.hasContent {
            raw = segments.plainText
        } else {
            raw = prompt
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
