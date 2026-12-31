import Foundation
import LuluBotClient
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
    /// 本条回复引用到的制品元数据快照（按 artifactId 索引，来自所属服务器镜像）
    public let artifactMetas: [String: ArtifactMeta]
    /// 后台预编译好的回复正文分片（Markdown 段落 / 独占图片），主线程渲染热路径零 Document 解析
    public let replySegments: [MarkdownSegment]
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
        artifactMetas: [String: ArtifactMeta] = [:],
        replySegments: [MarkdownSegment] = [],
        isFullyPrepared: Bool
    ) {
        self.timelineItem = timelineItem
        self.markdownBlocks = markdownBlocks
        self.attachments = attachments
        self.imagePixelSizes = imagePixelSizes
        self.reachableFilePaths = reachableFilePaths
        self.fileSubtitles = fileSubtitles
        self.userAttributedTexts = userAttributedTexts
        self.artifactMetas = artifactMetas
        self.replySegments = replySegments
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
        case timeSeparator(date: Date)
        case reset(date: Date)
        case botPill(senderBotId: String, isReply: Bool, text: String)
        case userMessage(taskId: String, followUpId: String?, prompt: String, segments: [MessageSegment]?, date: Date, imSource: IMMessageSource?, reachableFilePaths: Set<String>, attributedTexts: [String: AttributedString])
        /// 主动推送 / 定时任务回复的顶部来源标签行
        case proactiveHeader(replyId: String, label: String?)
        /// 回复顶部的原消息引用行（没有引用时不生成该行，不留空白占位）
        case replyHeader(replyId: String, taskId: String, quote: String)
        /// 回复正文的一段 Markdown 原文，由各端原生 Markdown 视图整段排版
        case replyMarkdown(replyId: String, markdown: String)
        /// 回复里独占一段的图片（沿用内联图片视图，保持加载前后行高一致）
        case replyBlock(replyId: String, block: MarkdownBlock, imagePixelSizes: [String: CGSize])
        case replyAttachments(replyId: String, items: [MediaReference], imagePixelSizes: [String: CGSize], fileSubtitles: [String: String])
        /// Bot 回复中发布的 Artifact 作品卡片
        case replyArtifacts(replyId: String, items: [ArtifactLink])
        /// process 有步骤时悬停操作栏显示「查看过程」
        case replyActions(replyId: String, taskId: String, text: String, date: Date, process: ReplyProcessInfo?)
        case notice(task: DispatchTask)
        /// 内联 A2UI 交互卡片（interactive 卡片及已提交/已取消的 blocking 卡片留痕）
        case a2uiSurface(surfaceId: String)

        /// 属于某条回复的行返回该回复 ID
        public var replyId: String? {
            switch self {
            case .proactiveHeader(let id, _),
                 .replyHeader(let id, _, _),
                 .replyMarkdown(let id, _),
                 .replyBlock(let id, _, _),
                 .replyAttachments(let id, _, _, _),
                 .replyArtifacts(let id, _),
                 .replyActions(let id, _, _, _, _):
                return id
            default:
                return nil
            }
        }
    }

    public let id: String
    public let kind: Kind
    /// 参与块间距计算的描述（发言人、所属条目与任务）
    public let block: TranscriptBlock
    /// 到上一行的外留白（相邻块间距分半后的上半），由 `TranscriptSpacing` 统一写入；首行按列表顶部留白取一半
    public internal(set) var topPadding: CGFloat
    /// 到下一行的外留白（相邻块间距分半后的下半），由 `TranscriptSpacing` 统一写入，末行为 0（尾部留白由列表补）
    public internal(set) var bottomPadding: CGFloat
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

    /// 可长按出回复菜单的回复 ID
    public var replyMenuId: String? { kind.replyId }

    public init(id: String, kind: Kind, block: TranscriptBlock, topPadding: CGFloat = 0, bottomPadding: CGFloat = 0, proactiveBar: ProactiveBarPosition? = nil) {
        self.id = id
        self.kind = kind
        self.block = block
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
        self.proactiveBar = proactiveBar
    }

    /// 复制一份并替换下外补（列表在末行、尾行前按实际上下文补足）
    public func with(bottomPadding: CGFloat) -> TranscriptDisplayRow {
        var copy = self
        copy.bottomPadding = bottomPadding
        return copy
    }

    /// 按列表尾部上下文补全下行外补：紧跟尾行时与尾行上留白平分间距，列表末行取列表底部留白的一半
    public func resolvingTrailing(isLast: Bool, followingWorkingBlock: TranscriptBlock?) -> TranscriptDisplayRow {
        if let next = followingWorkingBlock {
            return with(bottomPadding: TranscriptSpacing.splitBottom(TranscriptSpacing.gap(block, next)))
        }
        if isLast {
            let trailing = TranscriptSpacing.listBottomInset(after: block)
            return with(bottomPadding: TranscriptSpacing.splitBottom(trailing))
        }
        return self
    }
}

