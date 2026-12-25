import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("跨服务器新建菜单")
struct ServerCreateMenuTests {
    private func bots(_ count: Int) -> [Bot] {
        (0..<count).map { Bot(id: "b\($0)", name: "B\($0)", agentId: "codex", workspacePath: "/tmp/b\($0)") }
    }

    private func server(
        id: String,
        title: String = "服务端",
        agents: [ExternalAgent] = [],
        botCount: Int = 0,
        isConnected: Bool = true,
        onSelectAgent: @escaping (ExternalAgent) -> Void = { _ in },
        onSelectNewGroup: @escaping () -> Void = {}
    ) -> ServerCreateMenuServer {
        ServerCreateMenuServer(
            id: id,
            title: title,
            agents: agents,
            bots: bots(botCount),
            isConnected: isConnected,
            onSelectAgent: onSelectAgent,
            onSelectNewGroup: onSelectNewGroup
        )
    }

    private func group(_ element: MenuElement) -> (title: String?, items: [MenuElement])? {
        guard case .group(let title, let items) = element.content else { return nil }
        return (title, items)
    }

    private func action(_ element: MenuElement) -> MenuAction? {
        guard case .action(let action) = element.content else { return nil }
        return action
    }

    @Test("多服模式下已连接服务器即使没有可用 Agent，只要 Bot 数达到建群下限也保留新建群聊入口")
    func multiServerKeepsGroupEntryWhenAgentsEmpty() {
        var createdGroup = false
        let onlyGroup = server(
            id: "a",
            title: "Mac mini",
            agents: [],
            botCount: BotGroup.minMembers,
            onSelectNewGroup: { createdGroup = true }
        )
        let withAgent = server(id: "b", title: "远程", agents: [.codex], botCount: 1)
        let disconnected = server(id: "c", title: "离线", agents: [.codex], botCount: BotGroup.minMembers, isConnected: false)

        let model = ServerCreateMenu.model(servers: [onlyGroup, withAgent, disconnected])
        #expect(model.elements.count == 2)

        let first = group(model.elements[0])
        #expect(first?.title == "Mac mini")
        #expect(first?.items.count == 1)
        let groupAction = first?.items.first.flatMap(action)
        #expect(groupAction?.title == L("新建群聊", "New Group"))
        groupAction?.handler()
        #expect(createdGroup)

        let second = group(model.elements[1])
        #expect(second?.title == "远程")
        #expect(second?.items.compactMap { action($0)?.title } == ["Codex"])
    }

    @Test("单服空态按调用方差异决定是否展示禁用提示项")
    func singleServerEmptyAgentHint() {
        let empty = server(id: "a", agents: [], botCount: 0)
        let withHint = ServerCreateMenu.model(servers: [empty], showsEmptyAgentHintInSingleServer: true)
        let hintAction = withHint.elements.first.flatMap(group)?.items.first.flatMap(action)
        #expect(hintAction?.isEnabled == false)
        #expect(hintAction?.title == L("未检测到可用 Agent", "No installed Agents found"))

        let withoutHint = ServerCreateMenu.model(servers: [empty], showsEmptyAgentHintInSingleServer: false)
        #expect(withoutHint.isEmpty)

        // 空 Agent 但有足够 Bot 时仍提供新建群聊
        let groupOnly = server(id: "a", agents: [], botCount: BotGroup.minMembers)
        let model = ServerCreateMenu.model(servers: [groupOnly], showsEmptyAgentHintInSingleServer: false)
        #expect(model.elements.compactMap { action($0)?.title } == [L("新建群聊", "New Group")])
    }

    @Test("canCreate 判断已连接且可新建 Agent 或可新建群聊")
    func canCreateRules() {
        #expect(ServerCreateMenu.canCreate(isConnected: true, agents: [.codex], bots: []))
        #expect(ServerCreateMenu.canCreate(isConnected: true, agents: [], bots: bots(BotGroup.minMembers)))
        #expect(!ServerCreateMenu.canCreate(isConnected: true, agents: [], bots: bots(BotGroup.minMembers - 1)))
        #expect(!ServerCreateMenu.canCreate(isConnected: false, agents: [.codex], bots: bots(BotGroup.minMembers)))

        let servers = [
            server(id: "a", botCount: BotGroup.minMembers, isConnected: false),
            server(id: "b", botCount: BotGroup.minMembers),
        ]
        #expect(ServerCreateMenu.canCreate(servers))
    }
}
