import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Testing

/// 测试用的会话模型替身：记录协议调用，不依赖 SwiftUI 设计层
@MainActor
private final class MockConversationModels: ServerConversationModels {
    let mirror: EngineMirror
    let remoteFiles: RemoteFiles
    var appliedEvents: [EngineEvent] = []
    var invalidatedFontSizes: [ChatFontSize] = []
    var earlierHistoryLoader: (@MainActor (String, String?, Int) async -> TaskHistoryPage?)?

    required init(mirror: EngineMirror, remoteFiles: RemoteFiles, chatFontSize: ChatFontSize, showsReplyActions: Bool) {
        self.mirror = mirror
        self.remoteFiles = remoteFiles
    }

    func apply(_ event: EngineEvent) {
        appliedEvents.append(event)
    }

    func invalidateRendering(chatFontSize: ChatFontSize) {
        invalidatedFontSizes.append(chatFontSize)
    }
}

@Suite("服务器标识与跨服会话引用")
struct ServerIdentifierAndConversationRefTests {
    @Test("normalize 去首尾空白、转小写并去掉尾部点")
    func normalizeTrimsLowercasesAndDropsTrailingDots() {
        #expect(ServerIdentifier.normalize("  Mac-LuluBot.TS.net.  ") == "mac-lulubot.ts.net")
        #expect(ServerIdentifier.normalize("LOCAL.") == "local")
        #expect(ServerIdentifier.normalize("mac.tail.ts.net...") == "mac.tail.ts.net")
        #expect(ServerIdentifier.normalize("   ") == "")
    }

    @Test("displayName 本机返回本地化名称，远程取 host 第一段，空时回退原地址")
    func displayNameRules() {
        #expect(ServerIdentifier.displayName(for: "local") == L("本机", "Local"))
        #expect(ServerIdentifier.displayName(for: " Local. ") == L("本机", "Local"))
        #expect(ServerIdentifier.displayName(for: "mac-lulubot.tail1234.ts.net") == "mac-lulubot")
        #expect(ServerIdentifier.displayName(for: "https://my-mac.tail1234.ts.net:8443/v1") == "my-mac")
        #expect(ServerIdentifier.displayName(for: "studio:7788") == "studio")
        #expect(ServerIdentifier.displayName(for: "100.64.0.2:7788") == "100.64.0.2")
        #expect(ServerIdentifier.displayName(for: "127.0.0.1") == "127.0.0.1")
        #expect(ServerIdentifier.displayName(for: "host-only") == "host-only")
        #expect(ServerIdentifier.displayName(for: "") == "")
    }

    @Test("ServerIcon 按系统与地址推断默认图标")
    func serverIconDefaultInference() {
        #expect(ServerIcon.defaultIcon(for: "macOS", address: "macbook-air.tail.ts.net") == .laptop)
        #expect(ServerIcon.defaultIcon(for: "macOS", address: "my-mac-mini.tail.ts.net") == .macMini)
        #expect(ServerIcon.defaultIcon(for: "macOS", address: "office-studio.tail.ts.net") == .macStudio)
        #expect(ServerIcon.defaultIcon(for: "macOS", address: "imac-home.tail.ts.net") == .desktop)
        // Linux 与未匹配地址统一回退为云端图标
        #expect(ServerIcon.defaultIcon(for: "linux", address: "relay-1.tail.ts.net") == .cloud)
        #expect(ServerIcon.defaultIcon(for: "linux", address: "vps-1.tail.ts.net") == .cloud)
        #expect(ServerIcon.defaultIcon(for: nil, address: "unknown-host.tail.ts.net") == .cloud)
        #expect(ServerIcon.defaultIcon(for: nil, address: ServerIdentifier.local) == .laptop)
    }

    @Test("ConversationRef 规范化 serverId、编解码与哈希一致，复合 key 可往返")
    func conversationRefCodableHashAndCompositeKey() throws {
        let ref = ConversationRef(serverId: " Mac-LuluBot.TS.net. ", conversationId: "bot-1")
        #expect(ref.serverId == "mac-lulubot.ts.net")
        #expect(ref.conversationId == "bot-1")

        let data = try JSONEncoder().encode(ref)
        let decoded = try JSONDecoder().decode(ConversationRef.self, from: data)
        #expect(decoded == ref)

        // 手写旧格式（serverId 未规范化）解码后也统一规范化
        let raw = #"{"serverId":"MAC.TS.NET.","conversationId":"bot-2"}"#
        let normalized = try JSONDecoder().decode(ConversationRef.self, from: Data(raw.utf8))
        #expect(normalized == ConversationRef(serverId: "mac.ts.net", conversationId: "bot-2"))

        let keyRef = try #require(ConversationRef(rawValue: ref.rawValue))
        #expect(keyRef == ref)
        #expect(ref.compositeKey == ref.rawValue)
        #expect(ConversationRef(rawValue: "missing-separator") == nil)
        #expect(ConversationRef(rawValue: "server|") == nil)
        #expect(ConversationRef(rawValue: "|bot-1") == nil)
        #expect(ConversationRef(rawValue: "   |bot-1") == nil)

        let same = ConversationRef(serverId: "mac-lulubot.ts.net", conversationId: "bot-1")
        let other = ConversationRef(serverId: "mac-lulubot.ts.net", conversationId: "bot-2")
        #expect(Set([ref, same, other]).count == 2)
    }
}

