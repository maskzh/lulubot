import AppKit
import LuluBotCore
import LuluBotIM
import LuluBotKit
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

/// 界面状态层：镜像 `BotEngine` 推来的业务状态，持有草稿、上下文采集、窗口与通知等纯客户端状态，并把用户操作转给引擎
/// - 草稿与上下文采集见 `AppState+DraftAndContext.swift`
/// - 投递与交互响应见 `AppState+Dispatch.swift`
@MainActor
@Observable
final class AppState {
    /// 聊天窗口中每个 Bot 展示的最近消息条数
    private static let visibleHistoryLimit = 50
    /// 上次选中的 Bot ID（崩溃/重启后回到原对话）
    private static let selectedBotIdDefaultsKey = "LuluBotSelectedBotId"
    /// 已置顶的独立 Bot 窗口集合（仅作用于独立窗口，通过 UserDefaults 跨重启持久化）
    private static let pinnedBotIdsDefaultsKey = "LuluBotPinnedBotIds"
    /// 各 Bot 独立窗口的窗口材质（botId → WindowMaterial.rawValue，通过 UserDefaults 跨重启持久化）
    private static let windowMaterialsDefaultsKey = "LuluBotWindowMaterials"

    /// lulubot-server 客户端：业务状态与操作都经它往返
    @ObservationIgnored private(set) var client: EngineClient
    /// 是否连接远程 server
    private(set) var isRemote = false
    /// 远程连接状态（nil 为连接中或本机）
    private(set) var remoteConnected: Bool?
    /// 远程握手被拒的原因
    var remoteRejection: String?
    /// 只读访问本机数据（发现技能等）；写入一律经 server
    let store = BotStore()
    /// 只用于生成 attach 命令（在终端 / Rex 中打开会话）
    let runtime = HerdrCoreRuntime()
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()
    let systemService = MacSystemService()
    let notifications = AppNotificationService()

    // MARK: 引擎状态镜像（只由 `apply(_:)` 写入）

    var bots: [Bot] = []
    var agents: [ExternalAgent] = [] {
        didSet { if agents != oldValue { refreshInstalledAgents() } }
    }
    /// 已安装的 Agent id：后台探测后写入，界面只读这个集合（判断 alias / 函数要启动登录 shell，不能在主线程做）
    private(set) var installedAgentIds: Set<String> = []
    /// 群聊列表（见 `AppState+Group.swift`）
    var groups: [BotGroup] = []
    /// 侧栏会话（Bot 与群聊混排）保存的顺序
    var railOrder: [String] = []
    var tasks: [DispatchTask] = []
    /// Bot 通过 render_card 创建的 A2UI 交互卡片列表
    var surfaces: [BotSurface] = []
    /// 所有 Bot 的原生托管定时任务列表
    var schedules: [BotSchedule] = []
    /// herdr 上报的各 Bot 会话状态
    var botStatuses: [String: BotRuntimeStatus] = [:]
    var sessionTitles: [String: String] = [:]
    /// 钩子上报的各 Bot 实时过程活动（用于补充未报 OSC 7501 `msg` 的思考态提示）
    var botActivities: [String: BotActivity] = [:]
    /// 各 Bot 当前运行中的子 Agent 终端列表（key 为 Bot.id）
    var subagentsByBot: [String: [SubagentTerminalInfo]] = [:]
    /// 各 Bot 定时任务独立后台会话的运行态快照（驱动详情弹框与顶栏异常警示）
    var scheduleSessionStatuses: [String: BotRuntimeStatus] = [:]
    /// 各 Bot IM 渠道的实时连接状态
    var imStatuses: [IMChannelKey: IMConnectionState] = [:]
    var featureSettings = FeatureSettings()
    var sharedSkills: [String] = []

    // MARK: 客户端状态

