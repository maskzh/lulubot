import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit

// MARK: - 多服务器注册表、连接池与跨服会话路由

extension AppState {
    /// 当前全部服务器连接（本机在前，其后按添加顺序）
    var sortedConnections: [MacConnection] { pool.connections }

    /// 跨服会话列表（置顶优先 + 最近更新时间倒序，与 iOS 共用同一套排序）
    var sortedConversationItems: [ServerConversationItem<ConversationModels>] {
        pool.sortedConversations()
    }

    /// 是否存在多台服务器（侧栏多服标识与新建菜单分组用）
    var isMultiServer: Bool { pool.connections.count > 1 }

    /// 划词浮条目标配置（按配置顺序，包含全部可用 Bot / 群聊的开关状态）
    var selectionPopupTargets: [ResolvedSelectionPopupTarget] {
        clientPreferences.resolvedSelectionPopupTargets(available: sortedConversationItems.map(\.ref))
    }

    /// 划词浮条实际显示的会话（按配置顺序且仅保留启用项）
    var selectionPopupItems: [ServerConversationItem<ConversationModels>] {
        let itemsByRef = Dictionary(uniqueKeysWithValues: sortedConversationItems.map { ($0.ref, $0) })
        return selectionPopupTargets.compactMap { target in
            guard target.isEnabled else { return nil }
            return itemsByRef[target.ref]
        }
    }

    /// 切换划词浮条中某个 Bot / 群聊的显示开关
    func setSelectionPopupTarget(_ ref: ConversationRef, enabled: Bool) {
        let available = sortedConversationItems.map(\.ref)
        var updated = clientPreferences
        updated.setSelectionPopupTarget(ref, enabled: enabled, available: available)
        updateClientPreferences(updated)
    }

    /// 拖动调整划词浮条中目标的显示顺序
    func moveSelectionPopupTarget(_ source: ConversationRef, to destination: ConversationRef) {
        let available = sortedConversationItems.map(\.ref)
        var updated = clientPreferences
        updated.moveSelectionPopupTarget(source, to: destination, available: available)
        updateClientPreferences(updated)
    }

    /// 当前有效的选中会话引用（存盘值失效时回退到排序后的第一项）
    var selectedConversationRef: ConversationRef? {
        if let selected = selectedConversation, isConversationAvailable(selected) { return selected }
        return sortedConversationItems.first?.ref
    }

    /// 当前选中的跨服会话条目
    var selectedConversationItem: ServerConversationItem<ConversationModels>? {
        guard let ref = selectedConversationRef,
              let connection = pool.connection(for: ref),
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        return ServerConversationItem(ref: ref, connection: connection, target: target)
    }

    /// 当前选中的对话对象
    var selectedTarget: ChatTarget? { selectedConversationItem?.target }

    /// 按跨服引用取连接
    func connection(for ref: ConversationRef?) -> MacConnection? {
        guard let ref else { return nil }
        return pool.connection(for: ref)
    }

    /// 会话引用在对应连接上是否仍然存在
    func isConversationAvailable(_ ref: ConversationRef) -> Bool {
        guard let connection = pool.connection(for: ref) else { return false }
        return connection.session.mirror.target(for: ref.conversationId) != nil
    }

    /// 选中项失效（会话被删除 / 服务器被移除）时顺延到第一项
    func ensureValidSelection() {
        if let selected = selectedConversation, isConversationAvailable(selected) { return }
        guard let first = sortedConversationItems.first else { return }
        selectedConversation = first.ref
        UserDefaults.standard.set(first.ref.compositeKey, forKey: AppState.selectedConversationDefaultsKey)
    }

    /// @ 菜单目录（与 iOS 共用 `EngineMirror.mentionCatalog`）；仅本机服务器附带本机扫描到的 Bot 专属技能
    func buildMentionCatalog(for target: ChatTarget?, connection: MacConnection) -> [MentionItem] {
        let key = target.map { ConversationRef(serverId: connection.id, conversationId: $0.id).compositeKey }
        let botSkills = key.flatMap { cachedSkillsByBot[$0] }
        return connection.session.mirror.mentionCatalog(for: target, botSkills: botSkills, preferences: clientPreferences)
    }

