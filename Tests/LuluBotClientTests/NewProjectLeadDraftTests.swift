import LuluBotCore
import Testing
@testable import LuluBotClient

@Suite("新建项目负责人草稿")
struct NewProjectLeadDraftTests {
    @Test("请求参数：名称为「<项目名>负责人」，未选 Agent 或项目名为空时为 nil")
    func buildsRequest() {
        #expect(NewProjectLeadDraft(agentId: "codex").request(projectName: " 官网 ")
            == NewProjectLead(name: "官网负责人", agentId: "codex"))
        #expect(NewProjectLeadDraft(agentId: nil).request(projectName: "官网") == nil)
        #expect(NewProjectLeadDraft(agentId: "codex").request(projectName: " ") == nil)
    }
}
