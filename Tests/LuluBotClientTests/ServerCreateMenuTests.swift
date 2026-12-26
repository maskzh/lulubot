import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("跨服务器新建菜单")
struct ServerCreateMenuTests {
    private func server(
        id: String,
        title: String = "服务端",
        agents: [ExternalAgent] = [],
        isConnected: Bool = true,
        onSelectAgent: @escaping (ExternalAgent) -> Void = { _ in }
    ) -> ServerCreateMenuServer {
        ServerCreateMenuServer(
            id: id,
            title: title,
            agents: agents,
            isConnected: isConnected,
            onSelectAgent: onSelectAgent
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

    @Test("多服模式下只列出已连接且有可用 Agent 的服务器")
    func multiServerListsConnectedWithAgents() {
        var createdAgent: ExternalAgent?
        let mac = server(id: "a", title: "Mac mini", agents: [.claudeCode], onSelectAgent: { createdAgent = $0 })
        let remote = server(id: "b", title: "远程", agents: [.codex])
        let noAgent = server(id: "c", title: "空", agents: [])
        let disconnected = server(id: "d", title: "离线", agents: [.codex], isConnected: false)

        let model = ServerCreateMenu.model(servers: [mac, remote, noAgent, disconnected])
        #expect(model.elements.count == 2)

        let first = group(model.elements[0])
        #expect(first?.title == "Mac mini")
        #expect(first?.items.compactMap { action($0)?.title } == ["Claude Code"])
        first?.items.first.flatMap(action)?.handler()
        #expect(createdAgent == .claudeCode)

        let second = group(model.elements[1])
        #expect(second?.title == "远程")
        #expect(second?.items.compactMap { action($0)?.title } == ["Codex"])
    }

    @Test("单服空态按调用方差异决定是否展示禁用提示项")
    func singleServerEmptyAgentHint() {
        let empty = server(id: "a", agents: [])
        let withHint = ServerCreateMenu.model(servers: [empty], showsEmptyAgentHintInSingleServer: true)
        let hintAction = withHint.elements.first.flatMap(group)?.items.first.flatMap(action)
        #expect(hintAction?.isEnabled == false)
        #expect(hintAction?.title == L("未检测到可用 Agent", "No installed Agents found"))

        let withoutHint = ServerCreateMenu.model(servers: [empty], showsEmptyAgentHintInSingleServer: false)
        #expect(withoutHint.isEmpty)
    }

    @Test("canCreate 判断已连接且存在可用 Agent")
    func canCreateRules() {
        #expect(ServerCreateMenu.canCreate(isConnected: true, agents: [.codex]))
        #expect(!ServerCreateMenu.canCreate(isConnected: true, agents: []))
        #expect(!ServerCreateMenu.canCreate(isConnected: false, agents: [.codex]))

        let servers = [
            server(id: "a", agents: [], isConnected: false),
            server(id: "b", agents: [.codex]),
        ]
        #expect(ServerCreateMenu.canCreate(servers))
    }
}
