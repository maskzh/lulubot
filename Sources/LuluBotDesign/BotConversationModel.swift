import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Observation
import SwiftUI

/// 缓存回复文本的媒体引用提取结果（由后台预编译管线填充，视图热路径零正则与磁盘 I/O）
@MainActor
private enum ReplyAttachmentCache {
    private struct CacheKey: Hashable {
        let markdown: String
        let homeDirectory: String?
    }

    /// 最多缓存的回复数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<CacheKey, [MediaReference]>(capacity: capacity)

    static func cachedAttachments(for markdown: String, homeDirectory: String?) -> [MediaReference]? {
        storage[CacheKey(markdown: markdown, homeDirectory: homeDirectory)]
    }

    static func store(_ attachments: [MediaReference], for markdown: String, homeDirectory: String?) {
        storage[CacheKey(markdown: markdown, homeDirectory: homeDirectory)] = attachments
    }
}

/// 缓存回复正文的后台分片结果（由后台预编译管线填充，列表热路径零 Document 解析）
@MainActor
private enum ReplySegmentCache {
    private struct CacheKey: Hashable {
        let markdown: String
        let homeDirectory: String?
    }

    /// 最多缓存的回复分片数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<CacheKey, [MarkdownSegment]>(capacity: capacity)

    static func cachedSegments(for markdown: String, homeDirectory: String?) -> [MarkdownSegment]? {
        storage[CacheKey(markdown: markdown, homeDirectory: homeDirectory)]
    }

    static func store(_ segments: [MarkdownSegment], for markdown: String, homeDirectory: String?) {
        storage[CacheKey(markdown: markdown, homeDirectory: homeDirectory)] = segments
    }
}

/// 缓存用户消息文本段的实体标注结果（由后台预编译管线填充，视图热路径零正则与 NSDataDetector）
@MainActor
private enum UserTextEntityCache {
    private struct CacheKey: Hashable {
        let text: String
        let homeDirectory: String?
    }

    /// 最多缓存的用户文本段数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<CacheKey, AttributedString>(capacity: capacity)

    static func cachedAttributed(for text: String, homeDirectory: String?) -> AttributedString? {
        storage[CacheKey(text: text, homeDirectory: homeDirectory)]
    }

    static func store(_ attributed: AttributedString, for text: String, homeDirectory: String?) {
        storage[CacheKey(text: text, homeDirectory: homeDirectory)] = attributed
    }
}

/// 单个 Bot 独立的对话状态模型：
/// - 细粒度 Observation 隔离：后台 Bot 更新步骤或任务时，绝不触发其他 Bot 的对话重算
/// - 后台预编译管线：Markdown 解析、附件提取、图片头尺寸与文件属性均在后台线程完成
/// - 扁平块行输出：将长回复拆分为细粒度 `displayRows`，供 SwiftUI List 增量复用
@MainActor
@Observable
public final class BotConversationModel {
    /// 首次渲染默认展示的最近对话轮数
    public static let initialVisibleTurnLimit = 20

    public let botId: String
    /// 探测本地文件是否存在（Mac 远程模式与 iOS 下文件在 server 上，视为存在）
    @ObservationIgnored private let fileExists: @Sendable (String) -> Bool

    @ObservationIgnored private var tasks: [DispatchTask] = []
    @ObservationIgnored private var surfaces: [BotSurface] = []
    /// 从 server 分页加载的更早任务（正序，早于推送窗口）
    @ObservationIgnored private var earlierTasks: [DispatchTask] = []
    /// 随更早任务一起归档的卡片
    @ObservationIgnored private var earlierSurfaces: [BotSurface] = []
    @ObservationIgnored private var visibleTurnLimit: Int = initialVisibleTurnLimit
    @ObservationIgnored private var preparedItems: [PreparedTranscriptItem] = []
    /// 上次预编译使用的远程主目录（切换 server 后需按新主目录重算 ~ 路径）
    @ObservationIgnored private var preparedHomeDirectory: String?
    @ObservationIgnored private var chatFontSize: ChatFontSize = .medium
    @ObservationIgnored private var earlierLoadTask: Task<Void, Never>?

    /// 更早一页历史的加载器（由 App / iOS 接到 server 的 taskHistory 请求）
    public var earlierHistoryLoader: (@MainActor (String, String?, Int) async -> TaskHistoryPage?)?

