import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@MainActor
@Suite("项目会话树展开状态（Mac 侧栏与 iOS 项目 Tab 共用）")
struct ProjectTreeExpansionTests {
    private func home(_ id: String) -> ProjectHomeRef {
        ProjectHomeRef(serverId: "local", projectId: id)
    }

    private func makeMirror() -> EngineMirror {
        let mirror = EngineMirror()
        mirror.apply(.bots([Bot(id: "bot-a", name: "Bot A", agentId: "codex", workspacePath: "/tmp/a")]))
        mirror.apply(.projects([
            Project(id: "prj-empty", name: "空项目", leadBotId: "bot-a", memberBotIds: ["bot-a"], status: .active),
            Project(id: "prj-busy", name: "有会话", leadBotId: "bot-a", memberBotIds: ["bot-a"], status: .active),
            Project(id: "prj-archived", name: "已归档", leadBotId: "bot-a", memberBotIds: ["bot-a"], status: .archived),
        ]))
        _ = mirror.beginDraftThread(projectId: "prj-busy", botId: "bot-a")
        _ = mirror.beginDraftThread(projectId: "prj-archived", botId: "bot-a")
        return mirror
    }

    @Test("默认：有会话的活跃项目展开、空项目折叠、已归档项目即使有会话也折叠")
    func defaults() {
        let mirror = makeMirror()
        let expansion = ProjectTreeExpansion()
        #expect(expansion.isExpanded(home("prj-busy"), in: mirror))
        #expect(!expansion.isExpanded(home("prj-empty"), in: mirror))
        #expect(!expansion.isExpanded(home("prj-archived"), in: mirror))
    }

    @Test("手动切换与强制展开后以用户为准")
    func overrides() {
        let mirror = makeMirror()
        var expansion = ProjectTreeExpansion()
        expansion.toggle(home("prj-busy"), in: mirror)
        expansion.toggle(home("prj-empty"), in: mirror)
        expansion.toggle(home("prj-archived"), in: mirror)
        #expect(!expansion.isExpanded(home("prj-busy"), in: mirror))
        #expect(expansion.isExpanded(home("prj-empty"), in: mirror))
        #expect(expansion.isExpanded(home("prj-archived"), in: mirror))

        expansion.expand(home("prj-busy"))
        #expect(expansion.isExpanded(home("prj-busy"), in: mirror))
    }

    @Test("手动切换写入本机存储，重新创建后恢复，未切换的项目仍走默认规则")
    func persistsOverrides() {
        let suite = "lulubot-tree-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let mirror = makeMirror()
        var expansion = ProjectTreeExpansion(suiteName: suite)
        expansion.toggle(home("prj-busy"), in: mirror)
        expansion.expand(home("prj-empty"))

        let restored = ProjectTreeExpansion(suiteName: suite)
        #expect(!restored.isExpanded(home("prj-busy"), in: mirror))
        #expect(restored.isExpanded(home("prj-empty"), in: mirror))
        #expect(!restored.isExpanded(home("prj-archived"), in: mirror))
    }
}
