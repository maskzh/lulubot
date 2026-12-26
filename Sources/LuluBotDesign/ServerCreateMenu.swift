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
    /// 是否已连接（未连接的服务器不出现在多服分组菜单中）
    public let isConnected: Bool
    /// 选择某个 Agent 新建 Bot
    public let onSelectAgent: (ExternalAgent) -> Void
    /// 在该服务器新建项目（nil 表示不提供新建项目入口）
    public let onCreateProject: (() -> Void)?

    public init(
        id: String,
        title: String,
        agents: [ExternalAgent],
        isConnected: Bool,
        onSelectAgent: @escaping (ExternalAgent) -> Void,
        onCreateProject: (() -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.agents = agents
        self.isConnected = isConnected
        self.onSelectAgent = onSelectAgent
        self.onCreateProject = onCreateProject
    }
}

/// 跨服务器新建菜单构造（Mac 侧栏与 iOS 会话列表共用）
@MainActor
public enum ServerCreateMenu {
    /// 是否存在任一可新建入口（Bot 或项目）的已连接服务器
    public static func canCreate(_ servers: [ServerCreateMenuServer]) -> Bool {
        servers.contains { server in
            server.isConnected && (!server.agents.isEmpty || server.onCreateProject != nil)
        }
    }

    /// 某台服务器是否可新建：已连接且存在可用 Agent
    public static func canCreate(isConnected: Bool, agents: [ExternalAgent]) -> Bool {
        isConnected && !agents.isEmpty
    }

    /// 生成新建菜单：单服直接列出 Agent；多服按服务器分组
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
        for server in servers where server.isConnected && (!server.agents.isEmpty || server.onCreateProject != nil) {
            var items = projectItem(server)
            if server.onCreateProject == nil && server.agents.isEmpty { continue }
            if !items.isEmpty && !server.agents.isEmpty { items.append(.separator) }
            items.append(contentsOf: agentItems(server))
            groups.append(.group(title: server.title, items))
        }
        return MenuModel(elements: groups)
    }

    private static func projectItem(_ server: ServerCreateMenuServer) -> [MenuElement] {
        guard let onCreateProject = server.onCreateProject else { return [] }
        return [.action(title: L("新建项目", "New Project"), icon: .systemImage("folder.badge.plus"), handler: { onCreateProject() })]
    }

    private static func agentItems(_ server: ServerCreateMenuServer) -> [MenuElement] {
        server.agents.map { agent in
            .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                server.onSelectAgent(agent)
            }
        }
    }

    private static func singleServerModel(_ server: ServerCreateMenuServer, showsEmptyAgentHint: Bool) -> MenuModel {
        var elements: [MenuElement] = server.isConnected ? projectItem(server) : []
        var agentElements = server.agents.isEmpty && server.onCreateProject != nil ? [] : agentItems(server)
        if agentElements.isEmpty && showsEmptyAgentHint && server.onCreateProject == nil {
            agentElements.append(.action(title: L("未检测到可用 Agent", "No installed Agents found"), isEnabled: false) {})
        }
        if !agentElements.isEmpty {
            if !elements.isEmpty && !server.agents.isEmpty { elements.append(.separator) }
            elements.append(.group(title: L("新建 Bot", "New Bot"), agentElements))
        }
        return MenuModel(title: L("新建", "New"), elements: elements)
    }
}
