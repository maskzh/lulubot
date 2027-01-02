import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Foundation
import Observation

/// Mac 端单台服务器连接的类型别名
typealias MacConnection = ServerConnection<ConversationModels>

/// 界面状态层：管理本机 + 多台远程服务器连接池，持有草稿、上下文采集、窗口与通知等纯客户端状态，并把用户操作路由到对应服务器连接
/// - 草稿与上下文采集见 `AppState+DraftAndAttachments.swift`
/// - 投递与交互响应见 `AppState+Dispatch.swift`
/// - 多服务器注册表与连接池见 `AppState+Servers.swift`
@MainActor
@Observable
final class AppState {
    /// 上次选中的会话复合键（崩溃/重启后回到原对话）
    static let selectedConversationDefaultsKey = "LuluBotSelectedConversationRef"
    /// 已置顶的独立窗口集合（保存 `ConversationRef.compositeKey`，跨重启持久化）
    private static let pinnedConversationsDefaultsKey = "LuluBotPinnedBotIds"

    /// 多服务器连接池（本机 + 全部远程服务器）
    @ObservationIgnored let pool: ServerConnectionPool<ConversationModels>
    /// 本机服务器连接（始终存在，负责拉起本机 server 与提供 Mac 系统能力）
    @ObservationIgnored let localConnection: MacConnection
    /// 本机服务器配置存储
    @ObservationIgnored let profileStore: ServerProfileStore
    /// 已保存的远程服务器配置（本机服务器固定存在，不在列表中）
    var remoteProfiles: [ServerProfile] = []

    /// 到本机 server 的连接会话（设置页 / 引导页等服务器级配置入口使用）
    var session: EngineSession { localConnection.session }
    /// 本机 server 的引擎状态镜像（服务器级配置入口使用）
    var mirror: EngineMirror { localConnection.session.mirror }
    var client: EngineClient { localConnection.session.client }
    var isRemote: Bool { localConnection.session.isRemote }
    var remoteConnected: Bool? { localConnection.session.remoteConnected }
    var remoteRejection: String? { localConnection.session.remoteRejection }

    /// 输入框语音按钮（点一下开始、再点一下结束录音，与 iOS 共用）
    let voiceInput = VoiceInputController(levelCount: DS.Layout.voiceWaveBarCount)
    /// 只读访问本机数据（发现技能等）；写入一律经 server
    let store = BotStore()
    /// 只用于生成 attach 命令（在终端 / Rex 中打开会话）
    let runtime = HerdrCoreRuntime()
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()
    let systemService = MacSystemService()
    let notifications = AppNotificationService()
    /// 无连接上下文时的本机模式兜底远程文件管理器
    let fallbackRemoteFiles = RemoteFiles()

    // MARK: 本机引擎状态镜像（只读转发，写入见 `EngineMirror`）

    var bots: [Bot] { mirror.bots }
    /// 全局长期 Bot 列表（项目角色不进入全局侧栏）
    var longTermBots: [Bot] { mirror.longTermBots }
    var agents: [ExternalAgent] { mirror.agents }
    /// 已安装的 Agent id：后台探测后写入，界面只读这个集合（判断 alias / 函数要启动登录 shell，不能在主线程做）
    private(set) var installedAgentIds: Set<String> = []
    var threads: [BotThread] { mirror.threads }
    var tasks: [DispatchTask] { mirror.tasks }
    var surfaces: [BotSurface] { mirror.surfaces }
    var schedules: [BotSchedule] { mirror.schedules }
    var threadStatuses: [String: BotRuntimeStatus] { mirror.threadStatuses }
    var sessionTitles: [String: String] { mirror.sessionTitles }
    var botModels: [String: String] { mirror.botModels }
    var agentModels: [String: [AgentModelOption]] { mirror.agentModels }
    var botUsages: [String: BotUsage] { mirror.botUsages }
    var threadActivities: [String: BotActivity] { mirror.threadActivities }
    var subagentsByThread: [String: [SubagentTerminalInfo]] { mirror.subagentsByThread }
    var imStatuses: [IMChannelKey: IMConnectionState] { mirror.imStatuses }
    var serverSettings: ServerSettings { mirror.serverSettings }
    var sharedSkills: [String] { mirror.sharedSkills }

    // MARK: 客户端状态