/// 对话行构建：把预编译条目展平成细粒度行并插入内联交互卡片，再统一算一遍块间距（Mac 与 iOS 共用）
public enum TranscriptRowBuilder {
    /// 将预编译条目展平为细粒度行，并插入内联 A2UI 交互卡片；间距由 `TranscriptSpacing.gap` 统一写入
    /// - Parameter showsReplyActions: 回复下方是否常驻操作栏行（Mac 悬停显示，占位；iOS 改为长按菜单，不占位）
    public static func rows(
        _ items: [PreparedTranscriptItem],
        surfaces: [BotSurface],
        hasHiddenHistory: Bool = false,
        showsReplyActions: Bool = true,
        homeDirectory: String? = nil
    ) -> [TranscriptDisplayRow] {
        var rows: [TranscriptDisplayRow] = []
        rows.reserveCapacity(items.count * 3)

        let placement = TranscriptSurfacePlacement.plan(
            items: items.map(\.timelineItem),
            surfaces: surfaces,
            hasHiddenHistory: hasHiddenHistory
        )
        var emittedSurfaceIds = Set<String>()

        /// anchor 非 nil 时卡片挂在该回复下，算作回复的一块；否则是独立卡片
        func appendSurfaces(_ list: [BotSurface], anchor: (replyId: String, block: TranscriptBlock)? = nil) {
            for surface in list where emittedSurfaceIds.insert(surface.id).inserted {
                var row = TranscriptDisplayRow(
                    id: "surface-\(surface.id)",
                    kind: .a2uiSurface(surfaceId: surface.id),
                    block: anchor?.block ?? TranscriptBlock(role: .card, taskId: surface.taskId)
                )
                row.anchorReplyId = anchor?.replyId
                rows.append(row)
            }
        }

        appendSurfaces(placement.leading)

        for (index, item) in items.enumerated() {
            let timeline = item.timelineItem

            if let sepDate = timeline.timeSeparatorDate {
                rows.append(TranscriptDisplayRow(id: "sep-\(item.id)", kind: .timeSeparator(date: sepDate), block: .divider))
            }

            switch timeline.entry {
            case .reset(let task):
                rows.append(TranscriptDisplayRow(id: item.id, kind: .reset(date: task.createdAt), block: .divider))

            case .user(let task):
                if task.isSubagentWake {
                    // 异步子代理内部唤醒提示不在聊天流占行，仅保留挂在该任务下的卡片
                } else if let senderId = task.senderBotId {
                    rows.append(TranscriptDisplayRow(
                        id: item.id,
                        kind: .botPill(senderBotId: senderId, isReply: task.fromBotId == nil, text: task.userFacingPrompt),
                        block: TranscriptBlock(role: .user, entryId: item.id, taskId: task.id, speaker: senderId)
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
                        block: TranscriptBlock(role: .user, entryId: item.id, taskId: task.id, speaker: TranscriptBlock.userSpeaker)
                    ))
                }
                if task.reply == nil, let linked = placement.byTaskId[task.id], !linked.isEmpty {
                    appendSurfaces(linked)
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
                    block: TranscriptBlock(role: .user, entryId: item.id, taskId: task.id, speaker: TranscriptBlock.userSpeaker)
                ))

            case .reply(let task, let reply, let quote, let postIndex):
                let isPost = postIndex != nil
                let steps = isPost ? [] : task.steps
                // 过程详情只放进悬停操作栏 / iOS 长按菜单，不在对话流里占行
                let process: ReplyProcessInfo? = steps.isEmpty
                    ? nil
                    : ReplyProcessInfo(steps: steps, startedAt: task.createdAt, finishedAt: reply.createdAt)
                let showsActions = !isPost && showsReplyActions
                let artifacts = Self.enrichedArtifactLinks(from: reply.text, blocks: item.markdownBlocks, artifactMetas: item.artifactMetas)
                let block = TranscriptBlock(
                    role: .reply,
                    entryId: item.id,
                    taskId: task.id,
                    speaker: task.botId,
                    isPost: isPost
                )
                let barBlock = block.with(role: .actionBar)

                do {
                    let replyRowStart = rows.count
                    let isProactiveReply = task.isProactive && !isPost
                    if isProactiveReply {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-proactive",
                            kind: .proactiveHeader(replyId: item.id, label: task.label),
                            block: block
                        ))
                    }
                    if let quote {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-hdr",
                            kind: .replyHeader(replyId: item.id, taskId: task.id, quote: quote),
                            block: block
                        ))
                    }

                    // 正文按预编译分片出行：首行 ID 固定为 -b0，占位与回填后原地更新，不整批换行（换行会让钉底的滚动位置停在空白处）
                    for (idx, segment) in replySegments(
                        text: reply.text,
                        blocks: item.markdownBlocks,
                        homeDirectory: homeDirectory,
                        artifactMetas: item.artifactMetas,
                        preparedSegments: item.replySegments
                    ).enumerated() {
                        let rowBlock: TranscriptBlock
                        let kind: TranscriptDisplayRow.Kind
                        switch segment {
                        case .markdown(let markdown):
                            kind = .replyMarkdown(replyId: item.id, markdown: markdown)
                            rowBlock = block.withMarkdownChunk()
                        case .image(let alt, let url):
                            kind = .replyBlock(replyId: item.id, block: .image(alt: alt, url: url), imagePixelSizes: item.imagePixelSizes)
                            rowBlock = block
                        }
                        rows.append(TranscriptDisplayRow(id: "\(item.id)-b\(idx)", kind: kind, block: rowBlock))
                    }

                    if !item.attachments.isEmpty {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-att",
                            kind: .replyAttachments(
                                replyId: item.id,
                                items: item.attachments,
                                imagePixelSizes: item.imagePixelSizes,
                                fileSubtitles: item.fileSubtitles
                            ),
                            block: block
                        ))
                    }

                    if !artifacts.isEmpty {
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-art",
                            kind: .replyArtifacts(replyId: item.id, items: artifacts),
                            block: block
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
                            appendSurfaces(linked, anchor: (item.id, block))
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
                                process: process
                            ),
                            block: barBlock
                        ))
                    }
                    if task.reply == nil, let linked = placement.byTaskId[task.id], !linked.isEmpty {
                        appendSurfaces(linked)
                    }
                }

            case .notice(let task):
                rows.append(TranscriptDisplayRow(
                    id: item.id,
                    kind: .notice(task: task),
                    block: TranscriptBlock(
                        role: .notice,
                        entryId: item.id,
                        taskId: task.id,
                        speaker: task.botId
                    )
                ))
            }

            if let chronologicalSurfaces = placement.afterItemIndex[index], !chronologicalSurfaces.isEmpty {
                appendSurfaces(chronologicalSurfaces)
            }
        }

        // 块间距只在这里写入：相邻块间距对半分给上行下外补与下行上外补，首行取列表顶部留白一半；末行下外补由列表按尾部上下文补齐
        for index in rows.indices {
            if index == 0 {
                rows[index].topPadding = hasHiddenHistory ? 0 : TranscriptSpacing.splitTop(DS.TranscriptGap.listTop)
            } else {
                rows[index].topPadding = TranscriptSpacing.splitTop(
                    TranscriptSpacing.gap(rows[index - 1].block, rows[index].block)
                )
            }
            rows[index].bottomPadding = index + 1 < rows.count
                ? TranscriptSpacing.splitBottom(TranscriptSpacing.gap(rows[index].block, rows[index + 1].block))
                : 0
        }
        return rows
    }
}

