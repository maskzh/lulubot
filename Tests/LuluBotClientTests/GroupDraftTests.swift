import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@Suite("新建群聊表单（两端共用）")
struct GroupDraftTests {
    @Test("按勾选先后排列；不足最少人数无效；选满后其他成员不可选；再点取消")
    func toggleRespectsLimits() {
        var draft = GroupDraft()
        draft.toggle("b")
        #expect(!draft.isValid)
        draft.toggle("a")
        #expect(draft.memberIds == ["b", "a"])
        #expect(draft.isValid)
        for index in 0..<BotGroup.maxMembers { draft.toggle("x\(index)") }
        #expect(draft.memberIds.count == BotGroup.maxMembers)
        #expect(!draft.canToggle("y"))
        draft.toggle("b")
        #expect(!draft.isSelected("b"))
        #expect(draft.canToggle("y"))
    }

    @Test("未开启协作能力的 Bot 在建群选人中为禁用态，无法勾选")
    func disabledCollaborationBotCannotBeToggled() {
        let alice = Bot(id: "a", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        let bob = Bot(id: "b", name: "Bob", agentId: "codex", workspacePath: "/tmp/b")
        let solo = Bot(id: "s", name: "Solo", agentId: "codex", workspacePath: "/tmp/s")
            .togglingToolGroup(.collaboration, enabled: false)

        #expect(GroupDraft.disabledReason(for: alice) == nil)
        #expect(GroupDraft.disabledReason(for: solo) == L("未开启协作", "Collaboration disabled"))

        var draft = GroupDraft()
        #expect(draft.canToggle(alice))
        #expect(!draft.canToggle(solo))

        draft.toggle(solo)
        #expect(draft.memberIds.isEmpty)
        #expect(!draft.isValid)

        draft.toggle(alice)
        draft.toggle(bob)
        #expect(draft.memberIds == ["a", "b"])
        #expect(draft.isValid)
    }
}