    /// 按 Bot 构造 @ 菜单目录
    func buildMentionCatalog(for bot: Bot?, connection: MacConnection) -> [MentionItem] {
        buildMentionCatalog(for: bot.map(ChatTarget.bot), connection: connection)
    }

    // MARK: 服务器展示信息

    /// 某台服务器的展示名称：本机或自定义名称优先，否则按地址推断
    func serverTitle(for serverId: String) -> String {
        if serverId == ServerIdentifier.local { return L("本机", "Local") }
        if let profile = remoteProfiles.first(where: { $0.id == serverId }),
           let custom = profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        if let connection = pool.connection(for: serverId) {
            return connection.displayName
        }
        return ServerIdentifier.displayName(for: serverId)
    }

    /// 某台服务器的展示图标
    func serverIcon(for serverId: String) -> ServerIcon {
        if serverId == ServerIdentifier.local { return .laptop }
        if let profile = remoteProfiles.first(where: { $0.id == serverId }) { return profile.icon }
        return ServerIcon.defaultIcon(for: nil, address: serverId)
    }

    // MARK: 远程服务器管理

    /// 探测 tailnet 上在线且后台服务可达的其他设备（与 iOS 内置节点探测逻辑一致）
    func discoverTailnetServers() async {
        guard case .running(let info) = tailnetStatus, !isDiscoveringTailnetServers else { return }
        isDiscoveringTailnetServers = true
        defer { isDiscoveringTailnetServers = false }
        if case .tailnetPeers(let latest)? = try? await localConnection.session.request(.tailnetPeers) {
            tailnetPeers = latest
        } else {
            tailnetPeers = []
        }
        let ownDNSName = ServerIdentifier.normalize(info.dnsName)
        let candidates = tailnetPeers.filter {
            $0.online && ServerIdentifier.normalize($0.dnsName) != ownDNSName
        }
        let endpoints = candidates.map {
            EngineEndpoint.secureWebSocket(host: $0.dnsName, port: EngineEndpoint.secureDefaultPort)
        }
        let reachable = await ServerProbe.reachable(endpoints, timeout: TailnetDefaults.probeTimeout)
        discoveredTailnetServers = candidates.filter { peer in
            reachable.contains(.secureWebSocket(host: peer.dnsName, port: EngineEndpoint.secureDefaultPort))
        }
        hasDiscoveredTailnetServers = true
    }

