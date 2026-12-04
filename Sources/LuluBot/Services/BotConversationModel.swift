import AppKit
import Foundation
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 缓存回复文本的媒体引用提取结果（由后台预编译管线填充，视图热路径零正则与磁盘 I/O）
@MainActor
private enum ReplyAttachmentCache {
    /// 最多缓存的回复数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<String, [MediaReference]>(capacity: capacity)

    static func cachedAttachments(for markdown: String) -> [MediaReference]? {
        storage[markdown]
    }

    static func store(_ attachments: [MediaReference], for markdown: String) {
        storage[markdown] = attachments
    }
}

/// 缓存用户消息文本段的实体标注结果（由后台预编译管线填充，视图热路径零正则与 NSDataDetector）
@MainActor
private enum UserTextEntityCache {
    /// 最多缓存的用户文本段数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<String, AttributedString>(capacity: capacity)

    static func cachedAttributed(for text: String) -> AttributedString? {
        storage[text]
    }

    static func store(_ attributed: AttributedString, for text: String) {
        storage[text] = attributed
    }
}

/// 单个时间线条目的后台预编译渲染载荷：主线程渲染热路径严格零磁盘 I/O、零正则、零 Markdown 解析
private struct PreparedTranscriptItem: Identifiable, Equatable {
    let timelineItem: TranscriptTimelineItem
    /// 已解析并预着色行内代码的 Markdown 块（仅回复条目非空）
    let markdownBlocks: [MarkdownBlock]
    /// 回复附带的媒体/文件引用（已在后台完成正则提取与文件存在性过滤）
    let attachments: [MediaReference]
    /// 该条目内所有本地图片（内联图 + 附件图）的像素尺寸（path -> pixelSize）
    let imagePixelSizes: [String: CGSize]
    /// 该条目内所有本地文件引用的可达性（path -> exists），避免气泡与卡片在主线程调 fileExists
    let reachableFilePaths: Set<String>
    /// 文件卡片副标题缓存（path -> "PDF · 1.2 MB"），避免在主线程调 attributesOfItem
    let fileSubtitles: [String: String]
    /// 用户消息文本段的实体标注缓存（原文 -> 带链接样式的 AttributedString）
    let userAttributedTexts: [String: AttributedString]
    /// 是否已完成全部后台预编译（未完成的占位项不可在后续刷新中被直接复用）
    let isFullyPrepared: Bool

    var id: String { timelineItem.id }
}

/// 扁平化的单行列表渲染项：将长回复按顶层 Markdown 块拆分为细粒度 List 行，避免滚入长回复时单帧实例化整棵子树
struct TranscriptDisplayRow: Identifiable, Equatable {
    /// 主动推送消息在扁平多行中的位置，用于绘制连续且首尾圆角闭合的左侧竖条
    enum ProactiveBarPosition: Equatable {
        /// 单行（首尾均圆角）
        case single
        /// 首行（顶部圆角，底部延伸覆盖行间距）
        case first
        /// 中间行（上下无圆角，连续覆盖行间距）
        case middle
        /// 末行（顶部衔接上行，底部圆角且不延伸到与下条消息的空隙）
        case last
    }

    enum Kind: Equatable {
        case timeSeparator(date: Date, isFirst: Bool)
        case reset(date: Date)
        case botPill(senderBotId: String, isReply: Bool, text: String)
        /// 系统事件消息（如 A2UI 交互卡片回调）：居中弱化样式，不渲染为用户气泡
        case systemMessage(text: String, date: Date)
        case userMessage(prompt: String, segments: [MessageSegment]?, date: Date, imSource: IMMessageSource?, reachableFilePaths: Set<String>, attributedTexts: [String: AttributedString])
        /// 主动推送 / 定时任务回复的顶部来源标签行
        case proactiveHeader(replyId: String, label: String?)
        case replyHeader(replyId: String, taskId: String, quote: String?, steps: [TaskStep], startedAt: Date, finishedAt: Date)
        /// 群聊成员的发言：头像 + 名字 + 整条气泡（不拆块、不显示过程）
        case groupReply(replyId: String, senderBotId: String, blocks: [MarkdownBlock], fallbackText: String, attachments: [MediaReference], imagePixelSizes: [String: CGSize], fileSubtitles: [String: String])
        case replyBlock(replyId: String, block: MarkdownBlock, imagePixelSizes: [String: CGSize])
        case replyFallbackText(replyId: String, text: String)
        case replyAttachments(replyId: String, items: [MediaReference], imagePixelSizes: [String: CGSize], fileSubtitles: [String: String])
        /// isIndented：群聊里与气泡左缘对齐（让出头像位）
        case replyActions(replyId: String, taskId: String, text: String, date: Date, isIndented: Bool)
        case notice(task: DispatchTask)
        /// 内联 A2UI 交互卡片（interactive 卡片及已提交/已取消的 blocking 卡片留痕）
        case a2uiSurface(surfaceId: String)

