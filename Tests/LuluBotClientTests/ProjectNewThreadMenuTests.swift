import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("项目新建会话成员菜单")
struct ProjectNewThreadMenuTests {
    private func member(_ id: String, name: String, role: ProjectMemberKind) -> ProjectMember {
        ProjectMember(
            bot: Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)"),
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

    @Test("多成员菜单：Lead 带副标题与金色星标并与其他成员用分隔线隔开，普通成员保持干净")
    func multiMemberElements() {
        let lead = member("lead", name: "总管", role: .lead)
        let member1 = member("m1", name: "成员一", role: .projectRole)
        let member2 = member("m2", name: "成员二", role: .invited)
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
        #expect(leadAction?.icon == .systemImage("star.fill", tint: .leadGold))

        let firstMember = action(elements[2])
        #expect(firstMember?.title == "成员一")
        #expect(firstMember?.subtitle == nil)
        #expect(firstMember?.icon == nil)

        let secondMember = action(elements[3])
        #expect(secondMember?.title == "成员二")
        #expect(secondMember?.icon == nil)

        leadAction?.handler()
        firstMember?.handler()
        secondMember?.handler()
        #expect(selected == ["lead", "m1", "m2"])
    }

    @Test("单成员模型不带分隔线，model 与 elements 一致")
    func singleMemberModel() {
        let lead = member("lead", name: "总管", role: .lead)
        let model = ProjectNewThreadMenu.model(members: [lead]) { _ in }
        #expect(model.elements.count == 1)
        #expect(action(model.elements[0])?.icon == .systemImage("star.fill", tint: .leadGold))
    }
}
