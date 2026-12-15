import Foundation
import Testing
@testable import LuluBotCore

@Suite("群聊客户端辅助")
struct GroupChatTests {
    @Test("未命名群默认名拼接成员名称")
    func defaultGroupName() {
        let alice = Bot(id: "a", name: "Alice", agentId: "agy", workspacePath: "/a")
        let bob = Bot(id: "b", name: "Bob", agentId: "agy", workspacePath: "/b")
        #expect(GroupChat.defaultName(memberIds: ["a", "b"], bots: [alice, bob]) == "Alice、Bob")
    }

    @Test("群里手打的 @Bot名 发送时转成 Bot 胶囊（长名字优先，已有胶囊不动，跳过关闭协作的 Bot）")
    func typedMentionsBecomeTokens() {
        let lulu = Bot(name: "Lulu", agentId: "agy", workspacePath: "/a")
        let luluPro = Bot(name: "Lulu Pro", agentId: "agy", workspacePath: "/b")
        let solo = Bot(name: "Solo", agentId: "agy", workspacePath: "/c").togglingToolGroup(.collaboration, enabled: false)
        let existing = InlineToken(kind: .bot, title: "Lulu", symbol: "person.crop.circle", referenceName: "Lulu")
        let result = GroupChat.tokenizingMentions(
            in: [.text("@Lulu Pro 和 @Lulu 与 @Solo 看看，邮箱 a@Lulu"), .token(existing)],
            bots: [lulu, luluPro, solo]
        )
        let titles = result.inlineTokens.map(\.title)
        #expect(titles == ["Lulu Pro", "Lulu", "Lulu"])
        #expect(result.plainText == "@Lulu Pro 和 @Lulu 与 @Solo 看看，邮箱 a@Lulu @Lulu")
    }

    @Test("旧版任务记录没有 groupId 时照常解码")
    func legacyTaskDecodesWithoutGroupId() throws {
        let json = #"{"id":"t1","botId":"b","botName":"B","prompt":"p","inboxDirPath":"","createdAt":"2026-01-01T00:00:00Z","status":"completed"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let task = try decoder.decode(DispatchTask.self, from: Data(json.utf8))
        #expect(task.groupId == nil)
    }
}
