import LuluBotCore
import LuluBotKit
import Testing
@testable import LuluBotClient

@MainActor
@Suite("新建项目负责人草稿")
struct NewProjectLeadDraftTests {
    private func bot(_ id: String, _ name: String, projectId: String? = nil) -> Bot {
        Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)", projectId: projectId)
    }

    @Test("名称为空、未选「基于」或与现有 Bot 重名时不可提交，修剪空白后比较")
    func validatesNameAndBase() {
        let bots = [bot("a", "设计师")]
        #expect(!NewProjectLeadDraft(name: "  ", base: .blank(agentId: "codex")).canSubmit(existingBots: bots))
        #expect(!NewProjectLeadDraft(name: "新人", base: nil).canSubmit(existingBots: bots))
        #expect(!NewProjectLeadDraft(name: " 设计师 ", base: .blank(agentId: "codex")).canSubmit(existingBots: bots))
        #expect(NewProjectLeadDraft(name: " 设计师 ", base: .blank(agentId: "codex")).isDuplicate(in: bots))
        #expect(NewProjectLeadDraft(name: "新人", base: .blank(agentId: "codex")).canSubmit(existingBots: bots))
        // 项目角色同样占用名字（server 全局唯一）
        let withRole = bots + [bot("r", "项目角色", projectId: "prj-1")]
        #expect(NewProjectLeadDraft(name: "项目角色", base: .template(botId: "a")).isDuplicate(in: withRole))
    }

    @Test("请求参数：模板走 templateBotId，空白走 agentId，名称取修剪后的值")
    func buildsRequest() {
        #expect(NewProjectLeadDraft(name: " 新人 ", base: .template(botId: "a")).request
            == NewProjectLead(name: "新人", templateBotId: "a"))
        #expect(NewProjectLeadDraft(name: "新人", base: .blank(agentId: "codex")).request
            == NewProjectLead(name: "新人", agentId: "codex"))
        #expect(NewProjectLeadDraft(name: "新人", base: nil).request == nil)
        #expect(NewProjectLeadDraft(name: " ", base: .blank(agentId: "codex")).request == nil)
    }

    @Test("默认「基于」优先第一个可新建 Agent 的空白角色，没有 Agent 时退回第一个长期 Bot 模板")
    func defaultBase() {
        let mirror = EngineMirror()
        #expect(mirror.defaultNewLeadBase == nil)
        mirror.apply(.bots([bot("a", "设计师"), bot("r", "项目角色", projectId: "prj-1")]))
        #expect(mirror.newLeadTemplates.map(\.id) == ["a"])
        #expect(mirror.defaultNewLeadBase == .template(botId: "a"))
        mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
        #expect(mirror.defaultNewLeadBase == .blank(agentId: "codex"))
    }
}