    /// 本机服务器已拿到首份快照（之前不判断是否需要引导，避免启动时闪过引导页）
    var hasLoadedSnapshot: Bool { mirror.hasLoadedSnapshot }
    /// 当前主区展示的会话（对话入口的最近会话或项目内会话，由导航状态机派生）
    var selectedConversation: ConversationRef? { mainNavigation.activeConversationRef }
    /// 主窗口主区导航状态（当前入口与三入口记忆位点）
    var mainNavigation = MainNavigationState()
    /// 侧栏项目会话树展开状态（与 iOS 项目 Tab 共用同一规则）
    var projectTreeExpansion = ProjectTreeExpansion(persistsLocally: true)
    /// 首页共享服务器筛选状态（对话 / 项目 / 制品 / 搜索共用）
    @ObservationIgnored let homeFilter: HomeFilterState
    /// 全局搜索聚合模型（侧栏搜索框）
    @ObservationIgnored let homeSearch: HomeSearchModel<ConversationModels>
    /// 制品页共享模型（侧栏制品筛选与右侧网格共用同一实例）
    @ObservationIgnored let artifactModel: ArtifactModel<ConversationModels>
    /// ⌘F 聚焦侧栏全局搜索框的触发计数
    var sidebarSearchFocusRevision: Int = 0
    /// 待对话区消费的跨会话消息定位请求（全局搜索结果点击命中）
    var pendingMessageJump: TranscriptJumpRequest?
    /// 当前位于前台聚焦窗口的会话（由 AppDelegate 随窗口/应用激活实时同步，用于自动标已读与 Bark 抑制）
    var focusedConversation: ConversationRef?
    /// 当前 macOS 应用是否处于前台活跃状态（用于 Bark 智能抑制）
    var isAppActive: Bool = false
    /// 正在录制快捷键（期间暂停全局快捷键）
    var isRecordingHotKey = false
    /// 注册失败的全局快捷键集合（被系统或其他 App 占用）
    var unavailableHotKeys: Set<HotKeyCombo> = []
    /// 本机内嵌 Tailscale 节点状态（由服务器设置页轮询刷新）
    var tailnetStatus: TailnetStatus = .disabled
    /// 本次探测可达的 tailnet 后台服务
    var discoveredTailnetServers: [TailnetPeer] = []
    /// tailnet 上全部设备的当前信息（系统、连接路径等）
    var tailnetPeers: [TailnetPeer] = []
    /// 是否正在探测 tailnet 上的后台服务
    var isDiscoveringTailnetServers = false
    /// 是否已完成过至少一次 tailnet 后台服务探测
    var hasDiscoveredTailnetServers = false
    /// 客户端本地偏好（存本机 UserDefaults，不走服务端协议）
    var clientPreferences: ClientPreferences
    /// 客户端本地偏好存取
    @ObservationIgnored let preferencesStore: ClientPreferencesStore
    /// 渲染缓存对应的偏好（语言、字号变化时让缓存失效）
    @ObservationIgnored private var renderedPreferences: ClientPreferences
    /// 缓存各 Bot 的可用技能列表（键为 `ConversationRef.compositeKey`，仅本机服务器可扫描）
    var cachedSkillsByBot: [String: [String]] = [:]
    /// 全量技能扫描任务（新事件到来时取消旧扫描，避免并发覆盖）
    @ObservationIgnored private var skillRebuildTask: Task<Void, Never>?
    /// 单 Bot 技能刷新任务（按复合键隔离）
    @ObservationIgnored private var skillRefreshTasksByBot: [String: Task<Void, Never>] = [:]
    /// 单个 Bot 技能目录刷新的最短冷却时间（秒）：避免反复开闭 @ 菜单时连续全量扫盘
    private static let skillRefreshCooldown: TimeInterval = 5
    /// 各 Bot 上次触发技能扫描的时间（键为 `ConversationRef.compositeKey`）
    @ObservationIgnored private var skillLastRefreshAt: [String: Date] = [:]

    var isCapturingContext: Bool = false

    /// 轻量瞬态提示（落到当前选中连接，赋值后自动消失）
    var statusBanner: String? {
        get { selectedConnectionOrLocal.session.toast }
        set { selectedConnectionOrLocal.session.toast = newValue }
    }