    /// 已拿到 server 的首份快照（之前不判断是否需要引导，避免启动时闪过引导页）
    var hasLoadedSnapshot = false
    var selectedBotId: String?
    /// 主窗口当前打开的群聊（为空时显示选中的 Bot）
    var selectedGroupId: String?
    /// 正在录制快捷键（期间暂停全局快捷键）
    var isRecordingHotKey = false
    /// 注册失败的全局快捷键集合（被系统或其他 App 占用）
    var unavailableHotKeys: Set<HotKeyCombo> = []
    /// 工具文案最短展示时长到期时递增，驱动思考态刷新回「思考中」
    var activityDisplayTick = 0
    /// 按 Bot 预索引的最近历史记录（O(1) 查询，避免滚动/打字时反复过滤反转）
    private(set) var tasksByBot: [String: [DispatchTask]] = [:]
    /// 按 Bot 细粒度隔离的对话模型：后台其他 Bot 更新绝不触发当前对话重算；主窗口与独立窗口共享同一份预编译数据
    @ObservationIgnored var conversationModels: [String: BotConversationModel] = [:]
    /// 缓存各 Bot 的可用技能列表（Bot 或共享技能变化与打开 @ 菜单时刷新，视图渲染期零磁盘 I/O）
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


    // MARK: - 初始化与引擎事件镜像

    init(
        client: EngineClient? = nil,
        captureService: ContextCaptureService = ContextCaptureService()
    ) {
        self.client = client ?? Self.makeClient()
        self.captureService = captureService
        selectedBotId = UserDefaults.standard.string(forKey: Self.selectedBotIdDefaultsKey)
        attach(self.client)
    }

    /// 按设置创建客户端
    private static func makeClient() -> EngineClient {
        guard let endpoint = RemoteServerSettings.endpoint else { return EngineClient() }
        return EngineClient(endpoint: endpoint, kind: .app)
    }

    /// 切换 server，nil 为本机
    func switchServer(address: String?) {
        RemoteServerSettings.address = address
        client.stop()
        client = Self.makeClient()
        hasLoadedSnapshot = false
        attach(client)
    }

    private func attach(_ client: EngineClient) {
        isRemote = client.endpoint.isRemote
        remoteConnected = nil
        remoteRejection = nil
        RemoteFiles.shared.reset(client: isRemote ? client : nil)
        client.onRejected = { [weak self] reason in
            self?.remoteRejection = reason
            self?.remoteConnected = false
        }
        client.onConnectionChange = { [weak self] connected in
            guard let self, self.isRemote else { return }
            self.remoteConnected = connected
        }
        client.onSnapshot = { [weak self] snapshot in self?.apply(snapshot) }
        client.onEvent = { [weak self] event in self?.apply(event) }
        // Bot 经 server 调用 Mac 系统能力（日历 / 提醒事项 / 备忘录 / 快捷指令 / 剪贴板 / 打开应用）
        client.onInvoke = { [weak self] request in
            guard let self else { return SystemActionResponse(id: request.id, ok: false, output: "LuluBot 正在退出") }
            let response = await self.systemService.execute(request: request, settings: self.featureSettings)
            self.permissions.refresh()
            return response
        }
        client.start()
    }

    /// 发出不需要结果的操作，失败时提示
    func send(_ request: EngineRequest) {
        Task { @MainActor [weak self] in
            do {
                try await self?.client.request(request)
            } catch {
                self?.statusBanner = error.localizedDescription
            }
        }
    }

    /// （重新）连上 server 后的全量状态
    private func apply(_ snapshot: EngineSnapshot) {
        apply(.featureSettings(snapshot.featureSettings))
        apply(.agents(snapshot.agents))
        apply(.bots(snapshot.bots))
        apply(.groups(snapshot.groups))
        apply(.railOrder(snapshot.railOrder))
        apply(.tasks(snapshot.tasks))
        apply(.surfaces(snapshot.surfaces))
        apply(.schedules(snapshot.schedules))
        apply(.botStatuses(snapshot.botStatuses))
        apply(.sessionTitles(snapshot.sessionTitles))
        apply(.botActivities(snapshot.botActivities))
        apply(.subagents(snapshot.subagentsByBot))
        apply(.scheduleSessionStatuses(snapshot.scheduleSessionStatuses))
        apply(.imStatuses(snapshot.imStatuses))
        apply(.sharedSkills(snapshot.sharedSkills))
        hasLoadedSnapshot = true
    }