        /// 属于某条回复的行返回该回复 ID
        var replyId: String? {
            switch self {
            case .proactiveHeader(let id, _),
                 .replyHeader(let id, _, _, _, _, _),
                 .groupReply(let id, _, _, _, _, _, _),
                 .replyBlock(let id, _, _),
                 .replyFallbackText(let id, _),
                 .replyAttachments(let id, _, _, _),
                 .replyActions(let id, _, _, _, _):
                return id
            default:
                return nil
            }
        }
    }

    let id: String
    let kind: Kind
    let bottomPadding: CGFloat
    /// 主动推送消息的左侧竖条位置（nil 表示普通消息）
    var proactiveBar: ProactiveBarPosition? = nil
}

/// 单个 Bot 独立的对话状态模型：
/// - 细粒度 Observation 隔离：后台 Bot 更新步骤或任务时，绝不触发其他 Bot 的对话重算
/// - 后台预编译管线：Markdown 解析、附件提取、图片头尺寸与文件属性均在后台线程完成
/// - 扁平块行输出：将长回复拆分为细粒度 `displayRows`，供 SwiftUI List 增量复用
@MainActor
@Observable
final class BotConversationModel {
    /// 首次渲染默认展示的最近对话轮数
    static let initialVisibleTurnLimit = 20

    let botId: String

    @ObservationIgnored private var tasks: [DispatchTask] = []
    @ObservationIgnored private var surfaces: [BotSurface] = []
    @ObservationIgnored private var visibleTurnLimit: Int = initialVisibleTurnLimit
    @ObservationIgnored private var preparedItems: [PreparedTranscriptItem] = []
    @ObservationIgnored private var chatFontSize: ChatFontSize = .medium

    private(set) var hiddenCount: Int = 0
    /// 展平后的细粒度列表行（直接供 SwiftUI List 渲染）
    private(set) var displayRows: [TranscriptDisplayRow] = []
    /// 新发送的消息或插话变化时更新，用于驱动对话滚底
    private(set) var latestUserKey: String?
    /// 最早的进行中任务创建时间（nil 表示当前无思考中任务）
    private(set) var pendingStartDate: Date?
    /// 当前进行中任务数（仅用于区分「点击重试进入 pending」与「收到回复完成」）
    private(set) var pendingCount: Int = 0
    /// 新收到且已完成预编译的回复 ID（首次载入、加载更早消息不更新），用于驱动收到回复时的智能滚动
    private(set) var arrivedReplyId: String?

    /// 追踪新回复到达与后台预编译完成后的发布时机
    @ObservationIgnored private var arrivalTracker = ReplyArrivalTracker()

    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    init(botId: String) {
        self.botId = botId
    }

    /// 当该 Bot 的任务数组发生变化时更新（相同则直接跳过，零触发）
    func update(tasks nextTasks: [DispatchTask]) {
        // 首次载入历史（即使为空）不算收到回复，标记已初始化后再检测后续到达
        let detectsArrival = arrivalTracker.consumeDetectsArrival()
        guard tasks != nextTasks else { return }
        tasks = nextTasks
        rebuildPreparedItems(detectsArrival: detectsArrival)
    }

    /// 当该 Bot 的交互卡片列表发生变化时更新展示行
    func update(surfaces nextSurfaces: [BotSurface]) {
        guard surfaces != nextSurfaces else { return }
        surfaces = nextSurfaces
        displayRows = Self.flatten(preparedItems, surfaces: surfaces, hasHiddenHistory: hiddenCount > 0)
    }

    /// 展开更早一页历史消息
    func loadMore() {
        guard hiddenCount > 0 else { return }
        visibleTurnLimit += Self.initialVisibleTurnLimit
        rebuildPreparedItems()
    }

