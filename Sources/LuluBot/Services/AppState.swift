import AppKit
import LuluBotCore
import LuluBotIM
import Foundation
import Observation

/// 单个 Bot 输入框的结构化草稿（纯文本与原子化内联标签按顺序交替；revision 仅在程序化改写时递增，打字不触发重排）
struct ComposerDraft: Equatable, Sendable {
    var botKey: String = ""
    var segments: [MessageSegment] = []
    var revision: Int = 0

    /// 光标在末尾时的活跃 `@query`（仅检查最后一段纯文本）
    var activeMentionQuery: (range: Range<String.Index>, query: String)? {
        guard case .text(let tail) = segments.last else { return nil }
        return MentionParser.activeQuery(in: tail)
    }
}

/// 全局状态协调器：持有视图所需状态并编排 BotStore、ContextCaptureService、herdr-core 与系统通知
/// - 草稿与上下文采集见 `AppState+DraftAndContext.swift`
/// - 任务投递与交互响应见 `AppState+Dispatch.swift`
@MainActor
@Observable
final class AppState {
    /// 聊天窗口中每个 Bot 展示的最近消息条数
    private static let visibleHistoryLimit = 50
    /// 新 Bot 的默认名字（重名时追加序号）
    private static var newBotBaseName: String { L("新 Bot", "New Bot") }
    /// 上次选中的 Bot ID（崩溃/重启后回到原对话）
    private static let selectedBotIdDefaultsKey = "LuluBotSelectedBotId"
    /// 已置顶的独立 Bot 窗口集合（仅作用于独立窗口，通过 UserDefaults 跨重启持久化）
    private static let pinnedBotIdsDefaultsKey = "LuluBotPinnedBotIds"
    /// 各 Bot 独立窗口的窗口材质（botId → WindowMaterial.rawValue，通过 UserDefaults 跨重启持久化）
    private static let windowMaterialsDefaultsKey = "LuluBotWindowMaterials"

    let store: BotStore
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()
    let systemService = MacSystemService()
    let notifications = AppNotificationService()
    let systemBridge: SystemActionBridge
    let activityBridge: BotActivityBridge
    /// IM 渠道统一管理器（按 Bot 启停飞书等 IM 长连接）
    @ObservationIgnored let imManager = IMChannelManager()
    /// 各 Bot IM 渠道的实时连接状态
    var imStatuses: [IMChannelKey: IMConnectionState] = [:]
    /// 已同步到 IM 渠道的卡片最后更新时间（surfaceId → updatedAt），用于 PATCH 去重
    @ObservationIgnored var syncedIMSurfaceUpdatedAt: [String: Date] = [:]
    /// 正在执行首次 IM 卡片发送的 surfaceId 集合，防止并发重复发送
    @ObservationIgnored var sendingIMSurfaceIds: Set<String> = []

    let dispatcher: BotDispatcher
    var runtime: HerdrCoreRuntime { dispatcher.runtime }
    /// 各任务「空闲确认期」结束后的复查（herdr 不会在确认期结束时再推事件）
    @ObservationIgnored var turnSettleChecks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var eventsProcess: Process?
    @ObservationIgnored var hasInitializedSurfaces = false
    @ObservationIgnored var knownBlockingSurfaceIds: Set<String> = []
    @ObservationIgnored private var hasLoadedInitialRuntimeStates = false
    @ObservationIgnored private var hasLoadedInitialSubagents = false
    @ObservationIgnored private var refreshingSubagents = false
    @ObservationIgnored private var needsSubagentRefresh = false
    var sessionTitles: [String: String] = [:]

    var bots: [Bot] = []
    var agents: [ExternalAgent] = []
    var selectedBotId: String?
    /// 群聊列表（见 `AppState+Group.swift`）
    var groups: [BotGroup] = []
    /// 侧栏会话（Bot 与群聊混排）保存的顺序
    var railOrder: [String] = []
    /// 主窗口当前打开的群聊（为空时显示选中的 Bot）
    var selectedGroupId: String?
    /// 正在录制快捷键（期间暂停全局快捷键）
    var isRecordingHotKey = false
    /// 注册失败的全局快捷键集合（被系统或其他 App 占用）
    var unavailableHotKeys: Set<HotKeyCombo> = []