    public private(set) var hiddenCount: Int = 0
    /// 正在向 server 请求更早一页
    public private(set) var isLoadingEarlier = false
    /// 服务端是否还有更早的分页；nil 表示还没确认过（按推送窗口是否已满推断）
    public private(set) var serverHasEarlierHistory: Bool?
    /// 展平后的细粒度列表行（直接供 SwiftUI List 渲染）
    public private(set) var displayRows: [TranscriptDisplayRow] = []
    /// 按引用分组 ID 索引的可引用消息原文（Bot 回复与用户消息共用，随 preparedItems 同步缓存）
    public private(set) var quoteSources: [String: QuoteSource] = [:]
    /// 按回复 ID 索引的长按菜单数据（文本、引用能力与过程详情，随 preparedItems 同步缓存）
    public private(set) var replyMenuSources: [String: ReplyMenuSource] = [:]
    /// 新发送的消息或插话变化时更新，用于驱动对话滚底
    public private(set) var latestUserKey: String?
    /// 最早的进行中任务创建时间（nil 表示当前无思考中任务）
    public private(set) var pendingStartDate: Date?
    /// Agent 运行态处于 working 时的起始时间（按会话细粒度隔离，仅在本会话状态变化时写入）
    private var runtimeWorkingStartDate: Date?
    /// 底部思考态起始时间：有进行中任务时取最早任务时间；任务已结单但 Agent 仍在运行时继续展示直至回到 idle
    public var thinkingStartDate: Date? { pendingStartDate ?? runtimeWorkingStartDate }
    /// 当前进行中任务数（仅用于区分「点击重试进入 pending」与「收到回复完成」）
    public private(set) var pendingCount: Int = 0
    /// 新收到且已完成预编译的回复 ID（首次载入、加载更早消息不更新），用于驱动收到回复时的智能滚动
    public private(set) var arrivedReplyId: String?

    /// 追踪新回复到达与后台预编译完成后的发布时机
    @ObservationIgnored private var arrivalTracker = ReplyArrivalTracker()

    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    /// 回复下方是否常驻操作栏行（见 `TranscriptRowBuilder.rows`）
    @ObservationIgnored private let showsReplyActions: Bool
    /// 当前连接所属 server 主目录读取闭包（多服按连接实例隔离，不再读全局静态变量）
    @ObservationIgnored private let homeDirectoryProvider: @Sendable () -> String?
    /// 当前连接镜像里的制品元数据读取闭包（用于内联图片尺寸与卡片类型，严格按当前连接解析）
    @ObservationIgnored private let artifactMetaProvider: @MainActor (String) -> ArtifactMeta?

    public init(
        botId: String,
        fileExists: @escaping @Sendable (String) -> Bool,
        homeDirectory: @escaping @Sendable () -> String? = { nil },
        showsReplyActions: Bool = true,
        artifactMetaProvider: @escaping @MainActor (String) -> ArtifactMeta? = { _ in nil }
    ) {
        self.botId = botId
        self.fileExists = fileExists
        self.homeDirectoryProvider = homeDirectory
        self.showsReplyActions = showsReplyActions
        self.artifactMetaProvider = artifactMetaProvider
    }

    /// 当前展示范围：更早分页 + 推送窗口，按 id 去重
    private var combinedTasks: [DispatchTask] {
        guard !earlierTasks.isEmpty else { return tasks }
        let liveIds = Set(tasks.map(\.id))
        return earlierTasks.filter { !liveIds.contains($0.id) } + tasks
    }

    /// 更早分页归档的卡片 + 当前卡片，按 id 去重（当前卡片优先，状态更新）
    private var combinedSurfaces: [BotSurface] {
        guard !earlierSurfaces.isEmpty else { return surfaces }
        let liveIds = Set(surfaces.map(\.id))
        return earlierSurfaces.filter { !liveIds.contains($0.id) } + surfaces
    }

    /// 是否展示「加载更早」：本地还有未展开的，或服务端可能还有更早的
    public var hasEarlierMessages: Bool {
        hiddenCount > 0
            || (serverHasEarlierHistory ?? (combinedTasks.count >= EngineProtocol.historyLimitPerConversation))
    }

    /// 按 id 取卡片（含历史归档卡片）
    public func surface(id: String) -> BotSurface? {
        surfaces.first { $0.id == id } ?? earlierSurfaces.first { $0.id == id }
    }

    /// 是否为仅存在于历史归档里的卡片（渲染为只读）
    public func isArchivedSurface(id: String) -> Bool {
        !surfaces.contains { $0.id == id } && earlierSurfaces.contains { $0.id == id }
    }