    /// 展开全部历史消息（供基准测试使用）
    func loadAll() {
        let target = max(visibleTurnLimit, tasks.count)
        guard target != visibleTurnLimit else { return }
        visibleTurnLimit = target
        rebuildPreparedItems()
    }

    /// 在当前已展开的 `displayRows` 中解析跳转目标对应的首个行 ID
    func resolveRowId(for target: TranscriptJumpTarget) -> String? {
        TranscriptJumpResolver.resolveRowId(
            for: target,
            in: displayRows,
            rowId: \.id,
            replyId: \.kind.replyId
        )
    }

    /// 定位跳转目标的行 ID；若目标位于未展开的更早历史中，自动扩大可见范围加载后再返回行 ID
    func revealAndResolveRowId(for target: TranscriptJumpTarget) -> (rowId: String, didExpandHistory: Bool)? {
        if let existing = resolveRowId(for: target) {
            return (existing, false)
        }
        guard let requiredLimit = TranscriptJumpResolver.requiredVisibleLimit(
            for: target,
            in: tasks,
            currentLimit: visibleTurnLimit,
            pageSize: Self.initialVisibleTurnLimit
        ), requiredLimit > visibleTurnLimit else {
            return nil
        }
        visibleTurnLimit = requiredLimit
        rebuildPreparedItems()
        guard let resolved = resolveRowId(for: target) else { return nil }
        return (resolved, true)
    }

    /// 语言或字号切换时重建展示项
    func invalidateLocalizedCache(chatFontSize nextFontSize: ChatFontSize? = nil) {
        if let nextFontSize { chatFontSize = nextFontSize }
        preparedItems = []
        rebuildPreparedItems()
    }