    /// herdr 上报的各 Bot 会话状态
    var botStatuses: [String: BotRuntimeStatus] = [:]
    /// agy 插件 hook 上报的各 Bot 实时过程活动（用于补充未报 OSC 7501 `msg` 的思考态提示）
    var botActivities: [String: BotActivity] = [:]
    /// 工具文案最短展示时长到期时递增，驱动思考态刷新回「思考中」
    var activityDisplayTick = 0
    /// 各 Bot 当前运行中的子 Agent 终端列表（key 为 Bot.id）
    var subagentsByBot: [String: [SubagentTerminalInfo]] = [:]
    /// Bot 通过 render_card 创建的 A2UI 交互卡片列表
    var surfaces: [BotSurface] = []
    /// 所有 Bot 的原生托管定时任务列表
    var schedules: [BotSchedule] = []
    /// 后台定时任务检查循环
    @ObservationIgnored var scheduleLoopTask: Task<Void, Never>?
    /// 正在投递中的定时任务 ID 集合（防止重入重复触发）
    @ObservationIgnored var firingScheduleIds: Set<String> = []
    /// 各 Bot 当前会话已下发定时任务的签名缓存（按 botId + sessionMode 隔离）
    @ObservationIgnored var schedulePromptTracker = SchedulePromptTracker()
    /// 定时任务投递失败提醒去重与状态追踪
    @ObservationIgnored var scheduleAlertTracker = ScheduleAlertTracker()
    /// 各 Bot 定时任务独立后台会话的运行态快照（仅在值变化时更新，驱动详情弹框与顶栏异常警示）
    var scheduleSessionStatuses: [String: BotRuntimeStatus] = [:]

    var tasks: [DispatchTask] = []
    /// 按 Bot 预索引的最近历史记录（O(1) 查询，避免滚动/打字时反复过滤反转）
    private(set) var tasksByBot: [String: [DispatchTask]] = [:]
    /// 按 Bot 细粒度隔离的对话模型：后台其他 Bot 更新绝不触发当前对话重算；主窗口与独立窗口共享同一份预编译数据
    @ObservationIgnored var conversationModels: [String: BotConversationModel] = [:]
    var sharedSkills: [String] = []
    /// 缓存各 Bot 的可用技能列表（全量 reloadFromStore 与打开 @ 菜单时刷新，视图渲染期零磁盘 I/O）
    var cachedSkillsByBot: [String: [String]] = [:]

    var draftsByBot: [String: ComposerDraft] = [:]
    var contextsByBot: [String: ContextEnvelope] = [:]
    var isCapturingContext: Bool = false
    var isCapturingScreenshot: Bool = false
    var isDispatching: Bool = false

    /// 轻量瞬态提示（Toast）：赋值后自动淡出消失，不常驻界面
    var statusBanner: String? {
        didSet { scheduleToastDismissIfNeeded() }
    }
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?

