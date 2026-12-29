import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("项目新建会话成员菜单")
struct ProjectNewThreadMenuTests {
    private func member(_ id: String, name: String, role: ProjectMemberKind, isLead: Bool = false, avatar: String? = nil) -> ProjectMember {
        ProjectMember(
            bot: Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)", avatar: avatar, isLead: isLead),
            role: role
        )
    }

    private func action(_ element: MenuElement) -> MenuAction? {
        guard case .action(let action) = element.content else { return nil }
        return action
    }

    @Test("单成员直接返回该成员，多成员或空返回 nil")
    func directBotOnlyForSingleMember() {
        let lead = member("lead", name: "负责人", role: .lead)
        let other = member("other", name: "成员", role: .invited)
        #expect(ProjectNewThreadMenu.directBot(for: [lead])?.id == "lead")
        #expect(ProjectNewThreadMenu.directBot(for: [lead, other]) == nil)
        #expect(ProjectNewThreadMenu.directBot(for: []) == nil)
    }

    @Test("多成员菜单：每项带成员头像，Lead 副标题与金星按项目角色判定并与其他成员用分隔线隔开")
    func multiMemberElements() {
        let lead = member("lead", name: "总管", role: .lead)
        let member1 = member("m1", name: "成员一", role: .projectRole)
        let member2 = member("m2", name: "成员二", role: .invited, isLead: true)
        var selected: [String] = []
        let elements = ProjectNewThreadMenu.elements(members: [lead, member1, member2]) { bot in
            selected.append(bot.id)
        }
        #expect(elements.count == 4)
        if case .separator = elements[1].content {} else {
            Issue.record("Lead 与普通成员之间应有分隔线")
        }

        let leadAction = action(elements[0])
        #expect(leadAction?.title == "总管")
        #expect(leadAction?.subtitle == L("负责人", "Lead"))
        #expect(leadAction?.icon == .botAvatar(lead.bot, isLead: true))

        let firstMember = action(elements[2])
        #expect(firstMember?.title == "成员一")
        #expect(firstMember?.subtitle == nil)
        #expect(firstMember?.icon == .botAvatar(member1.bot, isLead: false))

        // 全局 bot.isLead 不参与判定：项目角色非 Lead 的成员不带金星
        let secondMember = action(elements[3])
        #expect(secondMember?.title == "成员二")
        #expect(secondMember?.subtitle == nil)
        #expect(secondMember?.icon == .botAvatar(member2.bot, isLead: false))

        leadAction?.handler()
        firstMember?.handler()
        secondMember?.handler()
        #expect(selected == ["lead", "m1", "m2"])
    }

    @Test("单成员模型不带分隔线，model 与 elements 一致且透传 remoteFiles")
    func singleMemberModel() {
        let lead = member("lead", name: "总管", role: .lead)
        let files = RemoteFiles()
        let model = ProjectNewThreadMenu.model(members: [lead], remoteFiles: files) { _ in }
        #expect(model.elements.count == 1)
        #expect(action(model.elements[0])?.icon == .botAvatar(lead.bot, isLead: true))
        #expect(model.remoteFiles === files)

        let defaultModel = ProjectNewThreadMenu.model(members: [lead]) { _ in }
        #expect(defaultModel.remoteFiles == nil)
    }
}