    /// 校验待添加的远程服务器地址，返回错误提示（合法时为 nil）
    func validationError(forNewServer address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return L("请输入服务端地址", "Enter a server address") }
        let id = ServerIdentifier.normalize(trimmed)
        if id == ServerIdentifier.local { return L("本机服务端已默认连接", "The local server is always connected") }
        if ServerConnection<ConversationModels>.endpoint(for: trimmed) == nil {
            return L(
                "地址格式不正确，请填写 主机:端口 或 ws(s)://地址",
                "Invalid address; use host:port or ws(s)://address"
            )
        }
        if remoteProfiles.contains(where: { $0.id == id }) {
            return L("该服务端已添加", "This server has already been added")
        }
        return nil
    }

    /// 添加一台远程服务器并立即建立连接
    @discardableResult
    func addRemoteServer(address: String, displayName: String? = nil, icon: ServerIcon? = nil) -> Bool {
        guard validationError(forNewServer: address) == nil else { return false }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = ServerIdentifier.normalize(trimmed)
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ServerProfile(
            id: id,
            address: trimmed,
            icon: icon ?? ServerIcon.defaultIcon(for: nil, address: trimmed),
            displayName: (name?.isEmpty ?? true) ? nil : name
        )
        applyRemoteProfiles(remoteProfiles + [profile])
        return true
    }

    /// 更新远程服务器的名称或图标（保持连接不变）
    func updateRemoteServer(_ profile: ServerProfile) {
        guard let index = remoteProfiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var normalized = profile
        normalized.id = ServerIdentifier.normalize(profile.id)
        normalized.displayName = (profile.displayName?.isEmpty ?? true) ? nil : profile.displayName
        let addressChanged = remoteProfiles[index].address != normalized.address
        var next = remoteProfiles
        next[index] = normalized
        if addressChanged {
            applyRemoteProfiles(next)
        } else {
            remoteProfiles = next
            profileStore.save(next)
        }
    }

    /// 移除一台远程服务器并级联清理其缓存与远程文件目录
    func removeRemoteServer(serverId: String) {
        let id = ServerIdentifier.normalize(serverId)
        guard id != ServerIdentifier.local else { return }
        applyRemoteProfiles(remoteProfiles.filter { $0.id != id })
    }

    /// 规范化并去重配置列表：过滤本机标识、空白、无效地址与重复项，保持输入顺序
    static func normalizedProfiles(_ raw: [ServerProfile]) -> [ServerProfile] {
        var result: [ServerProfile] = []
        var seen: Set<String> = []
        for item in raw {
            let trimmed = item.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, ServerConnection<ConversationModels>.endpoint(for: trimmed) != nil else { continue }
            let id = ServerIdentifier.normalize(trimmed)
            guard !id.isEmpty, id != ServerIdentifier.local, seen.insert(id).inserted else { continue }
            var profile = item
            profile.id = id
            profile.address = trimmed
            let name = profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.displayName = (name?.isEmpty ?? true) ? nil : name
            result.append(profile)
        }
        return result
    }

    /// 保存配置并增量同步连接池；移除的连接级联清理缓存与远程文件目录
    private func applyRemoteProfiles(_ next: [ServerProfile]) {
        let cleaned = Self.normalizedProfiles(next)
        let previousConnections = pool.connections
        remoteProfiles = cleaned
        profileStore.save(cleaned)
        let addresses = [ServerIdentifier.local] + cleaned.map(\.address)
        pool.sync(addresses: addresses)
        let activeIds = Set(pool.connections.map(\.id))
        for removed in previousConnections where !activeIds.contains(removed.id) {
            SnapshotCache.standard.remove(for: removed.endpoint)
            DraftStore.standard.remove(for: removed.endpoint)
            RemoteFiles.clearCache(for: removed.endpoint)
        }
        for connection in pool.connections {
            configureConnection(connection)
        }
        if let selected = selectedConversation, !activeIds.contains(selected.serverId) {
            selectedConversation = nil
            ensureValidSelection()
        }
        if let focused = focusedConversation, !activeIds.contains(focused.serverId) {
            focusedConversation = nil
        }
        syncPresenceForAll()
    }

    // MARK: 存在感与退出

    /// 同步全部已连接服务器的客户端存在感状态（按连接精确上报，用于 Bark 抑制）
    func syncPresenceForAll() {
        for connection in pool.connections {
            syncPresence(for: connection)
        }
    }

    /// 同步单台服务器的客户端存在感状态
    func syncPresence(for connection: MacConnection) {
        let focusedId = focusedConversation?.serverId == connection.id ? focusedConversation?.conversationId : nil
        connection.session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: isAppActive,
            focusedConversationId: focusedId
        ))
    }

    /// 指定跨服会话的未读数
    func unreadCount(for ref: ConversationRef) -> Int {
        connection(for: ref)?.session.mirror.unreadCount(for: ref.conversationId) ?? 0
    }

    /// 将指定跨服会话标为已读（乐观更新并同步 server）
    func markRead(_ ref: ConversationRef, at date: Date? = nil) {
        connection(for: ref)?.session.markRead(conversationId: ref.conversationId, at: date)
    }

    /// 当前是否正前台聚焦该会话
    func isConversationFocused(_ ref: ConversationRef) -> Bool {
        isAppActive && focusedConversation == ref
    }

    /// 彻底退出：停掉全部远程连接并请本机 server 关闭
    func shutdownForQuit() async {
        for connection in pool.connections where connection.id != ServerIdentifier.local {
            connection.stop()
        }
        await localConnection.session.client.shutdownServer()
    }
}
