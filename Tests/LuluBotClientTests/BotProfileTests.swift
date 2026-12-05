import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@Suite("Bot 资料编辑（两端共用）")
struct BotProfileTests {
    @Test("名称与简介去首尾空白；名称为空或没变化时不更新；清空简介记为 nil")
    func updatingProfile() {
        var bot = Bot(id: "a", name: "运维", agentId: "codex", workspacePath: "/tmp/a")
        bot.summary = "看服务"
        #expect(bot.updatingProfile(name: "  ", summary: "x") == nil)
        #expect(bot.updatingProfile(name: " 运维 ", summary: "看服务 ") == nil)
        #expect(bot.updatingProfile(name: "值班", summary: "看服务")?.name == "值班")
        let cleared = bot.updatingProfile(name: "运维", summary: "")
        #expect(cleared != nil)
        #expect(cleared?.summary == nil)
    }
}