    /// 已安装的 Rex（含可用 CLI）的 App 路径，启动时探测一次；为 nil 时不显示「在 Rex 中打开」
    let rexAppURL: URL? = {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexLauncher.bundleIdentifier)
        return RexLauncher.cliPath(appURL: url) != nil ? url : nil
    }()
    /// Rex 打开请求的串行化与 session id 记录
    @ObservationIgnored let rexTabOpener = RexTabOpener()
    var panelFocusRevision: Int = 0
    /// 各独立会话输入框聚焦计数（键为 `ConversationRef.compositeKey`）
    var focusRevisionsByBot: [String: Int] = [:]
    /// 各项目独立窗口输入框聚焦计数（键为 `ProjectWindowState.windowKey`）
    var focusRevisionsByWindowKey: [String: Int] = [:]
    /// 已注册的项目独立窗口状态（键为 `ProjectWindowState.windowKey`）
    @ObservationIgnored var registeredProjectWindows: [String: ProjectWindowState] = [:]
    /// 进行中的项目懒创建草稿 → 发起窗口（多窗口并存时按草稿归属精确路由转正）
    @ObservationIgnored var projectDraftOwners: [String: ProjectWindowState] = [:]
    /// 项目独立窗口选中会话变化计数（驱动前台焦点与通知抑制刷新）
    var projectWindowSelectionRevision: Int = 0
    var moreMenuToggleRevision: Int = 0
    var moreMenuToggleByBot: [String: Int] = [:]
    var botInfoToggleRevision: Int = 0
    /// 各独立窗口 Bot 详情开合触发计数（键为窗口隔离键：会话复合键 / 项目窗口键）
    var botInfoToggleByBot: [String: Int] = [:]
    /// ⇧⌘R 重命名当前会话触发计数（主窗口）
    var renameThreadToggleRevision: Int = 0
    /// 各独立窗口重命名当前会话触发计数（键为窗口隔离键）
    var renameThreadToggleByBot: [String: Int] = [:]
    /// ⇧⌘N / 调试路由触发的「新建项目」计数（侧栏项目「+」同源流程）
    var newProjectToggleRevision: Int = 0
    /// ⌃⌘N 触发的「新建 Bot」计数（侧栏对话「+」同源菜单）
    var newBotToggleRevision: Int = 0
    var addMenuToggleRevision: Int = 0
    var addMenuToggleByBot: [String: Int] = [:]
    var shortcutsToggleRevision: Int = 0
    var shortcutsToggleByBot: [String: Int] = [:]
    /// 已置顶的独立窗口集合（保存 `ConversationRef.compositeKey` 与项目窗口隔离键）
    var pinnedConversationKeys: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: "LuluBotPinnedBotIds") ?? []).filter {
            ProjectWindowState.isProjectWindowKey($0) || ConversationRef(rawValue: $0) != nil
        }
    )

    // MARK: - 快捷键与窗口状态

    var isQuickEntryHotKeyUnavailable: Bool {
        guard let combo = quickEntryHotKey else { return false }
        return unavailableHotKeys.contains(combo)
    }

    var quickEntryHotKey: HotKeyCombo? {
        if clientPreferences.disableQuickEntryHotKey { return nil }
        return clientPreferences.quickEntryHotKey ?? HotKeyManager.quickEntry
    }

    func updateQuickEntryHotKey(_ combo: HotKeyCombo?) {
        var updated = clientPreferences
        if let combo {
            updated.quickEntryHotKey = combo
            updated.disableQuickEntryHotKey = false
        } else {
            updated.quickEntryHotKey = nil
            updated.disableQuickEntryHotKey = true
        }
        updateClientPreferences(updated)
    }

    func updateBotHotKey(_ combo: HotKeyCombo?, for bot: Bot, on connection: MacConnection? = nil) {
        var updated = bot
        updated.hotKey = combo
        updateBot(updated, on: connection)
    }

    /// 检查即将录制的全局快捷键是否与主窗口或其他 Bot 冲突，返回冲突项名称
    func hotKeyConflictName(for combo: HotKeyCombo, excludingMain: Bool = false, excludingRef: ConversationRef? = nil) -> String? {
        if !excludingMain, let main = quickEntryHotKey, main.conflicts(with: combo) {
            return L("打开主窗口", "Open Main Window")
        }
        for connection in sortedConnections {
            let mirror = connection.session.mirror
            for bot in mirror.bots {
                let ref = ConversationRef(serverId: connection.id, conversationId: bot.id)
                if ref == excludingRef { continue }
                if let existing = bot.hotKey, existing.conflicts(with: combo) {
                    return bot.name
                }
            }
        }
        return nil
    }

    /// 按窗口隔离键持久化独立窗口置顶状态（Bot 独立窗口与项目独立窗口共用）
    func setWindowPinned(_ pinned: Bool, forWindowKey key: String) {
        if pinned {
            pinnedConversationKeys.insert(key)
        } else {
            pinnedConversationKeys.remove(key)
        }
        UserDefaults.standard.set(pinnedConversationKeys.sorted(), forKey: Self.pinnedConversationsDefaultsKey)
    }

    func setConversationWindowPinned(_ pinned: Bool, for ref: ConversationRef) {
        setWindowPinned(pinned, forWindowKey: ref.compositeKey)
    }

    // MARK: - 派生状态查询

    func subagents(for bot: Bot) -> [SubagentTerminalInfo] { mirror.subagents(for: bot) }
    func subagents(forThread threadId: String) -> [SubagentTerminalInfo] { mirror.subagents(forThread: threadId) }
    func pendingBlockingSurfaces(for bot: Bot) -> [BotSurface] { mirror.pendingBlockingSurfaces(for: bot) }
    func pendingBlockingSurfaces(forThread threadId: String) -> [BotSurface] { mirror.pendingBlockingSurfaces(forThread: threadId) }
    func surfaces(for threadId: String) -> [BotSurface] { mirror.surfaces(for: threadId) }
    func surface(id: String) -> BotSurface? { mirror.surface(id: id) }
    func status(of bot: Bot) -> BotRuntimeStatus { mirror.status(of: bot) }
    func status(of thread: BotThread, bot: Bot? = nil) -> BotRuntimeStatus { mirror.status(of: thread, bot: bot) }

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(
            preferences: clientPreferences,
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

    /// 本机服务器当前选中的 Bot（单服/设置与引导用）
    var selectedBot: Bot? {
        if let selected = selectedConversation, selected.serverId == ServerIdentifier.local,
           let bot = localConnection.session.mirror.target(for: selected.conversationId)?.bot {
            return bot
        }
        return longTermBots.first ?? bots.first
    }

    func agent(for bot: Bot) -> ExternalAgent? { mirror.agent(for: bot) }
    func agent(for id: String) -> ExternalAgent? { mirror.agent(for: id) }
    var activeTaskCount: Int {
        pool.connections.reduce(0) { $0 + $1.session.mirror.activeTaskCount }
    }
    var totalUnreadCount: Int { pool.totalUnreadCount }

    /// 构造菜单栏（Helper 与开发态共用）的完整状态载荷：多服务器合并排序后的全部会话 + 跨服活跃项目
    func menuBarStatePayload() -> MenuBarIPC.StatePayload {
        let items: [MenuBarIPC.ConversationItem] = pool.sortedConversations().map { item in
            let connection = item.connection
            let mirror = connection.session.mirror
            let remoteFiles = connection.session.remoteFiles
            let bot = item.target.bot
            // 读取 RemoteFiles.revision：远程自定义头像落盘后及时刷新菜单栏同步载荷
            _ = remoteFiles.revision
            return MenuBarIPC.ConversationItem(
                id: bot.id,
                serverId: connection.id,
                name: bot.name,
                avatar: resolvedMenuBarAvatar(bot.avatar, remoteFiles: remoteFiles),
                unreadCount: mirror.unreadCount(forBot: bot),
                hotKey: bot.hotKey,
                activity: MenuBarIPC.ConversationItem.activityText(for: mirror.status(of: bot))
            )
        }
        let projects: [MenuBarIPC.ProjectItem] = activeProjectItems.map { item in
            let overview = item.overview
            let lead = overview.leadBot.map {
                MenuBarIPC.AvatarDescriptor(name: $0.name, avatar: resolvedMenuBarAvatar($0.avatar, remoteFiles: item.connection.session.remoteFiles))
            }
            return MenuBarIPC.ProjectItem(
                id: item.project.id,
                serverId: item.connection.id,
                name: item.project.name,
                unreadCount: overview.unreadCount,
                activity: MenuBarIPC.ProjectItem.activityText(
                    hasWaitingConfirmation: overview.hasWaitingConfirmation,
                    workingCount: overview.workingThreadCount
                ),
                lead: lead
            )
        }
        return MenuBarIPC.StatePayload(
            hasActiveTasks: MenuBarIPC.hasActiveWork(activeTaskCount: activeTaskCount, conversations: items, projects: projects),
            totalUnread: totalUnreadCount,
            conversations: items,
            projects: projects,
            language: clientPreferences.language,
            quickEntryHotKey: quickEntryHotKey,
            openTarget: clientPreferences.notificationOpensIn
        )
    }

    /// 解析菜单栏头像字段：自定义图片路径优先取该连接本地/远程已缓存文件路径，未缓存时触发后台下载
    private func resolvedMenuBarAvatar(_ avatar: String?, remoteFiles: RemoteFiles) -> String? {
        guard let avatar, avatar.hasPrefix("/") else { return avatar }
        if let local = remoteFiles.cached(avatar) {
            return local
        }
        Task { await remoteFiles.fetch(URL(fileURLWithPath: avatar)) }
        return avatar
    }

    // MARK: - 初始化与引擎事件镜像

    init(captureService: ContextCaptureService = ContextCaptureService()) {
        let prefsStore = ClientPreferencesStore()
        let prefs = prefsStore.load()
        preferencesStore = prefsStore
        clientPreferences = prefs
        renderedPreferences = prefs
        L10n.preferredLanguage = prefs.language
        self.captureService = captureService

        let store = ServerProfileStore()
        profileStore = store
        let loadedProfiles = ServerProfile.normalized(store.load(), excludingLocal: true)
        remoteProfiles = loadedProfiles

        let createdPool = ServerConnectionPool<ConversationModels>(
            clientKind: .app,
            cache: .standard,
            draftStore: .standard,
            chatFontSize: prefs.chatFontSize,
            showsReplyActions: true,
            serverURL: EngineProtocol.bundledServerURL()
        )
        createdPool.sync(addresses: [ServerIdentifier.local] + loadedProfiles.map(\.address))
        guard let local = createdPool.connection(for: ServerIdentifier.local) else {
            fatalError("本机服务器连接初始化失败")
        }
        pool = createdPool
        localConnection = local
        let filter = HomeFilterState()
        homeFilter = filter
        homeSearch = HomeSearchModel(pool: createdPool, filter: filter)
        artifactModel = ArtifactModel(pool: createdPool, sortOrder: prefs.artifactSortOrder)

        if let raw = UserDefaults.standard.string(forKey: Self.selectedConversationDefaultsKey),
           let ref = ConversationRef(rawValue: raw) {
            mainNavigation = MainNavigationState(lastChatRef: ref)
        }

        pool.onEvent = { [weak self] serverId, event, changed in
            self?.handle(serverId: serverId, event: event, changed: changed)
        }
        pool.onConnected = { [weak self] serverId in
            guard let self, let connection = self.pool.connection(for: serverId) else { return }
            self.syncPresence(for: connection)
            if serverId == ServerIdentifier.local {
                self.refreshInstalledAgents()
            }
        }
        // Bot 经 server 调用 Mac 系统能力（仅本机服务器提供）
        pool.onInvoke = { [weak self] serverId, request in
            guard let self else { return SystemActionResponse(id: request.id, ok: false, output: "Lulu Bot 正在退出") }
            return await self.handleSystemInvoke(serverId: serverId, request: request)
        }
        for connection in pool.connections {
            configureConnection(connection)
        }
        // 监听本机 server 快照与事件用于安装状态刷新
        syncPresenceForAll()
    }

    /// 配置单台连接的客户端回调（@ 菜单目录、懒创建草稿转正导航等）
    func configureConnection(_ connection: MacConnection) {
        connection.session.mentionCatalog = { [weak self, weak connection] target in
            guard let self, let connection else { return [] }
            return self.buildMentionCatalog(for: target, connection: connection)
        }
        let serverId = connection.id
        connection.session.onDraftThreadCreated = { [weak self] draftId, thread in
            self?.handleDraftThreadCreated(draftId: draftId, thread: thread, serverId: serverId)
        }
    }

    /// 处理 server 转来的 Mac 系统能力调用
    private func handleSystemInvoke(serverId: String, request: SystemActionRequest) async -> SystemActionResponse {
        guard serverId == ServerIdentifier.local else {
            return SystemActionResponse(id: request.id, ok: false, output: L("仅本机服务端提供 Mac 系统能力", "Only the local server provides Mac capabilities"))
        }
        // 手机端请求在本机用 Rex 打开会话
        if request.action == SystemActionRequest.openInRexAction {
            guard let bot = localConnection.session.mirror.bots.first(where: { $0.id == request.botId }) else {
                return SystemActionResponse(id: request.id, ok: false, output: L("找不到这个 Bot", "Bot not found"))
            }
            if let name = request.arguments[SystemActionRequest.subagentArgument] {
                guard let subagent = localConnection.session.mirror.subagents(for: bot).first(where: { $0.name == name }) else {
                    return SystemActionResponse(id: request.id, ok: false, output: L("子代理已结束", "Subagent has ended"))
                }
                openSubagentInRex(subagent, connection: localConnection)
                return SystemActionResponse(id: request.id, ok: true, output: "")
            }
            let target = localConnection.session.mirror.openInRexTarget(
                for: bot,
                threadId: request.arguments[SystemActionRequest.openInRexThreadArgument]
            )
            guard case .terminal(let threadId, let terminalName) = target else {
                return SystemActionResponse(id: request.id, ok: false, output: L("会话尚未启动", "Session not started"))
            }
            openInRexForSystem(bot: bot, threadId: threadId, terminalName: terminalName, connection: localConnection)
            return SystemActionResponse(id: request.id, ok: true, output: "")
        }
        let response = await systemService.execute(request: request, preferences: clientPreferences)
        permissions.refresh()
        return response
    }

    /// 发出不需要结果的操作，失败时在对应连接上提示（与 iOS 共用 `EngineSession.perform`）
    func send(_ request: EngineRequest, on connection: MacConnection? = nil) {
        (connection ?? localConnection).session.perform(request)
    }

    /// 同步 macOS 前后台活跃与聚焦会话状态给所有连接（按连接精确上报存在感）
    func updatePresence(isActive: Bool, focusedConversation: ConversationRef?) {
        self.isAppActive = isActive
        if self.focusedConversation != focusedConversation {
            self.focusedConversation = focusedConversation
        }
        for connection in pool.connections {
            let focusedId = focusedConversation?.serverId == connection.id ? focusedConversation?.conversationId : nil
            connection.session.updatePresence(ClientPresencePayload(
                platform: ClientPresencePayload.macOSPlatform,
                isActive: isActive,
                focusedConversationId: focusedId
            ))
        }
    }

    /// 引擎事件写入镜像之后：Mac 端的派生缓存、选中项修正、通知与提示
    private func handle(serverId: String, event: EngineEvent, changed: Bool) {
        guard let connection = pool.connection(for: serverId) else { return }
        switch event {
        case .notify(let kind, let botId, let conversationId):
            guard let bot = connection.session.mirror.bots.first(where: { $0.id == botId }) else { return }
            notifications.notify(kind, bot: bot, serverId: serverId, conversationId: conversationId)
            return
        case .clearNotifications(let botId):
            notifications.clearNotifications(for: ConversationRef(serverId: serverId, conversationId: botId))
            return
        case .toast:
            return
        case .serverSettings(let next) where serverId == ServerIdentifier.local && !next.enableRemoteAccess:
            // 本机 server 的独立 Tailscale 节点一律开启（设置里不开放开关），只要登录就能被手机连
            var enabled = next
            enabled.enableRemoteAccess = true
            updateServerSettings(enabled, on: connection)
            return
        default:
            break
        }
        guard changed else { return }
        switch event {
        case .bots, .threads, .threadsSnapshot:
            ensureValidSelection()
            mainNavigation.removeMissingProject(serverId: serverId) { projectId in
                connection.session.mirror.project(id: projectId) != nil
            }
            ensureProjectSelection()
            if serverId == ServerIdentifier.local {
                rebuildSkillCache()
            }
        case .projects:
            mainNavigation.removeMissingProject(serverId: serverId) { projectId in
                connection.session.mirror.project(id: projectId) != nil
            }
            ensureProjectSelection()
        case .agents:
            if serverId == ServerIdentifier.local {
                refreshInstalledAgents()
            }
        case .sharedSkills:
            if serverId == ServerIdentifier.local {
                rebuildSkillCache()
            }
        default:
            break
        }
        syncProjectWindows(for: serverId)
    }

    /// 当前选中的服务器连接（视图未明确指定连接时使用）
    var selectedConnectionOrLocal: MacConnection {
        if let ref = selectedConversationRef, let connection = pool.connection(for: ref) {
            return connection
        }
        return localConnection
    }

    /// 语言或字号变化时切换全局语言并让所有连接渲染缓存失效
    private func applyRenderSettings(_ next: ClientPreferences) {
        let languageChanged = renderedPreferences.language != next.language
        let fontSizeChanged = renderedPreferences.chatFontSize != next.chatFontSize
        renderedPreferences = next
        if languageChanged {
            L10n.preferredLanguage = next.language
        }
        if fontSizeChanged {
            MarkdownCache.invalidateAll()
        }
        if languageChanged || fontSizeChanged {
            for connection in pool.connections {
                connection.conversationModels.invalidateRendering(chatFontSize: next.chatFontSize)
            }
        }
    }

    /// 打开 @ 菜单时在后台重新扫描该 Bot 的技能目录（仅本机服务器可扫描；无变化时不触发重绘）
    func refreshSkills(for bot: Bot, serverId: String) {
        guard serverId == ServerIdentifier.local else { return }
        let store = store
        let agent = agent(for: bot)
        let key = ConversationRef(serverId: serverId, conversationId: bot.id).compositeKey
        let now = Date()
        if let last = skillLastRefreshAt[key], now.timeIntervalSince(last) < Self.skillRefreshCooldown {
            return
        }
        skillLastRefreshAt[key] = now
        skillRefreshTasksByBot[key]?.cancel()
        skillRefreshTasksByBot[key] = Task { [weak self] in
            let skills = await Task.detached(priority: .utility) {
                store.discoverAvailableSkills(for: bot, agent: agent).filter { !MentionParser.hiddenInternalSkills.contains($0) }
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.cachedSkillsByBot[key] != skills {
                self.cachedSkillsByBot[key] = skills
            }
        }
    }

    private func rebuildSkillCache() {
        let store = store
        let snapshotBots = bots
        let snapshotAgents = agents
        let serverId = ServerIdentifier.local
        skillRebuildTask?.cancel()
        skillRebuildTask = Task { [weak self] in
            let skillMap = await Task.detached(priority: .utility) {
                var result: [String: [String]] = [:]
                for bot in snapshotBots {
                    if Task.isCancelled { return result }
                    let agent = snapshotAgents.first { $0.id == bot.agentId }
                    let key = ConversationRef(serverId: serverId, conversationId: bot.id).compositeKey
                    result[key] = store.discoverAvailableSkills(for: bot, agent: agent)
                        .filter { !MentionParser.hiddenInternalSkills.contains($0) }
                }
                return result
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.cachedSkillsByBot != skillMap {
                self.cachedSkillsByBot = skillMap
            }
        }
    }

    /// 调整对话正文字号（所有窗口与连接实时联动并持久化）
    func setChatFontSize(_ nextSize: ChatFontSize) {
        guard clientPreferences.chatFontSize != nextSize else { return }
        var updated = clientPreferences
        updated.chatFontSize = nextSize
        updateClientPreferences(updated)
    }

    /// 更新本地偏好：立即生效并写入本机 UserDefaults
    func updateClientPreferences(_ next: ClientPreferences) {
        guard next != clientPreferences else { return }
        clientPreferences = next
        preferencesStore.save(next)
        applyRenderSettings(next)
    }

    /// 按字段路径更新单个本地偏好（列表排序与筛选共用）
    func setClientPreference<Value>(_ keyPath: WritableKeyPath<ClientPreferences, Value>, _ value: Value) {
        var updated = clientPreferences
        updated[keyPath: keyPath] = value
        updateClientPreferences(updated)
    }

    /// 更新服务端设置：先改对应连接的本地镜像，设置界面立即生效
    func updateServerSettings(_ settings: ServerSettings, on connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        _ = target.session.mirror.apply(.serverSettings(settings))
        send(.updateServerSettings(settings), on: target)
    }

    // MARK: - Bot 与外部 Agent 生命周期（默认本机服务器）

    func updateBot(_ bot: Bot, on connection: MacConnection? = nil) { send(.updateBot(bot), on: connection) }
    func deleteBot(_ bot: Bot, purgeData: Bool = false, on connection: MacConnection? = nil) {
        send(.deleteBot(bot, purgeData: purgeData), on: connection)
    }
    /// 清空默认话题上下文（轮换会话），仅默认话题菜单的「清空上下文」入口使用
    func resetBotContext(_ bot: Bot, on connection: MacConnection? = nil) {
        send(.resetBotContext(bot), on: connection)
    }
    func switchBotAgent(_ bot: Bot, to agent: ExternalAgent, on connection: MacConnection? = nil) {
        send(.switchBotAgent(bot, agent: agent), on: connection)
    }
    func makeLead(_ bot: Bot, on connection: MacConnection? = nil) { send(.makeLead(bot), on: connection) }
    func updateAgent(_ agent: ExternalAgent) { send(.updateAgent(agent)) }
    func removeAgent(_ agent: ExternalAgent) { send(.removeAgent(agent)) }

    /// 首次启动：本机拿到快照后仍没有任何 Bot 时显示引导页
    var needsOnboarding: Bool { hasLoadedSnapshot && bots.isEmpty }

    /// 首次启动引导：用选中的 Agent 创建 Lead「鹿鹿 / Lulu」并进入对话
    func createLead(agent: ExternalAgent) {
        createAndSelect(.createLead(agent: agent), connection: localConnection, enableInitialSelectionPopupTarget: true)
    }

    /// 用选中的 Agent 在指定服务器直接创建 Bot 并切换过去（默认本机服务器）
    func createBot(agent: ExternalAgent, on connection: MacConnection? = nil) {
        createAndSelect(.createBot(agent: agent), connection: connection ?? localConnection)
    }

    private func createAndSelect(
        _ request: EngineRequest,
        connection: MacConnection,
        enableInitialSelectionPopupTarget: Bool = false
    ) {
        Task { @MainActor in
            if let bot = await connection.session.createBot(request) {
                let ref = ConversationRef(serverId: connection.id, conversationId: bot.id)
                if enableInitialSelectionPopupTarget {
                    var updated = clientPreferences
                    updated.enableInitialSelectionPopupTargetIfNeeded(ref)
                    updateClientPreferences(updated)
                }
                selectConversation(ref)
            }
        }
    }

    func selectBot(_ bot: Bot, serverId: String = ServerIdentifier.local) {
        selectConversation(ConversationRef(serverId: serverId, conversationId: bot.id))
    }

    /// 主窗口切到指定会话：项目内话题进入项目入口并绑定所属项目、自动展开侧栏项目，其余进入对话入口
    func selectConversation(_ ref: ConversationRef) {
        let projectId = pool.connection(for: ref)?.session.mirror.thread(id: ref.conversationId)?.projectId
        let previous = mainNavigation.activeConversationRef
        discardMainWindowDraftIfLeaving(previous, to: ref)
        if let projectId {
            projectTreeExpansion.expand(ProjectHomeRef(serverId: ref.serverId, projectId: projectId))
        }
        mainNavigation.selectConversation(ref, projectId: projectId)
        guard previous != ref else { return }
        UserDefaults.standard.set(ref.compositeKey, forKey: Self.selectedConversationDefaultsKey)
        notifications.clearNotifications(for: ref)
        pool.connection(for: ref)?.session.toast = nil
        panelFocusRevision += 1
    }

    /// 主窗口切到指定会话（`ConversationRef`）
    func focusConversation(for ref: ConversationRef) {
        selectConversation(ref)
    }

    /// 从主窗口选中项 / 独立窗口中寻找当前 Bot（终端、Rex、新话题等只对 Bot 有效）
    func bot(for ref: ConversationRef?) -> Bot? {
        guard let ref, let connection = pool.connection(for: ref) else { return nil }
        return connection.session.mirror.bots.first { $0.id == ref.conversationId }
    }

    // MARK: - 子代理与终端

    func refreshBotStates(on connection: MacConnection? = nil) async {
        _ = try? await (connection ?? localConnection).session.request(.refreshBotStates)
    }

    /// 主动刷新指定 Bot 的用量（仅 agy 会触发外部查询）
    func refreshBotUsage(botId: String, on connection: MacConnection? = nil) async {
        _ = try? await (connection ?? localConnection).session.request(.refreshBotUsage(botId: botId))
    }

    func stopSubagent(_ subagent: SubagentTerminalInfo, on connection: MacConnection? = nil) {
        send(.stopSubagent(name: subagent.name), on: connection)
    }
}

// MARK: - Agent 安装状态

extension AppState {
    func isAgentInstalled(_ agent: ExternalAgent) -> Bool {
        installedAgentIds.contains(agent.id)
    }

    /// 刷新本机已安装 Agent：PATH 里能找到的立即算已安装（只查文件），其余在后台用登录 shell 探测；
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