    private func apply(_ event: EngineEvent) {
        switch event {
        case .bots(let next):
            guard bots != next else { return }
            bots = next
            if selectedBotId == nil || !next.contains(where: { $0.id == selectedBotId }) {
                selectedBotId = next.first?.id
            }
            rebuildSkillCache()
        case .agents(let next):
            if agents != next { agents = next }
        case .groups(let next):
            if groups != next { groups = next }
            if let selectedGroupId, !next.contains(where: { $0.id == selectedGroupId }) {
                self.selectedGroupId = nil
            }
        case .railOrder(let next):
            if railOrder != next { railOrder = next }
        case .tasks(let next):
            guard tasks != next else { return }
            tasks = next
            rebuildTaskIndex(from: next)
        case .taskSteps(let updated):
            guard tasks.mergeSteps(from: updated) else { return }
            let key = updated.groupId ?? updated.botId
            tasksByBot[key]?.mergeSteps(from: updated)
            conversationModels[key]?.update(tasks: tasksByBot[key] ?? [])
        case .surfaces(let next):
            guard surfaces != next else { return }
            let affectedBotIds = Set(surfaces.map(\.botId)).union(next.map(\.botId))
            surfaces = next
            for botId in affectedBotIds {
                conversationModels[botId]?.update(surfaces: surfaces(for: botId))
            }
        case .schedules(let next):
            if schedules != next { schedules = next }
        case .botStatuses(let next):
            if botStatuses != next { botStatuses = next }
        case .sessionTitles(let next):
            if sessionTitles != next { sessionTitles = next }
        case .botActivities(let next):
            applyActivities(next)
        case .subagents(let next):
            if subagentsByBot != next { subagentsByBot = next }
        case .scheduleSessionStatuses(let next):
            if scheduleSessionStatuses != next { scheduleSessionStatuses = next }
        case .imStatuses(let next):
            if imStatuses != next { imStatuses = next }
        case .featureSettings(let next):
            applyFeatureSettings(next)
        case .sharedSkills(let next):
            guard sharedSkills != next else { return }
            sharedSkills = next
            rebuildSkillCache()
        case .notify(let kind, let botId, let conversationId):
            guard let bot = bots.first(where: { $0.id == botId }) else { return }
            notifications.notify(kind, bot: bot, conversationId: conversationId)
        case .clearNotifications(let botId):
            notifications.clearNotifications(for: botId)
        case .toast(let message):
            statusBanner = message
        }
    }

