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
}
