import LuluBotClient
import LuluBotCore

/// 单台服务器在新建菜单中的配置（各端按自身能力组装后交给共享构造器）
@MainActor
public struct ServerCreateMenuServer: Identifiable {
    /// 规范化 serverId
    public let id: String
    /// 菜单分组标题（服务器展示名）
    public let title: String
    /// 该服务器可新建的 Agent 列表
    public let agents: [ExternalAgent]
    /// 该服务器现有 Bot（用于判断是否可新建群聊）
    public let bots: [Bot]
    /// 是否已连接（未连接的服务器不出现在多服分组菜单中）
    public let isConnected: Bool
    /// 选择某个 Agent 新建 Bot
    public let onSelectAgent: (ExternalAgent) -> Void
    /// 选择新建群聊
    public let onSelectNewGroup: () -> Void

    public init(
        id: String,
        title: String,
        agents: [ExternalAgent],
        bots: [Bot],
        isConnected: Bool,
        onSelectAgent: @escaping (ExternalAgent) -> Void,
        onSelectNewGroup: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.agents = agents
        self.bots = bots
        self.isConnected = isConnected
        self.onSelectAgent = onSelectAgent
        self.onSelectNewGroup = onSelectNewGroup
    }
}

/// 跨服务器新建菜单构造（Mac 侧栏与 iOS 会话列表共用）
@MainActor
public enum ServerCreateMenu {
    /// 是否存在任一可新建入口的已连接服务器（可新建 Agent 或可新建群聊）
    public static func canCreate(_ servers: [ServerCreateMenuServer]) -> Bool {
        servers.contains { canCreate(isConnected: $0.isConnected, agents: $0.agents, bots: $0.bots) }
    }

    /// 某台服务器是否可新建：已连接且存在可用 Agent 或 Bot 数量达到建群下限
    public static func canCreate(isConnected: Bool, agents: [ExternalAgent], bots: [Bot]) -> Bool {
        isConnected && (!agents.isEmpty || canCreateGroup(bots: bots))
    }

    /// 生成新建菜单：单服直接列出 Agent 与新建群聊；多服按服务器分组
    /// - Parameters:
    ///   - servers: 各服务器的菜单配置
    ///   - showsEmptyAgentHintInSingleServer: 单服没有可用 Agent 时是否展示禁用的提示项（Mac）
    public static func model(
        servers: [ServerCreateMenuServer],
        showsEmptyAgentHintInSingleServer: Bool = false
    ) -> MenuModel {
        if servers.count <= 1, let server = servers.first {
            return singleServerModel(server, showsEmptyAgentHint: showsEmptyAgentHintInSingleServer)
        }
        var groups: [MenuElement] = []
        for server in servers where canCreate(isConnected: server.isConnected, agents: server.agents, bots: server.bots) {
            var items = agentItems(server)
            if canCreateGroup(bots: server.bots) {
                items.append(newGroupAction(server))
            }
            groups.append(.group(title: server.title, items))
        }
        return MenuModel(elements: groups)
    }

    private static func canCreateGroup(bots: [Bot]) -> Bool {
        bots.count >= BotGroup.minMembers
    }

    private static func agentItems(_ server: ServerCreateMenuServer) -> [MenuElement] {
        server.agents.map { agent in
            .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                server.onSelectAgent(agent)
            }
        }
    }

    private static func newGroupAction(_ server: ServerCreateMenuServer) -> MenuElement {
        .action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
            server.onSelectNewGroup()
        }
    }

    private static func singleServerModel(_ server: ServerCreateMenuServer, showsEmptyAgentHint: Bool) -> MenuModel {
        var elements: [MenuElement] = []
        var agentElements = agentItems(server)
        if agentElements.isEmpty && showsEmptyAgentHint {
            agentElements.append(.action(title: L("未检测到可用 Agent", "No installed Agents found"), isEnabled: false) {})
        }
        if !agentElements.isEmpty {
            elements.append(.group(title: L("新建 Bot", "New Bot"), agentElements))
        }
        if canCreateGroup(bots: server.bots) {
            if !elements.isEmpty { elements.append(.separator) }
            elements.append(newGroupAction(server))
        }
        return MenuModel(title: L("新建 Bot", "New Bot"), elements: elements)
    }
}