@MainActor
@Suite("多服务器连接池")
struct ServerConnectionPoolTests {
    private func makePool() -> ServerConnectionPool<MockConversationModels> {
        ServerConnectionPool<MockConversationModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
    }

    @Test("ServerConnection 规范化标识并在构造时自动绑定 earlierHistoryLoader")
    func connectionBindsEarlierHistoryLoader() throws {
        let endpoint = try #require(ServerConnection<MockConversationModels>.endpoint(for: "LOCALHOST:7788"))
        let connection = ServerConnection<MockConversationModels>(
            address: " LocalHost:7788 ",
            endpoint: endpoint,
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        defer { connection.stop() }
        #expect(connection.id == "localhost:7788")
        #expect(connection.address == "LocalHost:7788")
        #expect(connection.displayName == "localhost")
        #expect(connection.endpoint == endpoint)
        #expect(connection.conversationModels.earlierHistoryLoader != nil)
    }

    @Test("sync 增量同步：去重、保持顺序、未变动连接复用，移除连接不再保留")
    func syncIncrementalReuseOrderAndDedupe() throws {
        let pool = makePool()
        defer { pool.stopAll() }

        pool.sync(addresses: ["LOCALHOST:1", " localhost:2 ", "localhost:1"])
        #expect(pool.connections.map(\.id) == ["localhost:1", "localhost:2"])
        let first = try #require(pool.connection(for: "localhost:1"))
        let second = try #require(pool.connection(for: "localhost:2"))

        // 调换顺序并去掉一台：保留第二台原连接对象，第一台停用移除
        pool.sync(addresses: ["localhost:2"])
        #expect(pool.connections.map(\.id) == ["localhost:2"])
        #expect(pool.connections.first === second)
        #expect(pool.connection(for: "localhost:1") == nil)
        #expect(pool.connection(for: first.id) == nil)

        // 新增一台在末尾，已有连接继续复用
        let added = try #require(pool.add(address: "localhost:3"))
        #expect(pool.connections.map(\.id) == ["localhost:2", "localhost:3"])
        #expect(pool.connections.first === second)
        #expect(pool.connections.last === added)

        // 重复 add 返回已有连接，不追加
        #expect(pool.add(address: " LOCALHOST:3 ") === added)
        #expect(pool.connections.count == 2)

        // 重新同步回两台新顺序：顺序按输入，已存在连接复用
        pool.sync(addresses: ["localhost:3", "localhost:2"])
        #expect(pool.connections.map(\.id) == ["localhost:3", "localhost:2"])
        #expect(pool.connections.first === added)
        #expect(pool.connections.last === second)
    }

    @Test("remove 与 conversation lookup 按规范化的 serverId 精确查找")
    func removeAndLookupByRef() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        pool.sync(addresses: ["localhost:1", "localhost:2"])
        let first = try #require(pool.connection(for: "LocalHost:1"))
        let refFirst = ConversationRef(serverId: "LOCALHOST:1", conversationId: "bot-a")
        let refMissing = ConversationRef(serverId: "localhost:9", conversationId: "bot-a")
        #expect(pool.connection(for: refFirst) === first)
        #expect(pool.connection(for: refMissing) == nil)
        #expect(pool.connection(for: "  ") == nil)

        let removed = try #require(pool.remove(serverId: "LOCALHOST:1"))
        #expect(removed === first)
        #expect(pool.connections.map(\.id) == ["localhost:2"])
        #expect(pool.remove(serverId: "localhost:1") == nil)
    }

