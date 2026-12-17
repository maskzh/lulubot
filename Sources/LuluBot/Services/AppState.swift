import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Foundation
import Observation

/// 界面状态层：镜像 `BotEngine` 推来的业务状态，持有草稿、上下文采集、窗口与通知等纯客户端状态，并把用户操作转给引擎
/// - 草稿与上下文采集见 `AppState+DraftAndContext.swift`
/// - 投递与交互响应见 `AppState+Dispatch.swift`
@MainActor
@Observable
final class AppState {
    /// 上次选中的会话复合键（崩溃/重启后回到原对话）
    private static let selectedBotIdDefaultsKey = "LuluBotSelectedBotId"
    /// 已置顶的独立窗口集合（仅作用于独立窗口，通过 UserDefaults 跨重启持久化复合键）
    private static let pinnedBotIdsDefaultsKey = "LuluBotPinnedBotIds"

    /// 本机默认 serverId 下的会话复合键（统一用于持久化）
    private static func localCompositeKey(_ conversationId: String) -> String {
        ConversationRef(serverId: ServerIdentifier.local, conversationId: conversationId).compositeKey
    }

    /// 从本机复合键解析会话 ID，非本机或格式不合法时返回 nil
    private static func localConversationId(from key: String) -> String? {
        guard let ref = ConversationRef(rawValue: key), ref.serverId == ServerIdentifier.local else { return nil }
        return ref.conversationId
    }

    /// 到 lulubot-server 的连接与引擎状态镜像（与 iOS 共用）
    let session: EngineSession
    /// 输入框语音按钮（点一下开始、再点一下结束录音，与 iOS 共用）
    let voiceInput = VoiceInputController(levelCount: DS.Layout.voiceWaveBarCount)
    var client: EngineClient { session.client }
    var isRemote: Bool { session.isRemote }
    var remoteConnected: Bool? { session.remoteConnected }
    var remoteRejection: String? { session.remoteRejection }
    var mirror: EngineMirror { session.mirror }
    /// 只读访问本机数据（发现技能等）；写入一律经 server
    let store = BotStore()
    /// 只用于生成 attach 命令（在终端 / Rex 中打开会话）
    let runtime = HerdrCoreRuntime()
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()
    let systemService = MacSystemService()
    let notifications = AppNotificationService()

    // MARK: 引擎状态镜像（只读转发，写入见 `EngineMirror`）

    var bots: [Bot] { mirror.bots }
    var agents: [ExternalAgent] { mirror.agents }
    /// 已安装的 Agent id：后台探测后写入，界面只读这个集合（判断 alias / 函数要启动登录 shell，不能在主线程做）
    private(set) var installedAgentIds: Set<String> = []
    /// 群聊列表（见 `AppState+Group.swift`）
    var groups: [BotGroup] { mirror.groups }
    var railOrder: [String] { mirror.railOrder }
    var tasks: [DispatchTask] { mirror.tasks }
    var surfaces: [BotSurface] { mirror.surfaces }
    var schedules: [BotSchedule] { mirror.schedules }
    var botStatuses: [String: BotRuntimeStatus] { mirror.botStatuses }
    var sessionTitles: [String: String] { mirror.sessionTitles }
    var botModels: [String: String] { mirror.botModels }
    var agentModels: [String: [AgentModelOption]] { mirror.agentModels }
    var botUsages: [String: BotUsage] { mirror.botUsages }
    var botActivities: [String: BotActivity] { mirror.botActivities }
    var subagentsByBot: [String: [SubagentTerminalInfo]] { mirror.subagentsByBot }
    var scheduleSessionStatuses: [String: BotRuntimeStatus] { mirror.scheduleSessionStatuses }
    var imStatuses: [IMChannelKey: IMConnectionState] { mirror.imStatuses }
    var serverSettings: ServerSettings { mirror.serverSettings }
    var sharedSkills: [String] { mirror.sharedSkills }

    // MARK: 客户端状态

