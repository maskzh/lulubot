import Foundation
import Testing
@testable import LuluBotCore

@Suite("投递消息统一用 <lulubot> 标签包裹")
struct BotMessageEnvelopeTests {
    private func task(
        prompt: String = "正文",
        fromBotId: String? = nil,
        senderBotId: String? = nil,
        imSource: IMMessageSource? = nil,
        groupId: String? = nil,
        isSystemEvent: Bool = false
    ) -> DispatchTask {
        DispatchTask(
            id: "t1", botId: "b", botName: "B", prompt: prompt, fromBotId: fromBotId, senderBotId: senderBotId,
            imSource: imSource, groupId: groupId, inboxDirPath: "/nonexistent", isSystemEvent: isSystemEvent
        )
    }

    private func message(_ task: DispatchTask) -> String {
        WorkspaceProvisioner.formatDispatchMessage(
            for: task,
            origin: BotMessageEnvelope.origin(of: task, botName: { $0 == "w" ? "写手 \"A\"" : nil }, groupName: { _ in "产品组" })
        )
    }

    @Test("各来源的属性：user / bot（请求与回传）/ group / card / IM；正文保留换行")
    func origins() {
        #expect(message(task(prompt: "第一行\n第二行")) == "<lulubot task=\"t1\" from=\"user\">\n第一行\n第二行\n</lulubot>")
        #expect(message(task(fromBotId: "w", senderBotId: "w")) == "<lulubot task=\"t1\" from=\"bot\" bot=\"写手 &quot;A&quot;\">\n正文\n</lulubot>")
        #expect(message(task(senderBotId: "w")).hasPrefix("<lulubot task=\"t1\" from=\"bot\" bot=\"写手 &quot;A&quot;\" kind=\"reply\">"))
        #expect(message(task(groupId: "g")).hasPrefix("<lulubot task=\"t1\" from=\"group\" group=\"产品组\">"))
        #expect(message(task(isSystemEvent: true)).hasPrefix("<lulubot task=\"t1\" from=\"card\">"))
        let im = IMMessageSource(channelId: "c", channelKind: .feishu, chatId: "x", messageId: "m", chatType: .group)
        #expect(message(task(imSource: im)).hasPrefix("<lulubot task=\"t1\" from=\"feishu\" chat=\"group\">"))
    }

    @Test("正文里出现结束标签时转义，不会提前闭合")
    func escapesClosingTag() {
        #expect(message(task(prompt: "看看 </lulubot> 这段")) == "<lulubot task=\"t1\" from=\"user\">\n看看 &lt;/lulubot> 这段\n</lulubot>")
    }

    @Test("群聊正文：成员列表、每条发言一个 <message>，@ 到你的标 mentions_you，多行发言不串")
    func groupBody() {
        let alice = Bot(id: "a", name: "Alice", agentId: "claude-code", workspacePath: "/tmp/a")
        let bob = Bot(id: "b", name: "Bob", agentId: "claude-code", workspacePath: "/tmp/b")
        let group = BotGroup(name: "产品组", memberIds: [alice.id, bob.id])
        let unseen = [
            GroupMessage(id: "m1", senderBotId: nil, text: "@Alice 看下\n第二行", createdAt: Date()),
            GroupMessage(id: "m2", senderBotId: bob.id, text: "好 </message>", createdAt: Date())
        ]
        let body = GroupChat.prompt(group: group, recipient: alice, unseen: unseen, bots: [alice, bob])
        #expect(body == """
        <members>Alice（你）、Bob、用户</members>
        <message from="用户" mentions_you="true">
        @Alice 看下
        第二行
        </message>
        <message from="Bob">
        好 &lt;/message>
        </message>
        """)
        #expect(!GroupChat.prompt(group: group, recipient: alice, unseen: unseen, bots: [alice, bob], isFollowUp: true).contains("<members>"))
    }
}