    private func rebuildPreparedItems(detectsArrival: Bool = false) {
        let displayed: [DispatchTask]
        if tasks.count <= visibleTurnLimit {
            displayed = tasks
        } else {
            displayed = Array(tasks.suffix(visibleTurnLimit))
        }
        hiddenCount = max(0, tasks.count - displayed.count)

        let pending = displayed.filter { $0.status.isPending }
        pendingCount = pending.count
        pendingStartDate = pending.min(by: { $0.createdAt < $1.createdAt })?.createdAt
        // 新发送的消息（新任务或插话）都会改变它，用来触发滚底；Bot 主动消息不是用户发送的，不滚底
        latestUserKey = displayed.last { $0.status != .contextReset && !$0.isProactive }.map { "\($0.id)-\($0.followUps.count)" }

        let timeline = TranscriptTimelineItem.build(for: displayed)
        let latestReplyId = timeline.last { $0.entry.isReply }?.id
        arrivalTracker.recordTimeline(latestReplyId: latestReplyId, detectsArrival: detectsArrival)
        let existingById = Dictionary(uniqueKeysWithValues: preparedItems.map { ($0.id, $0) })

        var immediateItems: [PreparedTranscriptItem] = []
        immediateItems.reserveCapacity(timeline.count)
        var pendingJobs: [BackgroundPrepareJob] = []

        for item in timeline {
            // 仅当同一条目的时间线数据未变且上次已完整预编译时才直接复用（未完成的占位项必须继续走预编译）
            if let existing = existingById[item.id], existing.isFullyPrepared, existing.timelineItem == item {
                immediateItems.append(existing)
                continue
            }

            switch item.entry {
            case .reply(_, let reply, _, _):
                let cachedBlocks = MarkdownCache.cachedBlocks(for: reply.text)
                let cachedAttachments = ReplyAttachmentCache.cachedAttachments(for: reply.text)
                if let blocks = cachedBlocks, let attachments = cachedAttachments {
                    let (pixelSizes, subtitles, missingImages, missingSubtitles) = collectCachedMedia(
                        blocks: blocks,
                        attachments: attachments
                    )
                    let needsMediaJob = !missingImages.isEmpty || !missingSubtitles.isEmpty
                    immediateItems.append(PreparedTranscriptItem(
                        timelineItem: item,
                        markdownBlocks: blocks,
                        attachments: attachments,
                        imagePixelSizes: pixelSizes,
                        reachableFilePaths: Set(attachments.filter { $0.url.isFileURL }.map { $0.url.path }),
                        fileSubtitles: subtitles,
                        userAttributedTexts: [:],
                        isFullyPrepared: !needsMediaJob
                    ))
                    if needsMediaJob {
                        pendingJobs.append(.mediaOnly(
                            itemId: item.id,
                            markdown: reply.text,
                            imageURLs: missingImages,
                            fileURLs: missingSubtitles
                        ))
                    }
                } else {
                    // 冷缓存：先放占位空块（绝不在主线程同步解析或做 fileExists），由后台高优任务毫秒级回填
                    immediateItems.append(PreparedTranscriptItem(
                        timelineItem: item,
                        markdownBlocks: cachedBlocks ?? [],
                        attachments: cachedAttachments ?? [],
                        imagePixelSizes: [:],
                        reachableFilePaths: [],
                        fileSubtitles: [:],
                        userAttributedTexts: [:],
                        isFullyPrepared: false
                    ))
                    pendingJobs.append(.fullReply(itemId: item.id, markdown: reply.text))
                }

            case .user(let task):
                let filePaths = Self.localTokenPaths(in: task.segments)
                let cachedReachable = MediaAssetCache.shared.cachedReachablePaths(from: filePaths)
                let textFragments = (task.senderBotId == nil && !task.isSystemMessage)
                    ? Self.extractUserTextFragments(prompt: task.userFacingPrompt, segments: task.segments)
                    : []
                let (cachedTexts, uncachedTexts) = Self.collectCachedUserTexts(from: textFragments)
                let needsUserJob = !cachedReachable.uncached.isEmpty || !uncachedTexts.isEmpty
                immediateItems.append(PreparedTranscriptItem(
                    timelineItem: item,
                    markdownBlocks: [],
                    attachments: [],
                    imagePixelSizes: [:],
                    reachableFilePaths: cachedReachable.reachable,
                    fileSubtitles: [:],
                    userAttributedTexts: cachedTexts,
                    isFullyPrepared: !needsUserJob
                ))
                if needsUserJob {
                    pendingJobs.append(.userMessage(
                        itemId: item.id,
                        paths: cachedReachable.uncached,
                        textFragments: uncachedTexts
                    ))
                }

            case .followUp(_, let followUp):
                let filePaths = Self.localTokenPaths(in: followUp.segments)
                let cachedReachable = MediaAssetCache.shared.cachedReachablePaths(from: filePaths)
                let textFragments = Self.extractUserTextFragments(prompt: followUp.userFacingPrompt, segments: followUp.segments)
                let (cachedTexts, uncachedTexts) = Self.collectCachedUserTexts(from: textFragments)
                let needsFollowUpJob = !cachedReachable.uncached.isEmpty || !uncachedTexts.isEmpty
                immediateItems.append(PreparedTranscriptItem(
                    timelineItem: item,
                    markdownBlocks: [],
                    attachments: [],
                    imagePixelSizes: [:],
                    reachableFilePaths: cachedReachable.reachable,
                    fileSubtitles: [:],
                    userAttributedTexts: cachedTexts,
                    isFullyPrepared: !needsFollowUpJob
                ))
                if needsFollowUpJob {
                    pendingJobs.append(.userMessage(
                        itemId: item.id,
                        paths: cachedReachable.uncached,
                        textFragments: uncachedTexts
                    ))
                }

            case .notice, .reset:
                immediateItems.append(PreparedTranscriptItem(
                    timelineItem: item,
                    markdownBlocks: [],
                    attachments: [],
                    imagePixelSizes: [:],
                    reachableFilePaths: [],
                    fileSubtitles: [:],
                    userAttributedTexts: [:],
                    isFullyPrepared: true
                ))
            }
        }

        if preparedItems != immediateItems {
            preparedItems = immediateItems
            displayRows = Self.flatten(immediateItems, surfaces: surfaces, hasHiddenHistory: hiddenCount > 0)
        }

        publishArrivedReplyIfReady(pendingItemIds: Set(pendingJobs.map(\.itemId)))

        prepareTask?.cancel()
        prepareTask = nil
        guard !pendingJobs.isEmpty else { return }

        generation &+= 1
        let targetGen = generation
        let language = L10n.resolved
        let codePointSize = chatFontSize.codePointSize

        let jobsSnapshot = pendingJobs
        prepareTask = Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                Self.executeBackgroundJobs(jobsSnapshot, language: language, codePointSize: codePointSize)
            }.value
            guard !Task.isCancelled, let self, self.generation == targetGen else { return }
            self.applyBackgroundResults(results)
        }
    }

    private func collectCachedMedia(
        blocks: [MarkdownBlock],
        attachments: [MediaReference]
    ) -> (
        pixelSizes: [String: CGSize],
        subtitles: [String: String],
        missingImages: [URL],
        missingSubtitles: [URL]
    ) {
        let imageURLs = ImagePixelSize.localImageURLs(in: blocks)
            + attachments.filter { $0.kind == .image && $0.url.isFileURL }.map(\.url)
        var pixelSizes: [String: CGSize] = [:]
        var missingImages: [URL] = []
        for url in imageURLs {
            if let size = MediaAssetCache.shared.cachedImageSize(for: url) {
                pixelSizes[url.path] = size
            } else {
                missingImages.append(url)
            }
        }
        var subtitles: [String: String] = [:]
        var missingSubtitles: [URL] = []
        for item in attachments where item.kind == .file && item.url.isFileURL {
            if let cached = MediaAssetCache.shared.cachedFileSubtitle(for: item.url) {
                subtitles[item.url.path] = cached
            } else {
                missingSubtitles.append(item.url)
            }
        }
        return (pixelSizes, subtitles, missingImages, missingSubtitles)
    }

    private func applyBackgroundResults(_ results: [BackgroundPrepareResult]) {
        guard !results.isEmpty else { return }
        let byId = Dictionary(uniqueKeysWithValues: results.map { ($0.itemId, $0) })
        var updated = preparedItems
        var changed = false

        for index in updated.indices {
            let item = updated[index]
            guard let res = byId[item.id] else { continue }
            // 回填全局内存缓存，后续任何地方都是 O(1) 命中
            if let markdown = res.markdown {
                if let blocks = res.blocks {
                    MarkdownCache.store(blocks, for: markdown)
                }
                if let attachments = res.attachments {
                    ReplyAttachmentCache.store(attachments, for: markdown)
                }
            }
            for (path, size) in res.imagePixelSizes {
                MediaAssetCache.shared.storeImageSize(size, forPath: path)
            }
            for (path, exists) in res.reachabilityUpdates {
                MediaAssetCache.shared.storeReachability(exists, forPath: path)
            }
            for (path, subtitle) in res.fileSubtitles {
                MediaAssetCache.shared.storeFileSubtitle(subtitle, forPath: path)
            }
            for (rawText, attributed) in res.userAttributedTexts {
                UserTextEntityCache.store(attributed, for: rawText)
            }

            let mergedSizes = item.imagePixelSizes.merging(res.imagePixelSizes) { _, new in new }
            let mergedSubtitles = item.fileSubtitles.merging(res.fileSubtitles) { _, new in new }
            let mergedUserTexts = item.userAttributedTexts.merging(res.userAttributedTexts) { _, new in new }
            var mergedReachable = item.reachableFilePaths
            for (path, exists) in res.reachabilityUpdates {
                if exists { mergedReachable.insert(path) } else { mergedReachable.remove(path) }
            }
            if let attachments = res.attachments {
                for ref in attachments where ref.url.isFileURL {
                    mergedReachable.insert(ref.url.path)
                }
            }

            let nextItem = PreparedTranscriptItem(
                timelineItem: item.timelineItem,
                markdownBlocks: res.blocks ?? item.markdownBlocks,
                attachments: res.attachments ?? item.attachments,
                imagePixelSizes: mergedSizes,
                reachableFilePaths: mergedReachable,
                fileSubtitles: mergedSubtitles,
                userAttributedTexts: mergedUserTexts,
                isFullyPrepared: true
            )
            if nextItem != item {
                updated[index] = nextItem
                changed = true
            }
        }

        if changed {
            preparedItems = updated
            displayRows = Self.flatten(updated, surfaces: surfaces, hasHiddenHistory: hiddenCount > 0)
        }
        publishArrivedReplyIfReady(pendingItemIds: [])
    }

    /// 新回复的后台预编译完成后才发布，避免按占位行测量高度误判
    private func publishArrivedReplyIfReady(pendingItemIds: Set<String>) {
        if let id = arrivalTracker.publishIfReady(pendingItemIds: pendingItemIds) {
            arrivedReplyId = id
        }
    }

    /// 将预编译条目展平为细粒度行（保持与原排版像素级一致的间距），并插入内联 A2UI 交互卡片
    private static func flatten(
        _ items: [PreparedTranscriptItem],
        surfaces: [BotSurface],
        hasHiddenHistory: Bool = false
    ) -> [TranscriptDisplayRow] {
        var rows: [TranscriptDisplayRow] = []
        rows.reserveCapacity(items.count * 3)

        let placement = TranscriptSurfacePlacement.plan(
            items: items.map(\.timelineItem),
            surfaces: surfaces,
            hasHiddenHistory: hasHiddenHistory
        )
        var emittedSurfaceIds = Set<String>()

        func appendSurfaces(_ list: [BotSurface], bottomPadding: CGFloat) {
            for surface in list where emittedSurfaceIds.insert(surface.id).inserted {
                rows.append(TranscriptDisplayRow(
                    id: "surface-\(surface.id)",
                    kind: .a2uiSurface(surfaceId: surface.id),
                    bottomPadding: bottomPadding
                ))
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
                    rows.append(TranscriptDisplayRow(
                        id: item.id,
                        kind: .systemMessage(text: task.userFacingPrompt, date: task.createdAt),
                        bottomPadding: entryBottom
                    ))
                } else {
                    rows.append(TranscriptDisplayRow(
                        id: item.id,
                        kind: .userMessage(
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
                let showsActions = !isPost
                let hasAttachments = !item.attachments.isEmpty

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
                        bottomPadding: DS.Spacing.xs
                    ))
                    rows.append(TranscriptDisplayRow(
                        id: "\(item.id)-act",
                        kind: .replyActions(replyId: item.id, taskId: task.id, text: reply.text, date: reply.createdAt, isIndented: true),
                        bottomPadding: entryBottom
                    ))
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
                                ? ((hasAttachments || showsActions) ? DS.Spacing.md : entryBottom)
                                : MarkdownView.blockSpacing
                            rows.append(TranscriptDisplayRow(
                                id: "\(item.id)-b\(idx)",
                                kind: .replyBlock(replyId: item.id, block: block, imagePixelSizes: item.imagePixelSizes),
                                bottomPadding: pad
                            ))
                        }
                    } else if !reply.text.isEmpty {
                        let pad: CGFloat = (hasAttachments || showsActions) ? DS.Spacing.md : entryBottom
                        rows.append(TranscriptDisplayRow(
                            id: "\(item.id)-txt",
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
                            appendSurfaces(linked, bottomPadding: showsActions ? DS.Spacing.md : entryBottom)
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

    private static func localTokenPaths(in segments: [MessageSegment]?) -> [String] {
        guard let segments else { return [] }
        return segments.compactMap { seg in
            guard case .token(let token) = seg, token.kind != .url, let url = token.openURL, url.isFileURL else {
                return nil
            }
            return url.path
        }
    }

    /// 提取用户气泡实际会渲染的纯文本片段，与 SentMessageContentView 的拆行规则严格一致
    private static func extractUserTextFragments(prompt: String, segments: [MessageSegment]?) -> [String] {
        let effective: [MessageSegment]
        if let segments, segments.hasContent {
            effective = segments
        } else if !prompt.isEmpty {
            effective = [.text(prompt)]
        } else {
            return []
        }

        if effective.inlineTokens.isEmpty {
            let plain = effective.plainText
            return plain.isEmpty ? [] : [plain]
        }

        var fragments: [String] = []
        for segment in effective {
            guard case .text(let s) = segment else { continue }
            for part in s.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = String(part).trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    fragments.append(trimmed)
                }
            }
        }
        return fragments
    }

    /// 从内存缓存拆分已命中与待后台预编译的用户文本片段
    private static func collectCachedUserTexts(from fragments: [String]) -> (cached: [String: AttributedString], uncached: [String]) {
        var cached: [String: AttributedString] = [:]
        var uncached: [String] = []
        var seenUncached = Set<String>()
        for text in fragments {
            if let hit = UserTextEntityCache.cachedAttributed(for: text) {
                cached[text] = hit
            } else if seenUncached.insert(text).inserted {
                uncached.append(text)
            }
        }
        return (cached, uncached)
    }

    /// 后台预编译用户消息文本：识别链接与本地路径，在品牌底色上统一渲染为白色 + 下划线
    nonisolated private static func annotateUserBubbleText(_ text: String) -> AttributedString {
        TextEntityDetector.annotate(text, applyEntity: { _, piece in
            piece.swiftUI.foregroundColor = BrandTheme.onAccent
            piece.swiftUI.underlineStyle = .single
        })
    }

    // MARK: - 后台纯计算与 I/O

    private enum BackgroundPrepareJob: Sendable {
        case fullReply(itemId: String, markdown: String)
        case mediaOnly(itemId: String, markdown: String, imageURLs: [URL], fileURLs: [URL])
        case userMessage(itemId: String, paths: [String], textFragments: [String])

        var itemId: String {
            switch self {
            case .fullReply(let itemId, _), .mediaOnly(let itemId, _, _, _), .userMessage(let itemId, _, _):
                return itemId
            }
        }
    }

    private struct BackgroundPrepareResult: Sendable {
        let itemId: String
        let markdown: String?
        let blocks: [MarkdownBlock]?
        let attachments: [MediaReference]?
        let imagePixelSizes: [String: CGSize]
        let reachabilityUpdates: [String: Bool]
        let fileSubtitles: [String: String]
        let userAttributedTexts: [String: AttributedString]
    }

    nonisolated private static func executeBackgroundJobs(
        _ jobs: [BackgroundPrepareJob],
        language: ResolvedLanguage,
        codePointSize: CGFloat
    ) -> [BackgroundPrepareResult] {
        jobs.map { job in
            switch job {
            case .fullReply(let itemId, let markdown):
                let blocks = MarkdownCache.parseAndStyle(markdown, codePointSize: codePointSize)
                let inlineURLs = ImagePixelSize.localImageURLs(in: blocks)
                let inlineSet = Set(inlineURLs.map(\.standardizedFileURL))
                let linkedFileURLs = MarkdownDocument.linkedLocalFileURLs(in: blocks)
                let attachments = MediaReferenceExtractor.extract(
                    from: markdown,
                    excludingURLs: inlineSet,
                    excludingLinkedFileURLs: linkedFileURLs
                )
                let allImages = Set(inlineURLs + attachments.filter { $0.kind == .image && $0.url.isFileURL }.map(\.url))
                var pixelSizes: [String: CGSize] = [:]
                for url in allImages {
                    if let size = ImagePixelSize.read(at: url) {
                        pixelSizes[url.path] = size
                    }
                }
                var subtitles: [String: String] = [:]
                for ref in attachments where ref.kind == .file && ref.url.isFileURL {
                    subtitles[ref.url.path] = computeFileSubtitle(for: ref.url, language: language)
                }
                return BackgroundPrepareResult(
                    itemId: itemId,
                    markdown: markdown,
                    blocks: blocks,
                    attachments: attachments,
                    imagePixelSizes: pixelSizes,
                    reachabilityUpdates: [:],
                    fileSubtitles: subtitles,
                    userAttributedTexts: [:]
                )

            case .mediaOnly(let itemId, let markdown, let imageURLs, let fileURLs):
                var pixelSizes: [String: CGSize] = [:]
                for url in Set(imageURLs) {
                    if let size = ImagePixelSize.read(at: url) {
                        pixelSizes[url.path] = size
                    }
                }
                var subtitles: [String: String] = [:]
                for url in Set(fileURLs) {
                    subtitles[url.path] = computeFileSubtitle(for: url, language: language)
                }
                return BackgroundPrepareResult(
                    itemId: itemId,
                    markdown: markdown,
                    blocks: nil,
                    attachments: nil,
                    imagePixelSizes: pixelSizes,
                    reachabilityUpdates: [:],
                    fileSubtitles: subtitles,
                    userAttributedTexts: [:]
                )

            case .userMessage(let itemId, let paths, let textFragments):
                var updates: [String: Bool] = [:]
                for path in Set(paths) {
                    updates[path] = RemoteFiles.exists(path)
                }
                var attributed: [String: AttributedString] = [:]
                for text in Set(textFragments) {
                    attributed[text] = annotateUserBubbleText(text)
                }
                return BackgroundPrepareResult(
                    itemId: itemId,
                    markdown: nil,
                    blocks: nil,
                    attachments: nil,
                    imagePixelSizes: [:],
                    reachabilityUpdates: updates,
                    fileSubtitles: [:],
                    userAttributedTexts: attributed
                )
            }
        }
    }

    nonisolated static func computeFileSubtitle(for url: URL, language: ResolvedLanguage) -> String {
        let ext = url.pathExtension.uppercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = attrs?[.size] as? Int64
        let sizeText = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (ext.isEmpty ? nil : ext, sizeText) {
        case let (e?, s?): return "\(e) · \(s)"
        case let (e?, nil): return e
        case let (nil, s?): return s
        case (nil, nil): return language == .zhHans ? "文件" : "File"
        }
    }
}