    /// 已拿到 server 的首份快照（之前不判断是否需要引导，避免启动时闪过引导页）
    var hasLoadedSnapshot: Bool { mirror.hasLoadedSnapshot }
    var selectedBotId: String?
    /// 主窗口当前打开的群聊（为空时显示选中的 Bot）
    var selectedGroupId: String?
    /// 当前位于前台聚焦窗口的会话 ID（由 AppDelegate 随窗口/应用激活实时同步，用于自动标已读与 Bark 抑制）
    var focusedConversationId: String?
    /// 当前 macOS 应用是否处于前台活跃状态（用于 Bark 智能抑制）
    var isAppActive: Bool = false
    /// 正在录制快捷键（期间暂停全局快捷键）
    var isRecordingHotKey = false
    /// 注册失败的全局快捷键集合（被系统或其他 App 占用）
    var unavailableHotKeys: Set<HotKeyCombo> = []
    /// 各会话的对话模型（与 iOS 共用 `ConversationModels`）
    @ObservationIgnored let conversationModels: ConversationModels
    /// 客户端本地偏好（存本机 UserDefaults，不走服务端协议）
    var clientPreferences: ClientPreferences
    /// 客户端本地偏好存取
    @ObservationIgnored let preferencesStore: ClientPreferencesStore
    /// 渲染缓存对应的偏好（语言、字号变化时让缓存失效）
    @ObservationIgnored private var renderedPreferences: ClientPreferences
    /// 缓存各 Bot 的可用技能列表（Bot 或共享技能变化与打开 @ 菜单时后台刷新，主线程零磁盘 I/O）
    var cachedSkillsByBot: [String: [String]] = [:]
    /// 全量技能扫描任务（新事件到来时取消旧扫描，避免并发覆盖）
    @ObservationIgnored private var skillRebuildTask: Task<Void, Never>?
    /// 单 Bot 技能刷新任务（按 Bot ID 隔离）
    @ObservationIgnored private var skillRefreshTasksByBot: [String: Task<Void, Never>] = [:]

    /// 各会话的输入草稿与待发送上下文（与 iOS 共用）
    var drafts: ComposerDrafts { session.drafts }
    var isCapturingContext: Bool = false