    /// 刚结束的工具文案保留到最短展示时长后，再刷新回「思考中」
    private func applyActivities(_ next: [String: BotActivity]) {
        guard botActivities != next else { return }
        let previous = botActivities
        botActivities = next
        for (botId, latest) in next where previous[botId] != latest && latest.kind == .thinking && latest.previousKind != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(BotActivityBridge.minimumToolDisplaySeconds))
                guard let self, self.botActivities[botId] == latest else { return }
                self.activityDisplayTick &+= 1
            }
        }
    }

    private func applyFeatureSettings(_ next: FeatureSettings) {
        guard featureSettings != next else { return }
        let languageChanged = featureSettings.language != next.language
        let fontSizeChanged = featureSettings.chatFontSize != next.chatFontSize
        L10n.preferredLanguage = next.language
        featureSettings = next
        if fontSizeChanged {
            MarkdownCache.invalidateAll()
        }
        if languageChanged || fontSizeChanged {
            for model in conversationModels.values {
                model.invalidateLocalizedCache(chatFontSize: next.chatFontSize)
            }
        }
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


    /// 调整对话正文字号（主窗口与 Bot 独立窗口实时联动并持久化）
    func setChatFontSize(_ nextSize: ChatFontSize) {
        guard featureSettings.chatFontSize != nextSize else { return }
        var updated = featureSettings
        updated.chatFontSize = nextSize
        updateFeatureSettings(updated)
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

    func updateFeatureSettings(_ settings: FeatureSettings) {
        // 先改本地镜像，设置界面立即生效
        apply(.featureSettings(settings))
        send(.updateFeatureSettings(settings))
    }

    // MARK: - Bot 与外部 Agent 生命周期

    func updateBot(_ bot: Bot) { send(.updateBot(bot)) }
    func deleteBot(_ bot: Bot) { send(.deleteBot(bot)) }
    func resetBotContext(_ bot: Bot) { send(.resetBotContext(bot)) }
    func switchBotAgent(_ bot: Bot, to agent: ExternalAgent) { send(.switchBotAgent(bot, agent: agent)) }
    func makeLead(_ bot: Bot) { send(.makeLead(bot)) }
    func updateAgent(_ agent: ExternalAgent) { send(.updateAgent(agent)) }
    func removeAgent(_ agent: ExternalAgent) { send(.removeAgent(agent)) }

    /// 首次启动：拿到快照后仍没有任何 Bot 时显示引导页
    var needsOnboarding: Bool { hasLoadedSnapshot && bots.isEmpty }

    /// 首次启动引导：用选中的 Agent 创建 Lead「鹿鹿 / Lulu」并进入对话
    func createLead(agent: ExternalAgent) {
        createAndSelect(.createLead(agent: agent))
    }

    /// 用选中的 Agent 直接创建 Bot 并切换过去
    func createBot(agent: ExternalAgent) {
        createAndSelect(.createBot(agent: agent))
    }

    private func createAndSelect(_ request: EngineRequest) {
        Task { @MainActor in
            do {
                if case .bot(let bot) = try await client.request(request) { selectBot(bot) }
            } catch {
                statusBanner = L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)")
            }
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

    // MARK: - 编码子 Agent 与终端

    func openSubagentInTerminal(_ subagent: SubagentTerminalInfo) {
        guard ensureLocalSession() else { return }
        let title = L(
            "\(L10n.appName) · \(subagent.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(subagent.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: subagent.name), title: title)
    }

    /// 立即向 herdr 拉一次全量状态（打开面板时刷新）
    func refreshBotStates() async {
        _ = try? await client.request(.refreshBotStates)
    }

    func stopSubagent(_ subagent: SubagentTerminalInfo) {
        send(.stopSubagent(name: subagent.name))
    }

    func openAttachInTerminal(for bot: Bot) {
        guard ensureLocalSession() else { return }
        let title = L(
            "\(L10n.appName) · \(bot.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(bot.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(for: bot), title: title)
    }
}

// MARK: - Agent 安装状态

extension AppState {
    func isAgentInstalled(_ agent: ExternalAgent) -> Bool {
        installedAgentIds.contains(agent.id)
    }

    /// 刷新已安装 Agent：PATH 里能找到的立即算已安装（只查文件），其余在后台用登录 shell 探测；
    /// recheck 绕过探测缓存（引导页「重新检测」）
    func refreshInstalledAgents(recheck: Bool = false) {
        let snapshot = agents
        let liveIds = Set(snapshot.map(\.id))
        let onPath = snapshot.filter { $0.executablePath != nil }.map(\.id)
        installedAgentIds = installedAgentIds.intersection(liveIds).union(onPath)
        Task {
            let ids = await Task.detached(priority: .userInitiated) {
                Set(snapshot.filter { recheck ? $0.isInstalledRechecked : $0.isInstalled }.map(\.id))
            }.value
            guard agents == snapshot else { return }
            installedAgentIds = ids
        }
    }
}