    /// 当该 Bot 的任务数组发生变化时更新（相同则直接跳过，零触发）
    public func update(tasks nextTasks: [DispatchTask]) {
        // 首次载入历史（即使为空）不算收到回复，标记已初始化后再检测后续到达
        let detectsArrival = arrivalTracker.consumeDetectsArrival()
        guard tasks != nextTasks else { return }
        tasks = nextTasks
        rebuildPreparedItems(detectsArrival: detectsArrival)
    }

    /// 同步该 Bot 的运行态（仅在 working 起止时间实际变化时写入，保持细粒度 Observation 隔离）
    public func update(runtimeStatus: BotRuntimeStatus?) {
        let next: Date? = runtimeStatus?.state == .working
            ? (runtimeStatus?.statusSince ?? runtimeWorkingStartDate ?? Date())
            : nil
        guard runtimeWorkingStartDate != next else { return }
        runtimeWorkingStartDate = next
    }

    /// 当该 Bot 的交互卡片列表发生变化时更新展示行
    public func update(surfaces nextSurfaces: [BotSurface]) {
        guard surfaces != nextSurfaces else { return }
        surfaces = nextSurfaces
        displayRows = TranscriptRowBuilder.rows(
            preparedItems,
            surfaces: combinedSurfaces,
            hasHiddenHistory: hiddenCount > 0,
            showsReplyActions: showsReplyActions,
            homeDirectory: preparedHomeDirectory
        )
    }

    /// 制品镜像变化（.artifacts 事件）时刷新预编译：引用到的元数据有变的条目重算，其余直接复用
    public func refreshArtifacts() {
        guard !combinedTasks.isEmpty else { return }
        rebuildPreparedItems()
    }

    /// 按当前文本里的 artifact:// 引用收集镜像元数据快照（已删除的制品不在结果中）
    private func resolveArtifactMetas(for text: String) -> [String: ArtifactMeta] {
        var metas: [String: ArtifactMeta] = [:]
        for id in ArtifactReference.extractIDs(from: text) {
            if let meta = artifactMetaProvider(id) { metas[id] = meta }
        }
        return metas
    }

    /// 展开更早一页历史消息：先展开本地窗口，本地用完后再向 server 分页
    public func loadMore() {
        if hiddenCount > 0 {
            visibleTurnLimit += Self.initialVisibleTurnLimit
            rebuildPreparedItems()
            return
        }
        guard hasEarlierMessages, !isLoadingEarlier, let loader = earlierHistoryLoader else { return }
        isLoadingEarlier = true
        let beforeTaskId = combinedTasks.first?.id
        earlierLoadTask?.cancel()
        earlierLoadTask = Task { [weak self] in
            guard let self else { return }
            let page = await loader(botId, beforeTaskId, EngineProtocol.historyPageSize)
            guard !Task.isCancelled else { return }
            isLoadingEarlier = false
            guard let page else { return }
            mergeEarlierPage(page)
            rebuildPreparedItems()
        }
    }

    /// 合并一页更早的历史：任务前插，并保证新加载的部分直接可见
    private func mergeEarlierPage(_ page: TaskHistoryPage) {
        let knownTaskIds = Set(earlierTasks.map(\.id))
        let newTasks = page.tasks.filter { !knownTaskIds.contains($0.id) }
        earlierTasks = newTasks + earlierTasks
        let knownSurfaceIds = Set(earlierSurfaces.map(\.id))
        earlierSurfaces += page.surfaces.filter { !knownSurfaceIds.contains($0.id) }
        serverHasEarlierHistory = page.hasMore
        if !newTasks.isEmpty {
            visibleTurnLimit += newTasks.count
        }
    }

    /// 展开全部历史消息（供基准测试使用）
    public func loadAll() {
        let target = max(visibleTurnLimit, combinedTasks.count)
        guard target != visibleTurnLimit else { return }
        visibleTurnLimit = target
        rebuildPreparedItems()
    }

    /// 在当前已展开的 `displayRows` 中解析跳转目标对应的首个行 ID
    public func resolveRowId(for target: TranscriptJumpTarget) -> String? {
        TranscriptJumpResolver.resolveRowId(
            for: target,
            in: displayRows,
            rowId: \.id,
            replyId: \.kind.replyId
        )
    }