    /// 轻量瞬态提示（与 iOS 共用 `EngineSession.toast`，赋值后自动消失）
    var statusBanner: String? {
        get { session.toast }
        set { session.toast = newValue }
    }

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
    var pinnedBotIds: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: "LuluBotPinnedBotIds") ?? []).compactMap { AppState.localConversationId(from: $0) }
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
        UserDefaults.standard.set(pinnedBotIds.sorted().map { Self.localCompositeKey($0) }, forKey: Self.pinnedBotIdsDefaultsKey)
    }

    // MARK: - 派生状态查询

    func subagents(for bot: Bot) -> [SubagentTerminalInfo] { mirror.subagents(for: bot) }
    func pendingBlockingSurfaces(for bot: Bot) -> [BotSurface] { mirror.pendingBlockingSurfaces(for: bot) }
    func surfaces(for botId: String) -> [BotSurface] { mirror.surfaces(for: botId) }
    func surface(id: String) -> BotSurface? { mirror.surface(id: id) }
    func status(of bot: Bot) -> BotRuntimeStatus { mirror.status(of: bot) }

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

    var selectedBot: Bot? {
        bots.first { $0.id == selectedBotId } ?? bots.first
    }

    /// 指定会话的最近对话记录（O(1) 预索引读取，供主窗口与独立 Bot 窗口各自独立渲染）
    func tasks(for botId: String) -> [DispatchTask] { mirror.tasks(for: botId) }

    /// 获取指定 Bot 独立的对话模型（主窗口与 Bot 独立窗口共享同一份后台预编译数据）
    func conversationModel(for botId: String) -> BotConversationModel {
        conversationModels.model(for: botId)
    }

    func agent(for bot: Bot) -> ExternalAgent? { mirror.agent(for: bot) }
    func agent(for id: String) -> ExternalAgent? { mirror.agent(for: id) }
    var activeTaskCount: Int { mirror.activeTaskCount }
    var totalUnreadCount: Int { mirror.totalUnreadCount }

    func unreadCount(for conversationId: String) -> Int {
        mirror.unreadCount(for: conversationId)
    }

    func markRead(conversationId: String, at date: Date? = nil) {
        session.markRead(conversationId: conversationId, at: date)
    }

    /// 构造菜单栏（Helper 与开发态共用）的完整状态载荷：包含活跃任务、总未读与全部单聊/群聊头像及未读数
    func menuBarStatePayload() -> MenuBarIPC.StatePayload {
        // 读取 RemoteFiles.revision：远程自定义头像落盘后及时刷新菜单栏同步载荷
        _ = RemoteFiles.shared.revision
        let items: [MenuBarIPC.ConversationItem] = railTargets.map { target in
            switch target {
            case .bot(let bot):
                return MenuBarIPC.ConversationItem(
                    id: bot.id,
                    name: bot.name,
                    isGroup: false,
                    avatar: resolvedMenuBarAvatar(bot.avatar),
                    unreadCount: unreadCount(for: bot.id),
                    hotKey: bot.hotKey,
                    activity: MenuBarIPC.ConversationItem.activityText(for: status(of: bot))
                )
            case .group(let group):
                let memberAvatars = members(of: target)
                    .prefix(MenuBarIPC.ConversationItem.maxGroupAvatarMembers)
                    .map { MenuBarIPC.AvatarDescriptor(name: $0.name, avatar: resolvedMenuBarAvatar($0.avatar)) }
                return MenuBarIPC.ConversationItem(
                    id: group.id,
                    name: group.name,
                    isGroup: true,
                    memberAvatars: Array(memberAvatars),
                    unreadCount: unreadCount(for: group.id),
                    hotKey: nil
                )
            }
        }
        return MenuBarIPC.StatePayload(
            hasActiveTasks: MenuBarIPC.hasActiveWork(activeTaskCount: activeTaskCount, conversations: items),
            totalUnread: totalUnreadCount,
            conversations: items,
            language: clientPreferences.language,
            quickEntryHotKey: quickEntryHotKey
        )
    }

    /// 解析菜单栏头像字段：自定义图片路径优先取本地/远程已缓存文件路径，未缓存时触发后台下载
    private func resolvedMenuBarAvatar(_ avatar: String?) -> String? {
        guard let avatar, avatar.hasPrefix("/") else { return avatar }
        if let local = RemoteFiles.shared.cached(avatar) {
            return local
        }
        Task { await RemoteFiles.shared.fetch(URL(fileURLWithPath: avatar)) }
        return avatar
    }


    // MARK: - 初始化与引擎事件镜像

    init(
        client: EngineClient? = nil,
        captureService: ContextCaptureService = ContextCaptureService()
    ) {
        let prefsStore = ClientPreferencesStore()
        let prefs = prefsStore.load()
        preferencesStore = prefsStore
        clientPreferences = prefs
        renderedPreferences = prefs
        L10n.preferredLanguage = prefs.language
        // 只有正式连接本机 server 时用本地缓存（注入客户端的场景不读写缓存）
        session = EngineSession(client: client ?? Self.makeClient(), cache: client == nil ? .standard : nil)
        conversationModels = ConversationModels(mirror: session.mirror, chatFontSize: prefs.chatFontSize, showsReplyActions: true)
        conversationModels.earlierHistoryLoader = { [session] conversationId, beforeTaskId, limit in
            guard case .taskHistory(let page) = try? await session.request(.taskHistory(
                conversationId: conversationId, beforeTaskId: beforeTaskId, limit: limit
            )) else { return nil }
            return page
        }
        self.captureService = captureService
        if let raw = UserDefaults.standard.string(forKey: Self.selectedBotIdDefaultsKey) {
            selectedBotId = Self.localConversationId(from: raw)
        }
        session.onEvent = { [weak self] event, changed in self?.handle(event, changed: changed) }
        // Mac 的 @ 目录带本机扫描到的 Bot 专属技能
        session.mentionCatalog = { [weak self] in self?.buildMentionCatalog(for: $0) ?? [] }
        // Bot 经 server 调用 Mac 系统能力（日历 / 提醒事项 / 备忘录 / 快捷指令 / 剪贴板 / 打开应用）
        session.onInvoke = { [weak self] request in
            guard let self else { return SystemActionResponse(id: request.id, ok: false, output: "Lulu Bot 正在退出") }
            // 手机端请求在本机用 Rex 打开会话
            if request.action == SystemActionRequest.openInRexAction {
                guard let bot = self.bots.first(where: { $0.id == request.botId }) else {
                    return SystemActionResponse(id: request.id, ok: false, output: L("找不到这个 Bot", "Bot not found"))
                }
                guard let name = request.arguments[SystemActionRequest.subagentArgument] else {
                    self.openInRex(for: bot)
                    return SystemActionResponse(id: request.id, ok: true, output: "")
                }
                guard let subagent = self.session.mirror.subagents(for: bot).first(where: { $0.name == name }) else {
                    return SystemActionResponse(id: request.id, ok: false, output: L("子代理已结束", "Subagent has ended"))
                }
                self.openSubagentInRex(subagent)
                return SystemActionResponse(id: request.id, ok: true, output: "")
            }
            let response = await self.systemService.execute(request: request, preferences: self.clientPreferences)
            self.permissions.refresh()
            return response
        }
        session.start()
    }

    /// 连本机 server（连接远程 server 暂不开放）
    private static func makeClient() -> EngineClient {
        EngineClient()
    }

    /// 发出不需要结果的操作，失败时提示（与 iOS 共用 `EngineSession.perform`）
    func send(_ request: EngineRequest) { session.perform(request) }

    /// 同步 macOS 前后台活跃与聚焦会话状态给 server（由 `EngineSession` 自动去重与重连补报）
    func updatePresence(isActive: Bool, focusedConversationId: String?) {
        self.isAppActive = isActive
        if self.focusedConversationId != focusedConversationId {
            self.focusedConversationId = focusedConversationId
        }
        session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: isActive,
            focusedConversationId: focusedConversationId
        ))
    }

    /// 引擎事件写入镜像之后：Mac 端的派生缓存、选中项修正、通知与提示
    private func handle(_ event: EngineEvent, changed: Bool) {
        switch event {
        case .notify(let kind, let botId, let conversationId):
            guard let bot = bots.first(where: { $0.id == botId }) else { return }
            notifications.notify(kind, bot: bot, conversationId: conversationId)
            return
        case .clearNotifications(let botId):
            notifications.clearNotifications(for: botId)
            return
        case .toast:
            return
        case .serverSettings(let next) where !isRemote && !next.enableRemoteAccess:
            // 本机 server 的独立 Tailscale 节点一律开启（设置里不开放开关），只要登录就能被手机连
            var enabled = next
            enabled.enableRemoteAccess = true
            updateServerSettings(enabled)
            return
        default:
            break
        }
        guard changed else { return }
        conversationModels.apply(event)
        switch event {
        case .bots(let next):
            if selectedBotId == nil || !next.contains(where: { $0.id == selectedBotId }) {
                selectedBotId = next.first?.id
            }
            rebuildSkillCache()
        case .agents:
            refreshInstalledAgents()
        case .groups(let next):
            if let selectedGroupId, !next.contains(where: { $0.id == selectedGroupId }) {
                self.selectedGroupId = nil
            }
        case .sharedSkills:
            rebuildSkillCache()
        default:
            break
        }
    }

    /// 语言或字号变化时切换全局语言并让渲染缓存失效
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
            conversationModels.invalidateRendering(chatFontSize: next.chatFontSize)
        }
    }

    /// 打开 @ 菜单时在后台重新扫描该 Bot 的技能目录（新加的技能无需重启即可 @ 到）；无变化时不触发重绘
    func refreshSkills(for bot: Bot) {
        let store = store
        let agent = agent(for: bot)
        skillRefreshTasksByBot[bot.id]?.cancel()
        skillRefreshTasksByBot[bot.id] = Task { [weak self] in
            let skills = await Task.detached(priority: .utility) {
                store.discoverAvailableSkills(for: bot, agent: agent).filter { !MentionParser.hiddenInternalSkills.contains($0) }
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.cachedSkillsByBot[bot.id] != skills {
                self.cachedSkillsByBot[bot.id] = skills
            }
        }
    }

    private func rebuildSkillCache() {
        let store = store
        let snapshotBots = bots
        let snapshotAgents = agents
        skillRebuildTask?.cancel()
        skillRebuildTask = Task { [weak self] in
            let skillMap = await Task.detached(priority: .utility) {
                var result: [String: [String]] = [:]
                for bot in snapshotBots {
                    if Task.isCancelled { return result }
                    let agent = snapshotAgents.first { $0.id == bot.agentId }
                    result[bot.id] = store.discoverAvailableSkills(for: bot, agent: agent)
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


    /// 调整对话正文字号（主窗口与 Bot 独立窗口实时联动并持久化）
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

    /// 更新服务端设置：先改本地镜像，设置界面立即生效
    func updateServerSettings(_ settings: ServerSettings) {
        _ = mirror.apply(.serverSettings(settings))
        send(.updateServerSettings(settings))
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
            if let bot = await session.createBot(request) { selectBot(bot) }
        }
    }

    func selectBot(_ bot: Bot) {
        guard bot.id != selectedBotId || selectedGroupId != nil else { return }
        if selectedGroupId != nil { selectedGroupId = nil }
        if selectedBotId != bot.id { selectedBotId = bot.id }
        UserDefaults.standard.set(Self.localCompositeKey(bot.id), forKey: Self.selectedBotIdDefaultsKey)
        notifications.clearNotifications(for: bot.id)
        if statusBanner != nil { statusBanner = nil }
        panelFocusRevision += 1
    }

    /// 主窗口切到指定会话（Bot id 或群 id）
    func focusConversation(for botId: String) {
        if groups.contains(where: { $0.id == botId }) {
            if selectedGroupId != botId { selectedGroupId = botId }
            notifications.clearNotifications(for: botId)
            if statusBanner != nil { statusBanner = nil }
            return
        }
        if selectedGroupId != nil { selectedGroupId = nil }
        if selectedBotId != botId { selectedBotId = botId }
        UserDefaults.standard.set(Self.localCompositeKey(botId), forKey: Self.selectedBotIdDefaultsKey)
        notifications.clearNotifications(for: botId)
        if statusBanner != nil { statusBanner = nil }
    }

    // MARK: - 编码子代理与终端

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

    /// 主动刷新指定 Bot 的用量（仅 agy 会触发外部查询）
    func refreshBotUsage(botId: String) async {
        _ = try? await client.request(.refreshBotUsage(botId: botId))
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