    @Test("totalUnreadCount 汇总全部连接未读数")
    func totalUnreadCountSumsConnections() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        pool.sync(addresses: ["localhost:1", "localhost:2"])
        let first = try #require(pool.connection(for: "localhost:1"))
        let second = try #require(pool.connection(for: "localhost:2"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        func applyFixture(to connection: ServerConnection<MockConversationModels>, botId: String, count: Int) {
            let bot = Bot(id: botId, name: botId, agentId: "codex", workspacePath: "/tmp/\(botId)")
            let mirror = connection.session.mirror
            mirror.apply(.bots([bot]))
            let tasks = (1...count).map { index in
                let date = base.addingTimeInterval(Double(index))
                return DispatchTask(
                    id: "\(botId)-t\(index)",
                    botId: botId,
                    botName: botId,
                    prompt: "q\(index)", threadId: botId,
                    createdAt: date,
                    completedAt: date,
                    status: .completed,
                    reply: TaskReply(text: "a\(index)", createdAt: date)
                )
            }
            mirror.apply(.tasks(Array(tasks.reversed())))
            mirror.apply(.readCursors([botId: base]))
        }

        applyFixture(to: first, botId: "bot-1", count: 2)
        applyFixture(to: second, botId: "bot-2", count: 1)
        #expect(first.totalUnreadCount == 2)
        #expect(second.totalUnreadCount == 1)
        #expect(pool.totalUnreadCount == 3)
    }

    @Test("多连接 RemoteFiles 与主目录完全隔离，互不覆盖")
    func multiConnectionsIsolateRemoteFilesHomeAndLanguage() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        pool.sync(addresses: ["localhost:1", "localhost:2"])
        let first = try #require(pool.connection(for: "localhost:1"))
        let second = try #require(pool.connection(for: "localhost:2"))

        // 每条连接拥有独立 RemoteFiles 实例，不共用全局单例
        #expect(first.session.remoteFiles !== second.session.remoteFiles)
        #expect(first.session.remoteFiles !== RemoteFiles())
        #expect(first.conversationModels.remoteFiles === first.session.remoteFiles)
        #expect(second.conversationModels.remoteFiles === second.session.remoteFiles)

        // 主目录按连接实例隔离
        first.session.remoteFiles.homeDirectory = "/Users/mac-a"
        second.session.remoteFiles.homeDirectory = "/root"
        #expect(first.session.remoteFiles.homeDirectory == "/Users/mac-a")
        #expect(second.session.remoteFiles.homeDirectory == "/root")

        // 移除第二台连接后，第一台连接的远程文件模式与 client 保持完好
        pool.remove(serverId: "localhost:2")
        #expect(first.session.remoteFiles.isRemote == true)
        #expect(first.session.remoteFiles.fileExists("/remote/only/file.png") == true)

        // 同步新增连接时已有连接继续复用，界面语言由本地偏好决定而非服务端
        pool.sync(addresses: ["localhost:1", "localhost:3"])
        let third = try #require(pool.connection(for: "localhost:3"))
        #expect(pool.connection(for: "localhost:1") === first)
        #expect(third.session.mirror.serverSettings == ServerSettings())
    }

    @Test("跨服会话排序：置顶优先，组内按最近更新时间倒序，togglePin 返回 setConversationPinned")
    func crossServerSortAndTogglePin() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        struct Stub {
            let id: String
            let pinned: Bool
            let date: Date?
        }
        let items = [
            Stub(id: "s1-old", pinned: false, date: base.addingTimeInterval(10)),
            Stub(id: "s2-new", pinned: false, date: base.addingTimeInterval(30)),
            Stub(id: "s2-pin-old", pinned: true, date: base.addingTimeInterval(5)),
            Stub(id: "s1-none", pinned: false, date: nil),
            Stub(id: "s1-pin-new", pinned: true, date: base.addingTimeInterval(20)),
        ]
        let sorted = EngineMirror.sortConversations(items, isPinned: \.pinned, lastActivity: \.date)
        #expect(sorted.map(\.id) == ["s1-pin-new", "s2-pin-old", "s2-new", "s1-old", "s1-none"])

        let mirror = EngineMirror()
        let botA = Bot(id: "bot-a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let botB = Bot(id: "bot-b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        mirror.apply(.bots([botA, botB]))
        let req = try #require(mirror.togglePin("bot-b"))
        #expect(mirror.isPinned("bot-b") == true)
        #expect(mirror.isPinned("bot-a") == false)
        if case .setConversationPinned(let id, let pinned) = req {
            #expect(id == "bot-b")
            #expect(pinned == true)
        } else {
            Issue.record("预期返回 setConversationPinned 请求")
        }
        #expect(mirror.setPinned("bot-b", pinned: true) == nil)
    }

    @Test("跨服会话列表：本机与远程服务器混排，置顶优先，同组内按最近更新时间倒序")
    func poolSortedConversationsAcrossServers() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        pool.sync(addresses: [ServerIdentifier.local, "localhost:2"])
        let local = try #require(pool.connection(for: ServerIdentifier.local))
        let remote = try #require(pool.connection(for: "localhost:2"))
        #expect(local.endpoint == .unix(path: EngineProtocol.socketURL().path))
        #expect(remote.endpoint == .webSocket(host: "localhost", port: 2))

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let localNew = Bot(id: "local-new", name: "Local New", agentId: "codex", workspacePath: "/tmp/ln")
        let localPinned = Bot(id: "local-pin", name: "Local Pin", agentId: "codex", workspacePath: "/tmp/lp", isPinned: true)
        let remoteNew = Bot(id: "remote-new", name: "Remote New", agentId: "codex", workspacePath: "/tmp/rn")
        let remoteOld = Bot(id: "remote-old", name: "Remote Old", agentId: "codex", workspacePath: "/tmp/ro")
        local.session.mirror.apply(.bots([localNew, localPinned]))
        remote.session.mirror.apply(.bots([remoteNew, remoteOld]))
        local.session.mirror.apply(.tasks([
            DispatchTask(id: "ln", botId: localNew.id, botName: localNew.name, prompt: "q", threadId: localNew.id,  createdAt: base, completedAt: base, status: .completed, reply: TaskReply(text: "a", createdAt: base.addingTimeInterval(20)))
        ]))
        remote.session.mirror.apply(.tasks([
            DispatchTask(id: "rn", botId: remoteNew.id, botName: remoteNew.name, prompt: "q", threadId: remoteNew.id,  createdAt: base, completedAt: base, status: .completed, reply: TaskReply(text: "a", createdAt: base.addingTimeInterval(40))),
            DispatchTask(id: "ro", botId: remoteOld.id, botName: remoteOld.name, prompt: "q", threadId: remoteOld.id,  createdAt: base, completedAt: base, status: .completed, reply: TaskReply(text: "a", createdAt: base.addingTimeInterval(10)))
        ]))

        let sorted = pool.sortedConversations()
        #expect(sorted.map(\.ref) == [
            ConversationRef(serverId: ServerIdentifier.local, conversationId: localPinned.id),
            ConversationRef(serverId: "localhost:2", conversationId: remoteNew.id),
            ConversationRef(serverId: ServerIdentifier.local, conversationId: localNew.id),
            ConversationRef(serverId: "localhost:2", conversationId: remoteOld.id)
        ])
    }

    @Test("对话列表支持按名称、创建时间排序（置顶仍在前）与未读筛选")
    func poolSortedConversationsByOrderAndFilter() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        pool.sync(addresses: [ServerIdentifier.local])
        let local = try #require(pool.connection(for: ServerIdentifier.local))
        let mirror = local.session.mirror
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let bots = [
            Bot(id: "b1", name: "Charlie", agentId: "codex", workspacePath: "/tmp/1", createdAt: base.addingTimeInterval(10)),
            Bot(id: "b2", name: "Alpha", agentId: "codex", workspacePath: "/tmp/2", createdAt: base.addingTimeInterval(30)),
            Bot(id: "b3", name: "Bravo", agentId: "codex", workspacePath: "/tmp/3", createdAt: base.addingTimeInterval(20), isPinned: true),
        ]
        mirror.apply(.bots(bots))

        #expect(pool.sortedConversations(order: .name).map(\.target.id) == ["b3", "b2", "b1"])
        #expect(pool.sortedConversations(order: .createdAt).map(\.target.id) == ["b3", "b2", "b1"])
        #expect(pool.sortedConversations(filter: .unread).isEmpty)
        #expect(pool.sortedConversations(filter: .all).count == 3)
    }

    @Test("服务器配置持久化在 LuluBotServerProfiles 并可往返读取")
    func serverProfileStoreRoundTrip() throws {
        let suite = "lulubot-profile-store-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let store = ServerProfileStore(suiteName: suite)
        #expect(store.load().isEmpty)

        let profiles = [
            ServerProfile(id: "mac-mini.tail.ts.net:7788", address: "mac-mini.tail.ts.net:7788", icon: .macMini, displayName: "书房 Mac mini"),
            ServerProfile(id: "vps.example.com:7788", address: "vps.example.com:7788", icon: .server)
        ]
        store.save(profiles)
        #expect(defaults.data(forKey: ServerProfileStore.defaultsKey) != nil)
        #expect(store.load() == profiles)
        defaults.removePersistentDomain(forName: suite)
    }
}