    /// 定位跳转目标的行 ID；若目标位于未展开的更早历史中，自动扩大可见范围加载后再返回行 ID
    public func revealAndResolveRowId(for target: TranscriptJumpTarget) -> (rowId: String, didExpandHistory: Bool)? {
        if let existing = resolveRowId(for: target) {
            return (existing, false)
        }
        guard let requiredLimit = TranscriptJumpResolver.requiredVisibleLimit(
            for: target,
            in: combinedTasks,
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

    /// 定位跳转目标的行 ID；目标不在已加载历史里时向后端逐页回拉更早历史，直到找到或没有更多
    public func resolveRowIdIncludingHistory(for target: TranscriptJumpTarget) async -> (rowId: String, didExpandHistory: Bool)? {
        if let existing = revealAndResolveRowId(for: target) {
            return existing
        }
        guard let loader = earlierHistoryLoader,
              !combinedTasks.contains(where: { $0.id == target.taskId }) else {
            return revealAndResolveRowId(for: target)
        }
        var beforeTaskId = combinedTasks.first?.id
        var pages: [TaskHistoryPage] = []
        var found = false
        while !found {
            if Task.isCancelled { return nil }
            guard let page = await loader(botId, beforeTaskId, EngineProtocol.historyPageSize) else { return nil }
            pages.append(page)
            if page.tasks.contains(where: { $0.id == target.taskId }) {
                found = true
                break
            }
            guard let firstId = page.tasks.first?.id, firstId != beforeTaskId, page.hasMore else { break }
            beforeTaskId = firstId
        }
        guard !pages.isEmpty else { return nil }
        // 后端按“更早一页”倒序返回，反过来合并保持 earlierTasks 时间正序
        for page in pages.reversed() {
            mergeEarlierPage(page)
        }
        rebuildPreparedItems()
        return revealAndResolveRowId(for: target)
    }

    /// 语言或字号切换时重建展示项
    public func invalidateLocalizedCache(chatFontSize nextFontSize: ChatFontSize? = nil) {
        if let nextFontSize { chatFontSize = nextFontSize }
        preparedItems = []
        rebuildPreparedItems()
    }

    private func rebuildPreparedItems(detectsArrival: Bool = false) {
        let allTasks = combinedTasks
        let displayed: [DispatchTask]
        if allTasks.count <= visibleTurnLimit {
            displayed = allTasks
        } else {
            displayed = Array(allTasks.suffix(visibleTurnLimit))
        }
        hiddenCount = max(0, allTasks.count - displayed.count)

        // 只要任务仍在进行中即保留思考态（不再因已写入回复而提前隐藏）
        let pending = displayed.filter { $0.status.isPending }
        pendingCount = pending.count
        pendingStartDate = pending.min(by: { $0.createdAt < $1.createdAt })?.createdAt
        // 新发送的消息（新任务或插话）都会改变它，用来触发滚底；Bot 主动消息不是用户发送的，不滚底
        latestUserKey = displayed.last { $0.status != .contextReset && !$0.isProactive }.map { "\($0.id)-\($0.followUps.count)" }

        let timeline = TranscriptTimelineItem.build(for: displayed)
        let latestReplyId = timeline.last { $0.entry.isReply }?.id
        arrivalTracker.recordTimeline(latestReplyId: latestReplyId, detectsArrival: detectsArrival)
        let homeDirectory = homeDirectoryProvider()
        let homeChanged = preparedHomeDirectory != homeDirectory
        preparedHomeDirectory = homeDirectory
        let existingById = homeChanged ? [:] : Dictionary(uniqueKeysWithValues: preparedItems.map { ($0.id, $0) })

        var immediateItems: [PreparedTranscriptItem] = []
        immediateItems.reserveCapacity(timeline.count)
        var pendingJobs: [BackgroundPrepareJob] = []

        for item in timeline {
            let itemArtifactMetas: [String: ArtifactMeta]
            if case .reply(_, let reply, _, _) = item.entry {
                itemArtifactMetas = resolveArtifactMetas(for: reply.text)
            } else {
                itemArtifactMetas = [:]
            }
            // 仅当同一条目的时间线数据、引用的制品元数据均未变且上次已完整预编译时才直接复用（未完成的占位项必须继续走预编译）
            if let existing = existingById[item.id],
               existing.isFullyPrepared,
               existing.timelineItem == item,
               existing.artifactMetas == itemArtifactMetas {
                immediateItems.append(existing)
                continue
            }

            switch item.entry {
            case .reply(_, let reply, _, _):
                let cachedBlocks = MarkdownCache.cachedBlocks(for: reply.text, homeDirectory: homeDirectory)
                let cachedAttachments = ReplyAttachmentCache.cachedAttachments(for: reply.text, homeDirectory: homeDirectory)
                let cachedSegments = ReplySegmentCache.cachedSegments(for: reply.text, homeDirectory: homeDirectory)
                if let blocks = cachedBlocks, let attachments = cachedAttachments, let segments = cachedSegments {
                    let (pixelSizes, subtitles, missingImages, missingSubtitles) = collectCachedMedia(
                        blocks: blocks,
                        attachments: attachments,
                        artifactMetas: itemArtifactMetas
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
                        artifactMetas: itemArtifactMetas,
                        replySegments: segments,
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
                    // 冷缓存：先放占位（绝不在主线程做 fileExists 或整篇排版），由后台高优任务毫秒级回填；
                    // 短文保持整段占位，超长回复用极轻单行占位保住 -b0（跳转 / 展开历史可立即定位），后台完成后原地替换为完整分片
                    let placeholderSegments: [MarkdownSegment]
                    if let cachedSegments {
                        placeholderSegments = cachedSegments
                    } else if reply.text.utf8.count <= MarkdownDocument.defaultReplyChunkUTF8Bytes {
                        placeholderSegments = [.markdown(reply.text)]
                    } else {
                        placeholderSegments = [.markdown(MarkdownDocument.replyPlaceholder(reply.text))]
                    }
                    immediateItems.append(PreparedTranscriptItem(
                        timelineItem: item,
                        markdownBlocks: cachedBlocks ?? [],
                        attachments: cachedAttachments ?? [],
                        imagePixelSizes: [:],
                        reachableFilePaths: [],
                        fileSubtitles: [:],
                        userAttributedTexts: [:],
                        artifactMetas: itemArtifactMetas,
                        replySegments: placeholderSegments,
                        isFullyPrepared: false
                    ))
                    pendingJobs.append(.fullReply(itemId: item.id, markdown: reply.text, artifactMetas: itemArtifactMetas))
                }

            case .user(let task):
                let filePaths = Self.localTokenPaths(in: task.segments)
                let cachedReachable = MediaMetadataCache.shared.cachedReachablePaths(from: filePaths)
                let textFragments = (task.senderBotId == nil && !task.isSystemMessage)
                    ? Self.extractUserTextFragments(prompt: task.userFacingPrompt, segments: task.segments)
                    : []
                let (cachedTexts, uncachedTexts) = Self.collectCachedUserTexts(from: textFragments, homeDirectory: homeDirectory)
                let userAttributedTexts = task.senderBotId == nil && !task.isSystemMessage
                    ? Self.mergingCollapsedUserTexts(cachedTexts, prompt: task.userFacingPrompt, segments: task.segments)
                    : cachedTexts
                let needsUserJob = !cachedReachable.uncached.isEmpty || !uncachedTexts.isEmpty
                immediateItems.append(PreparedTranscriptItem(
                    timelineItem: item,
                    markdownBlocks: [],
                    attachments: [],
                    imagePixelSizes: [:],
                    reachableFilePaths: cachedReachable.reachable,
                    fileSubtitles: [:],
                    userAttributedTexts: userAttributedTexts,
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
                let cachedReachable = MediaMetadataCache.shared.cachedReachablePaths(from: filePaths)
                let textFragments = Self.extractUserTextFragments(prompt: followUp.userFacingPrompt, segments: followUp.segments)
                let (cachedTexts, uncachedTexts) = Self.collectCachedUserTexts(from: textFragments, homeDirectory: homeDirectory)
                let userAttributedTexts = Self.mergingCollapsedUserTexts(cachedTexts, prompt: followUp.userFacingPrompt, segments: followUp.segments)
                let needsFollowUpJob = !cachedReachable.uncached.isEmpty || !uncachedTexts.isEmpty
                immediateItems.append(PreparedTranscriptItem(
                    timelineItem: item,
                    markdownBlocks: [],
                    attachments: [],
                    imagePixelSizes: [:],
                    reachableFilePaths: cachedReachable.reachable,
                    fileSubtitles: [:],
                    userAttributedTexts: userAttributedTexts,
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
            quoteSources = TranscriptRowBuilder.quoteSources(immediateItems)
            replyMenuSources = TranscriptRowBuilder.replyMenuSources(immediateItems)
            displayRows = TranscriptRowBuilder.rows(
                immediateItems,
                surfaces: combinedSurfaces,
                hasHiddenHistory: hiddenCount > 0,
                showsReplyActions: showsReplyActions,
                homeDirectory: preparedHomeDirectory
            )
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
        let fileExists = fileExists
        prepareTask = Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                Self.executeBackgroundJobs(
                    jobsSnapshot,
                    language: language,
                    codePointSize: codePointSize,
                    homeDirectory: homeDirectory,
                    fileExists: fileExists
                )
            }.value
            guard !Task.isCancelled, let self, self.generation == targetGen else { return }
            self.applyBackgroundResults(results, homeDirectory: homeDirectory)
        }
    }

    private func collectCachedMedia(
        blocks: [MarkdownBlock],
        attachments: [MediaReference],
        artifactMetas: [String: ArtifactMeta]
    ) -> (
        pixelSizes: [String: CGSize],
        subtitles: [String: String],
        missingImages: [URL],
        missingSubtitles: [URL]
    ) {
        let imageURLs = ImagePixelSize.localImageURLs(in: blocks)
            + attachments.filter { $0.kind == .image && $0.url.isFileURL }.map(\.url)
        var pixelSizes = Self.artifactImagePixelSizes(in: blocks, artifactMetas: artifactMetas)
        var missingImages: [URL] = []
        for url in imageURLs {
            if let size = MediaMetadataCache.shared.cachedImageSize(for: url) {
                pixelSizes[url.path] = size
            } else {
                missingImages.append(url)
            }
        }
        var subtitles: [String: String] = [:]
        var missingSubtitles: [URL] = []
        for item in attachments where item.kind == .file && item.url.isFileURL {
            if let cached = MediaMetadataCache.shared.cachedFileSubtitle(for: item.url) {
                subtitles[item.url.path] = cached
            } else {
                missingSubtitles.append(item.url)
            }
        }
        return (pixelSizes, subtitles, missingImages, missingSubtitles)
    }

    private func applyBackgroundResults(_ results: [BackgroundPrepareResult], homeDirectory: String?) {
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
                    MarkdownCache.store(blocks, for: markdown, homeDirectory: homeDirectory)
                }
                if let attachments = res.attachments {
                    ReplyAttachmentCache.store(attachments, for: markdown, homeDirectory: homeDirectory)
                }
                if let replySegments = res.replySegments {
                    ReplySegmentCache.store(replySegments, for: markdown, homeDirectory: homeDirectory)
                }
            }
            for (path, size) in res.imagePixelSizes where !path.contains("://") {
                MediaMetadataCache.shared.storeImageSize(size, forPath: path)
            }
            for (path, exists) in res.reachabilityUpdates {
                MediaMetadataCache.shared.storeReachability(exists, forPath: path)
            }
            for (path, subtitle) in res.fileSubtitles {
                MediaMetadataCache.shared.storeFileSubtitle(subtitle, forPath: path)
            }
            for (rawText, attributed) in res.userAttributedTexts {
                UserTextEntityCache.store(attributed, for: rawText, homeDirectory: homeDirectory)
            }

            let mergedSizes = item.imagePixelSizes.merging(res.imagePixelSizes) { _, new in new }
            let mergedSubtitles = item.fileSubtitles.merging(res.fileSubtitles) { _, new in new }
            let baseUserTexts = item.userAttributedTexts.merging(res.userAttributedTexts) { _, new in new }
            let mergedUserTexts: [String: AttributedString]
            if case .user(let task) = item.timelineItem.entry, task.senderBotId == nil, !task.isSystemMessage {
                mergedUserTexts = Self.mergingCollapsedUserTexts(baseUserTexts, prompt: task.userFacingPrompt, segments: task.segments)
            } else if case .followUp(_, let followUp) = item.timelineItem.entry {
                mergedUserTexts = Self.mergingCollapsedUserTexts(baseUserTexts, prompt: followUp.userFacingPrompt, segments: followUp.segments)
            } else {
                mergedUserTexts = baseUserTexts
            }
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
                artifactMetas: item.artifactMetas,
                replySegments: res.replySegments ?? item.replySegments,
                isFullyPrepared: true
            )
            if nextItem != item {
                updated[index] = nextItem
                changed = true
            }
        }

        if changed {
            preparedItems = updated
            quoteSources = TranscriptRowBuilder.quoteSources(updated)
            replyMenuSources = TranscriptRowBuilder.replyMenuSources(updated)
            displayRows = TranscriptRowBuilder.rows(
                updated,
                surfaces: combinedSurfaces,
                hasHiddenHistory: hiddenCount > 0,
                showsReplyActions: showsReplyActions,
                homeDirectory: preparedHomeDirectory
            )
        }
        publishArrivedReplyIfReady(pendingItemIds: [])
    }

    /// 新回复的后台预编译完成后才发布，避免按占位行测量高度误判
    private func publishArrivedReplyIfReady(pendingItemIds: Set<String>) {
        if let id = arrivalTracker.publishIfReady(pendingItemIds: pendingItemIds) {
            arrivedReplyId = id
        }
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

    /// 用户气泡实际会渲染的发送消息片段（与 `UserMessageView` 的 effectiveSegments 口径一致）
    private static func userMessageTextSource(prompt: String, segments: [MessageSegment]?) -> [MessageSegment] {
        if let segments, segments.hasContent { return segments }
        return prompt.isEmpty ? [] : [.text(prompt)]
    }

    /// 提取用户气泡完整文本段（与 `TranscriptInlineTextView` 的分段口径一致，按段查链接标注）
    private static func extractUserTextFragments(prompt: String, segments: [MessageSegment]?) -> [String] {
        TranscriptInlineTextView.Configuration.textFragments(userMessageTextSource(prompt: prompt, segments: segments))
    }

    /// 折叠态截短文本段的标注：从完整原文标注截取预览，不重新检测实体、不写入共享缓存；
    /// 截断点落在链接 run 中间时清掉被腰斩那截的链接与下划线，避免产生截残错误链接
    private static func mergingCollapsedUserTexts(
        _ attributedTexts: [String: AttributedString],
        prompt: String,
        segments: [MessageSegment]?
    ) -> [String: AttributedString] {
        let resolved = userMessageTextSource(prompt: prompt, segments: segments)
        guard !resolved.isEmpty else { return attributedTexts }
        let plan = UserMessageCollapse.makePlan(for: resolved)
        guard plan.isTruncatedForPreview else { return attributedTexts }
        let collapsedFragments = TranscriptInlineTextView.Configuration.textFragments(plan.collapsedSegments)
        let fullFragments = TranscriptInlineTextView.Configuration.textFragments(resolved)
        var result = attributedTexts
        for prefix in collapsedFragments where result[prefix] == nil {
            guard let full = fullFragments.first(where: { $0.count > prefix.count && $0.hasPrefix(prefix) }),
                  let annotated = attributedTexts[full],
                  let truncated = truncatedAttributed(annotated, characterLimit: prefix.count) else { continue }
            result[prefix] = truncated
        }
        return result
    }

    /// 从完整原文的实体标注按字符截取折叠预览，并清除被截断链接 run 的链接与下划线属性
    private static func truncatedAttributed(_ attributed: AttributedString, characterLimit: Int) -> AttributedString? {
        guard characterLimit > 0 else { return nil }
        var result = AttributedString()
        var consumed = 0
        for run in attributed.runs {
            guard consumed < characterLimit else { break }
            let runCount = attributed.characters.distance(from: run.range.lowerBound, to: run.range.upperBound)
            let take = min(runCount, characterLimit - consumed)
            guard take > 0 else { continue }
            let lower = run.range.lowerBound
            let upper = attributed.characters.index(lower, offsetBy: take)
            var piece = AttributedString(attributed[lower..<upper])
            if take < runCount, run.link != nil {
                for pieceRun in piece.runs {
                    piece[pieceRun.range].link = nil
                    piece[pieceRun.range].swiftUI.underlineStyle = nil
                }
            }
            result += piece
            consumed += take
        }
        return result
    }

    /// 从内存缓存拆分已命中与待后台预编译的用户文本片段
    private static func collectCachedUserTexts(from fragments: [String], homeDirectory: String?) -> (cached: [String: AttributedString], uncached: [String]) {
        var cached: [String: AttributedString] = [:]
        var uncached: [String] = []
        var seenUncached = Set<String>()
        for text in fragments {
            if let hit = UserTextEntityCache.cachedAttributed(for: text, homeDirectory: homeDirectory) {
                cached[text] = hit
            } else if seenUncached.insert(text).inserted {
                uncached.append(text)
            }
        }
        return (cached, uncached)
    }

    /// 后台预编译用户消息文本：识别链接与本地路径，在品牌底色上统一渲染为白色 + 下划线
    nonisolated private static func annotateUserBubbleText(_ text: String, homeDirectory: String?) -> AttributedString {
        TextEntityDetector.annotate(text, homeDirectory: homeDirectory, applyEntity: { _, piece in
            piece.swiftUI.foregroundColor = BrandTheme.onAccent
            piece.swiftUI.underlineStyle = .single
        })
    }

    // MARK: - 后台纯计算与 I/O

    private enum BackgroundPrepareJob: Sendable {
        case fullReply(itemId: String, markdown: String, artifactMetas: [String: ArtifactMeta])
        case mediaOnly(itemId: String, markdown: String, imageURLs: [URL], fileURLs: [URL])
        case userMessage(itemId: String, paths: [String], textFragments: [String])

        var itemId: String {
            switch self {
            case .fullReply(let itemId, _, _), .mediaOnly(let itemId, _, _, _), .userMessage(let itemId, _, _):
                return itemId
            }
        }
    }

    private struct BackgroundPrepareResult: Sendable {
        let itemId: String
        let markdown: String?
        let blocks: [MarkdownBlock]?
        let attachments: [MediaReference]?
        let replySegments: [MarkdownSegment]?
        let imagePixelSizes: [String: CGSize]
        let reachabilityUpdates: [String: Bool]
        let fileSubtitles: [String: String]
        let userAttributedTexts: [String: AttributedString]
    }

    nonisolated private static func executeBackgroundJobs(
        _ jobs: [BackgroundPrepareJob],
        language: ResolvedLanguage,
        codePointSize: CGFloat,
        homeDirectory: String?,
        fileExists: (String) -> Bool
    ) -> [BackgroundPrepareResult] {
        jobs.map { job in
            switch job {
            case .fullReply(let itemId, let markdown, let artifactMetas):
                let blocks = MarkdownCache.parseAndStyle(markdown, codePointSize: codePointSize, homeDirectory: homeDirectory)
                let replySegments = MarkdownDocument.replySegments(markdown, homeDirectory: homeDirectory)
                let inlineURLs = ImagePixelSize.localImageURLs(in: blocks)
                let inlineSet = Set(inlineURLs.map(\.standardizedFileURL))
                let attachments = MediaReferenceExtractor.extract(
                    from: markdown,
                    excludingURLs: inlineSet,
                    fileExists: fileExists,
                    homeDirectory: homeDirectory
                )
                let allImages = Set(inlineURLs + attachments.filter { $0.kind == .image && $0.url.isFileURL }.map(\.url))
                var pixelSizes = Self.artifactImagePixelSizes(in: blocks, artifactMetas: artifactMetas)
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
                    replySegments: replySegments,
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
                    replySegments: nil,
                    imagePixelSizes: pixelSizes,
                    reachabilityUpdates: [:],
                    fileSubtitles: subtitles,
                    userAttributedTexts: [:]
                )

            case .userMessage(let itemId, let paths, let textFragments):
                var updates: [String: Bool] = [:]
                for path in Set(paths) {
                    updates[path] = fileExists(path)
                }
                var attributed: [String: AttributedString] = [:]
                for text in Set(textFragments) {
                    attributed[text] = annotateUserBubbleText(text, homeDirectory: homeDirectory)
                }
                return BackgroundPrepareResult(
                    itemId: itemId,
                    markdown: nil,
                    blocks: nil,
                    attachments: nil,
                    replySegments: nil,
                    imagePixelSizes: [:],
                    reachabilityUpdates: updates,
                    fileSubtitles: [:],
                    userAttributedTexts: attributed
                )
            }
        }
    }

    /// 从镜像元数据（meta.width / height）计算 artifact:// 内联图片像素尺寸，键为 canonicalURLString（防 url.path 撞 key）
    nonisolated static func artifactImagePixelSizes(
        in blocks: [MarkdownBlock],
        artifactMetas: [String: ArtifactMeta]
    ) -> [String: CGSize] {
        func collect(_ blocks: [MarkdownBlock], into result: inout [String: CGSize]) {
            for block in blocks {
                switch block {
                case .image(_, let url):
                    guard let ref = ArtifactReference.parse(url),
                          let meta = artifactMetas[ref.id],
                          meta.kind == ArtifactKind.image,
                          let info = meta.versionInfo(ref.version) ?? meta.currentVersionInfo,
                          let width = info.width,
                          let height = info.height,
                          width > 0, height > 0 else { continue }
                    result[ref.canonicalURLString] = CGSize(width: width, height: height)
                case .blockQuote(let children):
                    collect(children, into: &result)
                case .list(_, _, let items):
                    for item in items { collect(item.blocks, into: &result) }
                default:
                    break
                }
            }
        }
        var result: [String: CGSize] = [:]
        collect(blocks, into: &result)
        return result
    }

    nonisolated static func computeFileSubtitle(for url: URL, language: ResolvedLanguage) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attrs?[.size] as? NSNumber)?.int64Value
        return FileAttachmentCardModel.formattedSubtitle(ext: url.pathExtension, sizeBytes: bytes, language: language)
    }
}