extension TranscriptRowBuilder {
    /// 回复正文分段：优先使用后台预编译好的 `preparedSegments`（零主线程解析）；
    /// 冷缓存占位时短文保持整段原文，超长回复只放极轻单行占位保住 `-b0` 可定位，等后台原地回填完整分片。
    /// 仅图片类制品保留为内联图片段，视频 / 网页 / 未知类型制品转由卡片呈现。
    static func replySegments(
        text: String,
        blocks: [MarkdownBlock],
        homeDirectory: String? = nil,
        artifactMetas: [String: ArtifactMeta] = [:],
        preparedSegments: [MarkdownSegment] = []
    ) -> [MarkdownSegment] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let segments: [MarkdownSegment]
        if !preparedSegments.isEmpty {
            segments = preparedSegments
        } else {
            let hasStandaloneImage = blocks.contains { if case .image = $0 { true } else { false } }
            if hasStandaloneImage {
                segments = MarkdownDocument.segments(text, homeDirectory: homeDirectory)
            } else if text.utf8.count > MarkdownDocument.defaultReplyChunkUTF8Bytes {
                segments = [.markdown(MarkdownDocument.replyPlaceholder(text))]
            } else {
                return [.markdown(text)]
            }
        }
        return segments.filter { segment in
            guard case .image(_, let url) = segment,
                  let ref = ArtifactReference.parse(url),
                  let meta = artifactMetas[ref.id] else { return true }
            return meta.kind == ArtifactKind.image
        }
    }

    /// 汇总回复里的制品卡片项并补齐类型 / 版本 / 时长：
    /// 普通链接与裸露链接由 extractLinks 提取；非图片类型的 `![alt](artifact://id)` 也转为卡片，图片语法保留给内联大图
    static func enrichedArtifactLinks(
        from text: String,
        blocks: [MarkdownBlock],
        artifactMetas: [String: ArtifactMeta]
    ) -> [ArtifactLink] {
        var links = ArtifactReference.extractLinks(from: text)
        var seen = Set(links.map(\.reference.canonicalURLString))
        for link in artifactImageLinks(from: blocks, artifactMetas: artifactMetas) {
            guard seen.insert(link.reference.canonicalURLString).inserted else { continue }
            links.append(link)
        }
        return links.map { link in
            guard let meta = artifactMetas[link.reference.id] else { return link }
            let versionInfo = meta.versionInfo(link.reference.version) ?? meta.currentVersionInfo
            return ArtifactLink(
                title: link.title,
                reference: link.reference,
                kind: meta.kind,
                currentVersion: meta.currentVersion,
                durationMs: versionInfo?.durationMs ?? meta.currentVersionInfo?.durationMs
            )
        }
    }

    /// 从已解析的 Markdown 块中找出用图片语法引用、但实际不是图片制品的条目（视频 / 网页 / 未知类型）
    static func artifactImageLinks(
        from blocks: [MarkdownBlock],
        artifactMetas: [String: ArtifactMeta]
    ) -> [ArtifactLink] {
        blocks.flatMap { block -> [ArtifactLink] in
            switch block {
            case .image(let alt, let url):
                guard let ref = ArtifactReference.parse(url),
                      let meta = artifactMetas[ref.id],
                      meta.kind != ArtifactKind.image else { return [] }
                let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = trimmedAlt.isEmpty ? (meta.title.isEmpty ? ref.id : meta.title) : trimmedAlt
                let versionInfo = meta.versionInfo(ref.version) ?? meta.currentVersionInfo
                return [ArtifactLink(
                    title: title,
                    reference: ref,
                    kind: meta.kind,
                    currentVersion: meta.currentVersion,
                    durationMs: versionInfo?.durationMs
                )]
            case .blockQuote(let children):
                return artifactImageLinks(from: children, artifactMetas: artifactMetas)
            case .list(_, _, let items):
                return items.flatMap { artifactImageLinks(from: $0.blocks, artifactMetas: artifactMetas) }
            default:
                return []
            }
        }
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

extension View {
    /// 行上下外留白与主动消息左侧竖条：竖条连续跨越块内间距，首尾端之外的行外留白留在竖条外
    public func transcriptRowSpacing(_ row: TranscriptDisplayRow) -> some View {
        let extendsTop = row.proactiveBar == .middle || row.proactiveBar == .last
        let extendsBottom = row.proactiveBar == .first || row.proactiveBar == .middle
        return padding(.top, extendsTop ? row.topPadding : 0)
            .padding(.bottom, extendsBottom ? row.bottomPadding : 0)
            .modifier(ProactiveCalloutModifier(position: row.proactiveBar))
            .padding(.top, extendsTop ? 0 : row.topPadding)
            .padding(.bottom, extendsBottom ? 0 : row.bottomPadding)
    }
}

/// 对话行正文：通用行在这里渲染；依赖平台能力的行（用户消息、附件、交互卡片、回复操作栏）由各端的 platformRow 渲染
public struct TranscriptRowBody<PlatformRow: View>: View {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let chatFontSize: ChatFontSize
    let onRetryTask: (DispatchTask) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let platformRow: () -> PlatformRow

    public init(
        row: TranscriptDisplayRow,
        senderBot: Bot?,
        chatFontSize: ChatFontSize,
        onRetryTask: @escaping (DispatchTask) -> Void,
        onJumpToTarget: @escaping (TranscriptJumpTarget) -> Void,
        @ViewBuilder platformRow: @escaping () -> PlatformRow
    ) {
        self.row = row
        self.senderBot = senderBot
        self.chatFontSize = chatFontSize
        self.onRetryTask = onRetryTask
        self.onJumpToTarget = onJumpToTarget
        self.platformRow = platformRow
    }

    public var body: some View {
        switch row.kind {
        case .timeSeparator(let date):
            TranscriptTimeSeparator(date: date)

        case .reset(let date):
            ContextResetDivider(date: date)

        case .botPill(_, let isReply, let text):
            BotMessagePill(sender: senderBot, isReply: isReply, text: text)

        case .proactiveHeader(_, let label):
            ProactiveMessageHeader(label: label)

        case .replyHeader(_, let taskId, let quote):
            ReplyQuoteLabel(quote: quote) {
                onJumpToTarget(.userMessage(taskId: taskId))
            }

        case .replyBlock(_, let block, let imagePixelSizes):
            MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatTextSelection()

        case .replyArtifacts(_, let items):
            ArtifactCardStack(items: items)

        case .notice(let task):
            TaskStatusFooter(task: task) { onRetryTask(task) }

        // 回复正文由各端列表的原生单元格绘制，不经过这里
        case .replyMarkdown, .userMessage, .replyAttachments, .replyActions, .a2uiSurface:
            platformRow()
        }
    }
}

/// 一条可引用历史消息的原文出处（Bot 回复、用户主消息与追发共用）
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
    /// 按回复 ID 汇总长按菜单数据（文案、是否可引用、过程详情）；post 补发与空内容同样产出，由菜单自行决定是否显示各项
    public static func replyMenuSources(_ items: [PreparedTranscriptItem]) -> [String: ReplyMenuSource] {
        var result: [String: ReplyMenuSource] = [:]
        for item in items {
            guard case .reply(let task, let reply, _, let postIndex) = item.timelineItem.entry else { continue }
            let trimmed = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let process: ReplyProcessInfo? = if postIndex == nil, !task.steps.isEmpty {
                ReplyProcessInfo(steps: task.steps, startedAt: task.createdAt, finishedAt: reply.createdAt)
            } else {
                nil
            }
            guard !trimmed.isEmpty || process != nil else { continue }
            result[item.id] = ReplyMenuSource(
                replyId: item.id,
                text: reply.text,
                canQuote: postIndex == nil && !trimmed.isEmpty,
                process: process,
                date: reply.createdAt
            )
        }
        return result
    }

    /// 按引用分组 ID 索引可引用消息原文（Bot 正式回复、用户主消息与追发）；空内容与 post 补发不收录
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