    var featureSettings = FeatureSettings()
    /// 已安装的 Rex（含可用 CLI）的 App 路径，启动时探测一次；为 nil 时不显示「在 Rex 中打开」
    let rexAppURL: URL? = {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexLauncher.bundleIdentifier)
        return RexLauncher.cliPath(appURL: url) != nil ? url : nil
    }()
    /// Rex 打开请求的串行化与 session id 记录
    @ObservationIgnored let rexTabOpener = RexTabOpener()
    var panelFocusRevision: Int = 0
    var focusRevisionsByBot: [String: Int] = [:]
    var moreMenuToggleRevision: Int = 0
    var moreMenuToggleByBot: [String: Int] = [:]
    var botInfoToggleRevision: Int = 0
    var addMenuToggleRevision: Int = 0
    var addMenuToggleByBot: [String: Int] = [:]
    var shortcutsToggleRevision: Int = 0
    var shortcutsToggleByBot: [String: Int] = [:]
    var pinnedBotIds: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "LuluBotPinnedBotIds") ?? [])
    private var windowMaterials: [String: String] = UserDefaults.standard.dictionary(forKey: "LuluBotWindowMaterials") as? [String: String] ?? [:]

    // MARK: - 快捷键与窗口状态

    var isQuickEntryHotKeyUnavailable: Bool {
        guard let combo = quickEntryHotKey else { return false }
        return unavailableHotKeys.contains(combo)
    }

    var quickEntryHotKey: HotKeyCombo? {
        if featureSettings.disableQuickEntryHotKey { return nil }
        return featureSettings.quickEntryHotKey ?? HotKeyManager.quickEntry
    }

    func updateQuickEntryHotKey(_ combo: HotKeyCombo?) {
        var updated = featureSettings
        if let combo {
            updated.quickEntryHotKey = combo
            updated.disableQuickEntryHotKey = false
        } else {
            updated.quickEntryHotKey = nil
            updated.disableQuickEntryHotKey = true
        }
        updateFeatureSettings(updated)
    }

    func updateBotHotKey(_ combo: HotKeyCombo?, for bot: Bot) {
        var updated = bot
        updated.hotKey = combo
        updateBot(updated)
    }

    /// 检查即将录制的全局快捷键是否与主窗口或其他 Bot 冲突，返回冲突项名称
    func hotKeyConflictName(for combo: HotKeyCombo, excludingMain: Bool = false, excludingBotId: String? = nil) -> String? {
        if !excludingMain, let main = quickEntryHotKey, main.conflicts(with: combo) {
            return L("打开主窗口", "Open Main Window")
        }
        for bot in bots where bot.id != excludingBotId {
            if let existing = bot.hotKey, existing.conflicts(with: combo) {
                return bot.name
            }
        }
        return nil
    }

    func setBotPinned(_ pinned: Bool, for botId: String) {
        if pinned {
            pinnedBotIds.insert(botId)
        } else {
            pinnedBotIds.remove(botId)
        }
        UserDefaults.standard.set(Array(pinnedBotIds).sorted(), forKey: Self.pinnedBotIdsDefaultsKey)
    }

    func windowMaterial(for botId: String) -> WindowMaterial {
        windowMaterials[botId].flatMap(WindowMaterial.init(rawValue:)) ?? .solid
    }

    func setWindowMaterial(_ material: WindowMaterial, for botId: String) {
        windowMaterials[botId] = material == .solid ? nil : material.rawValue
        UserDefaults.standard.set(windowMaterials, forKey: Self.windowMaterialsDefaultsKey)
    }

    // MARK: - 派生状态查询

    func subagents(for bot: Bot) -> [SubagentTerminalInfo] {
        subagentsByBot[bot.id] ?? []
    }

    func pendingBlockingSurfaces(for bot: Bot) -> [BotSurface] {
        surfaces.filter { $0.botId == bot.id && $0.mode == .blocking && $0.status == .active }
    }

    func surfaces(for botId: String) -> [BotSurface] {
        surfaces.filter { $0.botId == botId }
    }

    func surface(id: String) -> BotSurface? {
        surfaces.first { $0.id == id }
    }

    func status(of bot: Bot) -> BotRuntimeStatus {
        let reported = botStatuses[bot.id] ?? .offline
        // 只要存在进行中的任务，立即反映为 working（0ms 响应，不等 herdr 轮询回传），同时保留 herdr 遥测字段
        let pendingTasks = tasks.filter { $0.botId == bot.id && $0.status.isPending }
        let agent = agent(for: bot)
        var activity: BotActivity?
        if !pendingTasks.isEmpty, reported.state != .offline, reported.state != .blocked,
           let fresh = freshActivity(for: bot.id, earliestPendingAt: pendingTasks.map(\.createdAt).min()) {
            _ = activityDisplayTick
            activity = fresh
        }
        return reported.resolving(
            hasPendingTasks: !pendingTasks.isEmpty,
            agentIntegration: agent?.integration,
            agentName: agent?.name,
            activity: activity
        )
    }

    private func freshActivity(for botId: String, earliestPendingAt: Date?) -> BotActivity? {
        guard let activity = botActivities[botId] else { return nil }
        guard Date().timeIntervalSince(activity.updatedAt) <= BotActivityBridge.staleThresholdSeconds else { return nil }
        if let earliestPendingAt, activity.updatedAt < earliestPendingAt.addingTimeInterval(-1) {
            return nil
        }
        return activity
    }

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(
            settings: featureSettings,
            prerequisites: FeaturePrerequisites(
                hasAccessibilityPermission: permissions.isGranted(.accessibility),
                hasScreenRecordingPermission: permissions.isGranted(.screenRecording),
                hasRemindersPermission: permissions.isGranted(.reminders),
                hasCalendarsPermission: permissions.isGranted(.calendars)
            )
        )
    }

    var missingPermissions: [SystemPermission] {
        effectiveFeatures.missingPermissions
    }

    var selectedBot: Bot? {
        bots.first { $0.id == selectedBotId } ?? bots.first
    }

    /// 指定 Bot 的最近对话记录（O(1) 预索引读取，供主窗口与独立 Bot 窗口各自独立渲染）
    func tasks(for botId: String) -> [DispatchTask] {
        tasksByBot[botId] ?? []
    }

    /// 获取指定 Bot 独立的对话模型（主窗口与 Bot 独立窗口共享同一份后台预编译数据）
    func conversationModel(for botId: String) -> BotConversationModel {
        if let existing = conversationModels[botId] { return existing }
        let model = BotConversationModel(botId: botId)
        model.invalidateLocalizedCache(chatFontSize: featureSettings.chatFontSize)
        model.update(tasks: tasksByBot[botId] ?? [])
        model.update(surfaces: surfaces(for: botId))
        conversationModels[botId] = model
        return model
    }

    var isHerdrAvailable: Bool { runtime.isAvailable() }

    func agent(for bot: Bot) -> ExternalAgent? {
        agents.first { $0.id == bot.agentId }
    }

    func agent(for id: String) -> ExternalAgent? {
        agents.first { $0.id == id }
    }

    var activeTaskCount: Int {
        tasks.filter { $0.status.isPending }.count
    }

    var bundledHerdrCoreVersion: String? {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Herdr Core.app/Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"]) as? String
    }

    // MARK: - 初始化与持久化同步

    init(
        store: BotStore = BotStore(),
        captureService: ContextCaptureService = ContextCaptureService()
    ) {
        self.store = store
        self.captureService = captureService
        self.dispatcher = BotDispatcher(store: store)
        self.systemBridge = SystemActionBridge(store: store)
        self.activityBridge = BotActivityBridge(store: store)

        try? store.bootstrap()
        reloadFromStore()
        // 还没有 Bot 时由首次启动引导创建 Lead；已有 Bot 但缺 Lead 时补选
        if (try? store.ensureLead()) == true, let lead = store.loadBots().first(where: \.isLead) {
            try? dispatcher.prepareWorkspace(for: lead)
        }
        reloadFromStore()
        // 幂等补齐所有 Bot 的工作区配置（如统一的实时过程钩子；鹿鹿安装位置变化时同步更新路径）
        for bot in bots {
            try? dispatcher.prepareWorkspace(for: bot)
        }
        botActivities = activityBridge.loadAll()
        knownBlockingSurfaceIds = Set(surfaces.filter { $0.mode == .blocking && $0.status == .active }.map(\.id))
        hasInitializedSurfaces = true
        let savedBotId = UserDefaults.standard.string(forKey: Self.selectedBotIdDefaultsKey)
        if let savedBotId, bots.contains(where: { $0.id == savedBotId }) {
            selectedBotId = savedBotId
        } else {
            selectedBotId = bots.first?.id
        }

        // lulubot-mcp 在其他进程中写入任务或 Bot 时同步刷新
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(BotStore.changedNotificationName), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncFromStore() }
        }
        // lulubot-mcp 请求执行 Mac 系统能力（日历 / 提醒事项 / 备忘录 / 快捷指令 / 剪贴板 / 打开应用）
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(SystemActionBridge.requestNotificationName), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.processPendingSystemActions() }
        }
        // agy 插件 hook 上报 Bot 实时过程活动
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(BotActivityBridge.changedNotificationName), object: nil, queue: .main
        ) { [weak self] notification in
            let changedBotId = notification.object as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let botId = changedBotId, !botId.isEmpty {
                    let latest = self.activityBridge.load(botId: botId)
                    if self.botActivities[botId] != latest {
                        self.botActivities[botId] = latest
                        self.recordProcessStep(botId: botId)
                    }
                    // 刚结束的工具文案保留到最短展示时长后，再刷新回「思考中」
                    if let latest, latest.kind == .thinking, latest.previousKind != nil {
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .seconds(BotActivityBridge.minimumToolDisplaySeconds))
                            guard let self, self.botActivities[botId] == latest else { return }
                            self.activityDisplayTick &+= 1
                        }
                    }
                } else {
                    self.botActivities = self.activityBridge.loadAll()
                }
            }
        }
        // 补扫崩溃/重启期间可能滞留的 Mac 系统能力请求
        Task { @MainActor [weak self] in
            await self?.processPendingSystemActions()
        }
        // herdr 中 LuluBot 终端的状态变化（启动即做一次全量恢复，守护进程重启或断开后自动重连并同步）
        startFollowingEvents()
        // 按当前 Bot 配置启动已启用的 IM 渠道（如飞书长连接）
        startIMChannels()
        // 启动原生定时任务调度循环
        startScheduleLoop()
    }

    /// 轻量刷新任务列表（热路径：投递/完成/取消时免扫描 skills/agents/features 磁盘）
    func reloadTasksFromStore() {
        let nextTasks = store.loadTasks()
        if tasks != nextTasks {
            tasks = nextTasks
            rebuildTaskIndex(from: nextTasks)
        }
    }

    func reloadFromStore() {
        let nextBots = store.loadBots()
        let botsChanged = bots != nextBots
        if botsChanged {
            bots = nextBots
            schedulePromptTracker.sync(bots: nextBots)
            syncIMChannels()
        }
        let nextAgents = store.loadAgents()
        if agents != nextAgents {
            agents = nextAgents
            // PATH 里找不到的命令可能是 shell alias / 函数：后台先探测好，界面读取「是否已安装」时不用等 shell
            let shellNames = nextAgents.filter { $0.executablePath == nil }.map(\.executableName)
            if !shellNames.isEmpty {
                Task.detached(priority: .utility) { LoginShell.refresh(shellNames) }
            }
        }
        reloadTasksFromStore()
        reloadGroupsFromStore()
        reloadSurfacesFromStore()
        reloadSchedulesFromStore()
        let nextSkills = store.listSharedSkills()
        let skillsChanged = sharedSkills != nextSkills
        if skillsChanged { sharedSkills = nextSkills }
        let nextSettings = store.loadFeatureSettings()
        if featureSettings != nextSettings { featureSettings = nextSettings }
        L10n.preferredLanguage = featureSettings.language
        if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
            selectedBotId = bots.first?.id
        }
        if botsChanged || skillsChanged || cachedSkillsByBot.isEmpty {
            rebuildSkillCache()
        }
    }

    /// 合并后台追加步骤后的任务：只更新内存中对应任务的 steps（列表与按 Bot 索引同步），免全量解码
    func applyStepsUpdate(_ updated: DispatchTask) {
        guard tasks.mergeSteps(from: updated) else { return }
        tasksByBot[updated.botId]?.mergeSteps(from: updated)
        conversationModels[updated.botId]?.update(tasks: tasksByBot[updated.botId] ?? [])
    }

    private func rebuildTaskIndex(from allTasks: [DispatchTask]) {
        var grouped: [String: [DispatchTask]] = [:]
        // 按会话索引：单聊按 Bot，群聊任务（用户发言与成员任务）按群
        for task in allTasks {
            let key = task.groupId ?? task.botId
            var bucket = grouped[key] ?? []
            if bucket.count < Self.visibleHistoryLimit {
                bucket.append(task)
                grouped[key] = bucket
            }
        }
        for (botId, list) in grouped {
            grouped[botId] = list.reversed()
        }
        tasksByBot = grouped
        // 只通知实际发生变化的 BotConversationModel，保持跨 Bot 零联动刷新
        for (botId, model) in conversationModels {
            model.update(tasks: grouped[botId] ?? [])
        }
    }

    /// 打开 @ 菜单时重新扫描该 Bot 的技能目录（新加的技能无需重启即可 @ 到）；无变化时不触发重绘
    func refreshSkills(for bot: Bot) {
        let skills = store.discoverAvailableSkills(for: bot).filter { !MentionParser.hiddenInternalSkills.contains($0) }
        if cachedSkillsByBot[bot.id] != skills { cachedSkillsByBot[bot.id] = skills }
    }

    private func rebuildSkillCache() {
        var skillMap: [String: [String]] = [:]
        for bot in bots {
            skillMap[bot.id] = store.discoverAvailableSkills(for: bot)
                .filter { !MentionParser.hiddenInternalSkills.contains($0) }
        }
        if cachedSkillsByBot != skillMap { cachedSkillsByBot = skillMap }
    }

    func updateFeatureSettings(_ settings: FeatureSettings) {
        let languageChanged = featureSettings.language != settings.language
        let fontSizeChanged = featureSettings.chatFontSize != settings.chatFontSize
        L10n.preferredLanguage = settings.language
        featureSettings = settings
        try? store.saveFeatureSettings(settings)
        if fontSizeChanged {
            MarkdownCache.invalidateAll()
        }
        if languageChanged || fontSizeChanged {
            for model in conversationModels.values {
                model.invalidateLocalizedCache(chatFontSize: settings.chatFontSize)
            }
        }
    }

    /// 调整对话正文字号（主窗口与 Bot 独立窗口实时联动并持久化）
    func setChatFontSize(_ nextSize: ChatFontSize) {
        guard featureSettings.chatFontSize != nextSize else { return }
        var updated = featureSettings
        updated.chatFontSize = nextSize
        updateFeatureSettings(updated)
    }

    /// 其他进程改动后（如 Agent 回复、Bot 间投递）：刷新数据并重新判定进行中任务
    private func syncFromStore() {
        reloadFromStore()
        completeRepliedTasks()
        Task { await refreshBotStates() }
    }

    private func scheduleToastDismissIfNeeded() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        guard let message = statusBanner else { return }
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled, self?.statusBanner == message else { return }
            self?.statusBanner = nil
        }
    }

    // MARK: - Bot 与外部 Agent 生命周期

    func updateBot(_ bot: Bot) {
        try? store.upsertBot(bot)
        try? dispatcher.prepareWorkspace(for: bot)
        reloadFromStore()
    }

    func deleteBot(_ bot: Bot) {
        guard !bot.isLead else { return }
        runtime.stop(bot: bot)
        stopGroupSessions(of: bot) { _ in true }
        stopScheduleSession(of: bot)
        botStatuses.removeValue(forKey: bot.id)
        sessionTitles.removeValue(forKey: bot.id)
        botActivities.removeValue(forKey: bot.id)
        activityBridge.clear(botId: bot.id, postNotification: false)
        subagentsByBot.removeValue(forKey: bot.id)
        schedulePromptTracker.clear(botId: bot.id)
        try? store.deleteBot(id: bot.id)
        reloadFromStore()
    }

    /// 重置 Bot 的外部 Agent 会话上下文：结束当前 herdr 终端并轮换会话 ID，保留聊天记录并插入分割线
    func resetBotContext(_ bot: Bot) {
        resetSessionAndPrepare(for: bot, switchingTo: nil)
    }

    /// 切换 Bot 绑定的外部 Agent：停掉原终端、写入新 Agent 的工作区配置并开启新话题（保留聊天记录、长期记忆与工作目录）
    func switchBotAgent(_ bot: Bot, to agent: ExternalAgent) {
        guard bot.agentId != agent.id else { return }
        resetSessionAndPrepare(for: bot, switchingTo: agent)
    }

    private func resetSessionAndPrepare(for bot: Bot, switchingTo newAgent: ExternalAgent?) {
        for pending in tasks where pending.botId == bot.id && pending.status.isPending {
            _ = try? store.updateTask(id: pending.id) {
                $0.status = .cancelled
                $0.completedAt = Date()
            }
        }

        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        if let newAgent {
            updated.agentId = newAgent.id
        }
        updated.sessionId = UUID().uuidString.lowercased()
        updated.hasConversation = false
        try? store.upsertBot(updated)
        // 新话题只针对单聊主会话；换 Agent 后群会话与定时任务独立后台会话也一并停掉并作废
        try? store.removeAgentSessions { $0 == updated.herdrSessionName }
        if newAgent != nil {
            stopGroupSessions(of: updated) { _ in true }
            stopScheduleSession(of: updated)
        }
        if newAgent != nil {
            try? dispatcher.prepareWorkspace(for: updated)
        }
        try? store.upsertTask(DispatchTask.contextResetMarker(for: updated))

        botStatuses[bot.id] = .offline
        sessionTitles.removeValue(forKey: bot.id)
        botActivities.removeValue(forKey: bot.id)
        activityBridge.clear(botId: bot.id, postNotification: false)
        subagentsByBot.removeValue(forKey: bot.id)
        // 重置主会话只清 main 缓存（不影响独立后台定时会话）；切换 Agent 清全部模式缓存
        schedulePromptTracker.clear(botId: bot.id, sessionMode: newAgent == nil ? .main : nil)
        notifications.clearNotifications(for: bot.id)
        reloadFromStore()
        if let newAgent {
            statusBanner = L(
                "已将「\(updated.name)」切换为 \(newAgent.name) 并开启新话题",
                "Switched \"\(updated.name)\" to \(newAgent.name) with a new topic"
            )
        } else {
            statusBanner = L("已为「\(updated.name)」开启新话题", "Started a new topic with \"\(updated.name)\"")
        }

        let runtime = runtime
        Task.detached { [weak self] in
            runtime.stop(bot: updated)
            await self?.refreshBotStates(terminalName: updated.herdrSessionName)
        }
    }

    /// 首次启动：还没有任何 Bot 时显示引导页
    var needsOnboarding: Bool { bots.isEmpty }

    /// 首次启动引导：用选中的 Agent 创建 Lead「鹿鹿 / Lulu」并进入对话
    func createLead(agent: ExternalAgent) {
        do {
            var lead = try dispatcher.createBot(
                name: Bot.defaultLeadName,
                summary: L("你的主助手，也负责创建和管理其他 Bot", "Your primary assistant, also manages other Bots"),
                agentId: agent.id,
                instructions: nil,
                // 内置鹿鹿保留易认的目录名
                directoryName: "lulu"
            )
            lead.isLead = true
            lead.avatar = Bot.luluAvatar
            try store.upsertBot(lead)
            try store.setLead(botId: lead.id)
            try? dispatcher.prepareWorkspace(for: lead)
            reloadFromStore()
            selectBot(lead)
        } catch {
            statusBanner = L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)")
        }
    }

    /// 把 lead 转交给指定 Bot（重写两边的指令与工具）
    func makeLead(_ bot: Bot) {
        try? store.setLead(botId: bot.id)
        reloadFromStore()
        for updated in bots { try? dispatcher.prepareWorkspace(for: updated) }
    }

    /// 用选中的 Agent 直接创建 Bot 并切换过去；名字、头像、角色之后在对话中由 Bot 自己设置
    func createBot(agent: ExternalAgent) {
        let names = Set(bots.map(\.name))
        let name = ([Self.newBotBaseName] + (2...99).map { "\(Self.newBotBaseName) \($0)" }).first { !names.contains($0) }
            ?? "\(Self.newBotBaseName) \(bots.count + 1)"
        do {
            let bot = try dispatcher.createBot(name: name, summary: nil, agentId: agent.id, instructions: nil)
            reloadFromStore()
            selectBot(bot)
        } catch {
            statusBanner = L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)")
        }
    }

    func selectBot(_ bot: Bot) {
        guard bot.id != selectedBotId || selectedGroupId != nil else { return }
        selectedGroupId = nil
        selectedBotId = bot.id
        UserDefaults.standard.set(bot.id, forKey: Self.selectedBotIdDefaultsKey)
        notifications.clearNotifications(for: bot.id)
        statusBanner = nil
        panelFocusRevision += 1
    }

    /// 主窗口切到指定会话（Bot id 或群 id）
    func focusConversation(for botId: String) {
        if groups.contains(where: { $0.id == botId }) {
            selectedGroupId = botId
            notifications.clearNotifications(for: botId)
            statusBanner = nil
            return
        }
        selectedGroupId = nil
        selectedBotId = botId
        UserDefaults.standard.set(botId, forKey: Self.selectedBotIdDefaultsKey)
        notifications.clearNotifications(for: botId)
        statusBanner = nil
    }

    func updateAgent(_ agent: ExternalAgent) {
        var all = agents
        if let index = all.firstIndex(where: { $0.id == agent.id }) {
            all[index] = agent
        } else {
            all.append(agent)
        }
        try? store.saveAgents(all)
        reloadFromStore()
    }

    func removeAgent(_ agent: ExternalAgent) {
        guard !agent.isBuiltin, !bots.contains(where: { $0.agentId == agent.id }) else { return }
        try? store.saveAgents(agents.filter { $0.id != agent.id })
        reloadFromStore()
    }

    // MARK: - herdr-core 事件流与编码子 Agent 状态同步

    private func startFollowingEvents() {
        eventsProcess?.terminate()
        eventsProcess = runtime.followEvents(
            onEvent: { [weak self] name in
                Task { @MainActor in await self?.refreshBotStates(terminalName: name) }
            },
            onTitle: { [weak self] terminal, title in
                Task { @MainActor in
                    guard let self, let bot = self.bots.first(where: {
                        $0.herdrSessionName == terminal || self.botStatuses[$0.id]?.address == terminal
                    }), self.sessionTitles[bot.id] != title else { return }
                    self.sessionTitles[bot.id] = title
                }
            },
            onTermination: { [weak self] in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.startFollowingEvents()
                }
            }
        )
        // 启动及重连时立即做一次全量恢复：从 herdr-core 拉取所有 Bot 与运行中子 Agent 状态
        Task { @MainActor [weak self] in
            await self?.refreshBotStates()
        }
    }

    /// 并发异步刷新 Bot 状态与各 Bot 下属编码子 Agent 状态（脱离主线程执行，不卡界面）
    func refreshBotStates(terminalName: String? = nil) async {
        let isSubagentName = terminalName.map { name in
            name.hasPrefix("sub-") || subagentsByBot.values.contains { $0.contains { $0.address == name } }
        } ?? false
        let matchedBots = terminalName.map { name in bots.filter { $0.herdrSessionName == name || botStatuses[$0.id]?.address == name } } ?? []
        let matchedScheduleBots = terminalName.map { name in
            bots.filter { Bot.scheduleSessionName(base: $0.herdrSessionName) == name || scheduleSessionStatuses[$0.id]?.address == name }
        } ?? []
        let isScheduleSessionName = terminalName != nil && !matchedScheduleBots.isEmpty
        let groupSessions = runningGroupSessions().filter { terminalName == nil || $0.session.herdrSessionName == terminalName }
        let isGroupSessionName = terminalName != nil && !groupSessions.isEmpty
        let shouldRefreshBots = !isSubagentName && !isGroupSessionName && !isScheduleSessionName
        let shouldRefreshSubagents = terminalName == nil || isSubagentName || (matchedBots.isEmpty && !isGroupSessionName && !isScheduleSessionName)
        let runtime = runtime
        // 定时任务独立后台会话状态独立追踪，不污染主会话状态点与标题；离线或重启时仅清 isolated 缓存
        let scheduleTargets: [Bot] = if isScheduleSessionName {
            matchedScheduleBots
        } else if terminalName == nil {
            bots.filter { bot in
                scheduleSessionStatuses[bot.id] != nil
                    || schedules.contains { $0.botId == bot.id && $0.sessionMode == .isolated }
            }
        } else {
            []
        }
        if !scheduleTargets.isEmpty {
            let shouldNotifyTransition = hasLoadedInitialRuntimeStates
            await withTaskGroup(of: (String, BotRuntimeStatus).self) { group in
                for bot in scheduleTargets {
                    let session = bot.scheduleSession(hasConversation: false)
                    group.addTask { (bot.id, await runtime.queryStatus(for: session)) }
                }
                for await (botId, snapshot) in group {
                    var status = snapshot
                    status.title = nil
                    let previousStatus = scheduleSessionStatuses[botId]
                    let previousState = previousStatus?.state
                    if scheduleSessionStatuses[botId] != status {
                        scheduleSessionStatuses[botId] = status
                    }
                    let wentOffline = previousState != nil && previousState != .offline && status.state == .offline
                    let terminalReplaced = previousStatus?.address != nil && status.address != nil && previousStatus?.address != status.address
                    if wentOffline || terminalReplaced {
                        schedulePromptTracker.clear(botId: botId, sessionMode: .isolated)
                    }
                    if shouldNotifyTransition,
                       let alert = ScheduleAlertTracker.sessionAlertTransition(from: previousStatus, to: status),
                       let bot = bots.first(where: { $0.id == botId }) {
                        switch alert {
                        case .blocked(let prompt):
                            notifications.notify(.scheduleSessionBlocked(prompt: prompt), bot: bot)
                        case .error(let message):
                            notifications.notify(.scheduleSessionError(message: message), bot: bot)
                        }
                    }
                }
            }
        }
        // 群会话只用来判定群任务的结束，不影响 Bot 的状态点与过程
        await withTaskGroup(of: (String, String, BotRuntimeStatus).self) { group in
            for (session, groupId) in groupSessions {
                group.addTask { (session.id, groupId, await runtime.queryStatus(for: session)) }
            }
            for await (botId, groupId, status) in group {
                settlePendingTasks(botId: botId, groupId: groupId, status: status)
            }
        }
        if shouldRefreshBots {
            let targets = matchedBots.isEmpty ? bots : matchedBots
            let shouldNotifyTransition = hasLoadedInitialRuntimeStates
            await withTaskGroup(of: (String, BotRuntimeStatus).self) { group in
                for bot in targets {
                    group.addTask {
                        let status = await runtime.queryStatus(for: bot)
                        return (bot.id, status)
                    }
                }
                for await (botId, snapshot) in group {
                    var status = snapshot
                    if sessionTitles[botId] != status.title { sessionTitles[botId] = status.title }
                    status.title = nil
                    let previousStatus = botStatuses[botId]
                    let previousState = previousStatus?.state
                    if botStatuses[botId] != status { botStatuses[botId] = status }
                    let wentOffline = previousState != nil && previousState != .offline && status.state == .offline
                    let terminalReplaced = previousStatus?.address != nil && status.address != nil && previousStatus?.address != status.address
                    if wentOffline || terminalReplaced {
                        schedulePromptTracker.clear(botId: botId, sessionMode: .main)
                    }
                    recordProcessStep(botId: botId)
                    settlePendingTasks(botId: botId, status: status)
                    if shouldNotifyTransition,
                       previousState != .blocked,
                       status.state == .blocked,
                       let bot = bots.first(where: { $0.id == botId }) {
                        notifications.notify(.blocked(prompt: status.blocked), bot: bot)
                    }
                }
            }
            if terminalName == nil || matchedBots.isEmpty {
                hasLoadedInitialRuntimeStates = true
            }
        }
        if shouldRefreshSubagents {
            await refreshSubagents()
        }
    }

    /// 有进行中任务的群会话
    private func runningGroupSessions() -> [(session: Bot, groupId: String)] {
        var sessions: [String: (session: Bot, groupId: String)] = [:]
        for task in tasks where task.status == .running && task.isGroupMemberTask {
            guard let groupId = task.groupId, let bot = bots.first(where: { $0.id == task.botId }) else { continue }
            let session = bot.groupSession(groupId: groupId, hasConversation: false)
            sessions[session.herdrSessionName] = (session, groupId)
        }
        return Array(sessions.values)
    }

    /// 查询每个 Bot 下属运行中的编码子 Agent（并补充详细 OSC 7501 状态文案与实时 cwd）
    func refreshSubagents() async {
        guard !refreshingSubagents else {
            needsSubagentRefresh = true
            return
        }
        refreshingSubagents = true
        repeat {
            needsSubagentRefresh = false
            await loadSubagents()
        } while needsSubagentRefresh
        refreshingSubagents = false
    }

    private func loadSubagents() async {
        let currentBots = bots
        let runtime = runtime
        let previousSnapshots = Dictionary(
            uniqueKeysWithValues: subagentsByBot.values.joined().map { ($0.name, $0) }
        )
        let shouldNotifyTransition = hasLoadedInitialSubagents
        var nextMap: [String: [SubagentTerminalInfo]] = [:]
        await withTaskGroup(of: (String, [SubagentTerminalInfo]).self) { group in
            for bot in currentBots {
                group.addTask {
                    let listed = await runtime.listSubagents(
                        parentSessionName: bot.herdrSessionName,
                        includeFinished: false
                    )
                    guard !listed.isEmpty else { return (bot.id, []) }
                    var detailed: [SubagentTerminalInfo] = []
                    for item in listed {
                        var snapshot = await runtime.getSubagentInfo(name: item.name) ?? item
                        snapshot.status.title = nil
                        if snapshot.isLive {
                            snapshot.elapsed = snapshot.elapsed(after: previousSnapshots[item.name], observedAt: Date())
                            detailed.append(snapshot)
                        }
                    }
                    return (bot.id, detailed)
                }
            }
            for await (botId, items) in group {
                if !items.isEmpty {
                    nextMap[botId] = items.sorted { $0.name < $1.name }
                }
            }
        }
        if subagentsByBot != nextMap {
            subagentsByBot = nextMap
        }
        if shouldNotifyTransition {
            for (botId, items) in nextMap {
                guard let bot = bots.first(where: { $0.id == botId }) else { continue }
                for item in items where item.status.state == .blocked && previousSnapshots[item.name]?.status.state != .blocked {
                    notifications.notify(
                        .subagentBlocked(
                            subagentName: item.name,
                            message: item.status.blocked?.message ?? item.status.message
                        ),
                        bot: bot
                    )
                }
            }
        }
        hasLoadedInitialSubagents = true
    }

    func openSubagentInTerminal(_ subagent: SubagentTerminalInfo) {
        let title = L(
            "\(L10n.appName) · \(subagent.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(subagent.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: subagent.name), title: title)
    }

    func stopSubagent(_ subagent: SubagentTerminalInfo) {
        let runtime = runtime
        let name = subagent.name
        Task.detached { [weak self] in
            runtime.stopTerminal(name: name)
            await self?.refreshSubagents()
        }
    }

    func openAttachInTerminal(for bot: Bot) {
        let title = L(
            "\(L10n.appName) · \(bot.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(bot.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(for: bot), title: title)
    }
}
