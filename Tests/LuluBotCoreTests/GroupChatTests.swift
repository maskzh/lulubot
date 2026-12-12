import Foundation
import Testing
@testable import LuluBotCore

@Suite("群聊：成员管理、投递编排、防循环与对话时间线", .serialized)
struct GroupChatTests {
    private struct Fixture {
        let root: URL
        let store: BotStore
        let chat: GroupChat
        let alice: Bot
        let bob: Bot
        let carol: Bot
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-group-tests-\(UUID().uuidString)", isDirectory: true)
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        func bot(_ name: String) throws -> Bot {
            let bot = Bot(name: name, agentId: ExternalAgent.agy.id, workspacePath: root.appendingPathComponent("bots/\(name)").path)
            try store.upsertBot(bot)
            return bot
        }
        return Fixture(root: root, store: store, chat: GroupChat(store: store), alice: try bot("Alice"), bob: try bot("Bob"), carol: try bot("Carol"))
    }

    /// 模拟成员回复：写入 reply 并标记完成
    private func reply(_ f: Fixture, _ task: DispatchTask, _ text: String) throws -> DispatchTask {
        _ = try f.store.setReply(toTask: task.id, text: text)
        return try #require(try f.store.updateTask(id: task.id) { $0.status = .completed })
    }

    @Test("创建群：成员需 2–6 个且都存在，去重保序；名字为空时用成员名")
    func createGroupValidatesMembers() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        #expect(throws: GroupChat.Failure.self) { try f.chat.createGroup(name: "单人", memberIds: [f.alice.id]) }
        #expect(throws: GroupChat.Failure.self) { try f.chat.createGroup(name: "幽灵", memberIds: [f.alice.id, "missing"]) }
        let group = try f.chat.createGroup(name: " 产品组 ", memberIds: [f.alice.id, f.bob.id, f.alice.id])
        #expect(group.name == "产品组")
        #expect(group.memberIds == [f.alice.id, f.bob.id])
        #expect(f.store.loadGroups().map(\.id) == [group.id])
        #expect(try f.chat.createGroup(name: "", memberIds: [f.alice.id, f.bob.id]).name == "Alice、Bob")
    }

    @Test("用户发言落盘为群任务（附件归档到群目录），投递给所有成员并带上上下文")
    func userMessageFansOutWithContext() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        let file = f.root.appendingPathComponent("brief.txt")
        try "需求".write(to: file, atomically: true, encoding: .utf8)
        var context = ContextEnvelope()
        context.attachments = [ContextAttachment(kind: .file, displayName: "brief.txt", pathOrURL: file.path, isTemporary: true)]

        let post = try f.chat.postUserMessage(groupId: group.id, prompt: "周会议题有哪些？", context: context)
        #expect(post.isGroupPost && post.status == .completed)
        #expect(post.inboxDirPath.hasPrefix(f.store.groupsDataDirURL.path))

        let deliveries = try f.chat.prepareDeliveries(groupId: group.id)
        #expect(Set(deliveries.map(\.bot.id)) == [f.alice.id, f.bob.id])
        for task in deliveries.map(\.task) {
            #expect(task.isGroupMemberTask)
            #expect(task.prompt.contains("<members>") && task.prompt.contains("周会议题有哪些？"))
            #expect(task.loadContext()?.attachments.map(\.displayName) == ["brief.txt"])
        }
        // 已投递过的消息不会重复投递
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)
    }

    @Test("插话：成员处理中且还没回复时，@ 它的发言作为补充插进当前任务；已回复则等这一轮结束再补投")
    func busyMemberGetsMentionAsFollowUp() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])

        try f.chat.postUserMessage(groupId: group.id, prompt: "第一条")
        let first = try f.chat.prepareDeliveries(groupId: group.id)
        let aliceTask = try #require(first.first { $0.bot.id == f.alice.id }?.task)
        let bobTask = try #require(first.first { $0.bot.id == f.bob.id }?.task)
        _ = try f.store.updateTask(id: bobTask.id) { $0.status = .running }

        // Alice @Bob；Bob 还没回复，作为补充插进 Bob 的当前任务（不含已看过的「第一条」）
        try f.chat.recordCompletion(of: try reply(f, aliceTask, "@Bob 你来补充细节"))
        let inserted = try f.chat.prepareDeliveries(groupId: group.id)
        guard inserted.count == 1, case .followUp(let followUp, let task, let bot) = inserted[0] else {
            Issue.record("应为插给 Bob 的补充：\(inserted)"); return
        }
        #expect(bot.id == f.bob.id && task.id == bobTask.id)
        #expect(followUp.prompt.contains("补充") && followUp.prompt.contains("你来补充细节") && !followUp.prompt.contains("第一条"))
        #expect(f.store.loadTasks().first { $0.id == bobTask.id }?.followUps.count == 1)

        // Bob 已回复但这一轮还没结束：用户再发言先不投，这一轮结束后开新任务补投
        _ = try f.store.setReply(toTask: bobTask.id, text: "收到")
        try f.chat.postUserMessage(groupId: group.id, prompt: "第二条")
        #expect(try f.chat.prepareDeliveries(groupId: group.id).map(\.bot.id) == [f.alice.id])
        _ = try f.store.updateTask(id: bobTask.id) { $0.status = .completed }
        let next = try f.chat.prepareDeliveries(groupId: group.id)
        guard next.count == 1, case .task(let bobNext, _) = next[0] else { Issue.record("应为 Bob 的新任务"); return }
        #expect(bobNext.prompt.contains("第二条") && !bobNext.prompt.contains("你来补充细节"))
    }

    @Test("同一秒内落盘、排序在已投递消息之前的新消息也不会漏投")
    func sameSecondMessageIsNotSkipped() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        let post = try f.chat.postUserMessage(groupId: group.id, prompt: "第一条")
        for delivery in try f.chat.prepareDeliveries(groupId: group.id) {
            _ = try reply(f, delivery.task, "好")
        }
        // 与第一条同一秒、id 更小：按时间排序会排在它前面
        try f.store.upsertTask(DispatchTask(
            id: "0", botId: group.id, botName: group.name, prompt: "同一秒的插话", groupId: group.id,
            inboxDirPath: "", createdAt: post.createdAt, status: .completed
        ))
        #expect(Set(try f.chat.prepareDeliveries(groupId: group.id).map(\.bot.id)) == [f.alice.id, f.bob.id])
    }

    @Test("Bot 发言只投递给被 @ 的成员；没被触发的消息留作下次投递的上下文")
    func botMessagesOnlyReachMentionedMembers() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id, f.carol.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "大家好")
        let deliveries = try f.chat.prepareDeliveries(groupId: group.id)
        let task = { (bot: Bot) in try #require(deliveries.first { $0.bot.id == bot.id }?.task) }

        try f.chat.recordCompletion(of: try reply(f, try task(f.alice), "我是 Alice"))
        try f.chat.recordCompletion(of: try reply(f, try task(f.bob), "我是 Bob"))
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)

        try f.chat.recordCompletion(of: try reply(f, try task(f.carol), "@Alice 你负责哪块？"))
        let next = try f.chat.prepareDeliveries(groupId: group.id)
        #expect(next.map(\.bot.id) == [f.alice.id])
        // Bob 的发言虽然没触发 Alice，也作为上下文带上
        #expect(next.first?.task.prompt.contains("我是 Bob") == true)
        #expect(GroupMessage.messages(from: f.store.loadTasks(), groupId: group.id).count == 4)
    }

    @Test("用户发言 @ 了 Bot 时只投递给被 @ 的成员，其余成员下次被触发时作为上下文看到")
    func userMentionOnlyReachesMentioned() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id, f.carol.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "@Alice 你先看看")
        let first = try f.chat.prepareDeliveries(groupId: group.id)
        #expect(first.map(\.bot.id) == [f.alice.id])
        #expect(first.first?.task.prompt.contains("<message from=\"用户\" mentions_you=\"true\">") == true)
        _ = try reply(f, first[0].task, "看完了")

        try f.chat.postUserMessage(groupId: group.id, prompt: "大家怎么看")
        let next = try f.chat.prepareDeliveries(groupId: group.id)
        #expect(Set(next.map(\.bot.id)) == [f.alice.id, f.bob.id, f.carol.id])
        let bobPrompt = try #require(next.first { $0.bot.id == f.bob.id }?.task.prompt)
        #expect(bobPrompt.contains("你先看看") && bobPrompt.contains("看完了"))
    }

    @Test("@ 不在群里的 Bot 会把它拉进群（用户与 Bot 发言都算），并标明被 @")
    func mentionInvitesBot() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])

        try f.chat.postUserMessage(groupId: group.id, prompt: "@Carol 你也来看看")
        #expect(f.store.loadGroups().first?.memberIds == [f.alice.id, f.bob.id, f.carol.id])
        let carolTask = try #require(try f.chat.prepareDeliveries(groupId: group.id).first { $0.bot.id == f.carol.id }?.task)
        #expect(carolTask.prompt.contains("mentions_you=\"true\""))
    }

    @Test("防循环：用户上次发言后 Bot 连续发言达到上限即停止自动投递，用户再发言后恢复")
    func botOnlyRoundsAreCapped() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        // 历史消息都放在过去，之后的「继续」才会排在最后
        let start = Date().addingTimeInterval(-100)
        try f.store.upsertTask(DispatchTask(
            botId: group.id, botName: group.name, prompt: "开始讨论", groupId: group.id, inboxDirPath: "",
            createdAt: start, status: .completed
        ))
        for index in 0..<BotGroup.maxBotMessagesPerUserMessage {
            let (speaker, other) = index.isMultiple(of: 2) ? (f.alice, f.bob) : (f.bob, f.alice)
            let time = start.addingTimeInterval(Double(index + 1))
            try f.store.upsertTask(DispatchTask(
                botId: speaker.id, botName: speaker.name, prompt: "", groupId: group.id, inboxDirPath: "",
                createdAt: time, status: .completed,
                reply: TaskReply(text: "@\(other.name) 观点 \(index)", createdAt: time)
            ))
        }
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)

        try f.chat.postUserMessage(groupId: group.id, prompt: "继续")
        #expect(try f.chat.prepareDeliveries(groupId: group.id).count == 2)
    }

    @Test("时间线：群成员任务只显示发言，不显示投递内容、不带引用；用户发言显示为用户消息")
    func timelineShowsOnlyMemberReplies() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        let post = try f.chat.postUserMessage(groupId: group.id, prompt: "大家好")
        let aliceTask = try #require(try f.chat.prepareDeliveries(groupId: group.id).first { $0.bot.id == f.alice.id }?.task)
        _ = try reply(f, aliceTask, "你好")

        let tasks = f.store.loadTasks().filter { $0.groupId == group.id && ($0.isGroupPost || $0.reply != nil) }.reversed()
        let entries = TranscriptEntry.timeline(for: Array(tasks))
        #expect(entries.map(\.id) == ["u-\(post.id)", "r-\(aliceTask.id)"])
        guard case .reply(_, _, let quote, _) = entries[1] else { Issue.record("应为回复"); return }
        #expect(quote == nil)
    }

    @Test("任务上限：单聊每个 Bot 一份，每个群各自一份，群聊不挤占单聊历史")
    func pruningKeepsSeparateBudgets() {
        let soloA = (0..<250).map { DispatchTask(botId: "a", botName: "A", prompt: "\($0)", inboxDirPath: "", status: .completed) }
        let soloB = (0..<250).map { DispatchTask(botId: "b", botName: "B", prompt: "\($0)", inboxDirPath: "", status: .completed) }
        let group = (0..<250).map { DispatchTask(botId: "b", botName: "B", prompt: "\($0)", groupId: "g", inboxDirPath: "", status: .completed) }
        let pruned = BotStore.pruned(soloA + soloB + group)
        #expect(pruned.filter { $0.botId == "a" && $0.groupId == nil }.count == 200)
        #expect(pruned.filter { $0.botId == "b" && $0.groupId == nil }.count == 200)
        #expect(pruned.filter { $0.groupId == "g" }.count == 200)
    }

    @Test("删除群：群任务与群目录一并删除，单聊任务不受影响")
    func deleteGroupRemovesItsTasks() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "大家好")
        _ = try f.chat.prepareDeliveries(groupId: group.id)
        let solo = try f.store.writeInboxBundle(for: f.alice, prompt: "单聊", context: ContextEnvelope())

        try f.store.deleteGroup(id: group.id)
        #expect(f.store.loadGroups().isEmpty)
        #expect(f.store.loadTasks().map(\.id) == [solo.id])
        #expect(!FileManager.default.fileExists(atPath: f.store.groupsDataDirURL.appendingPathComponent(group.id).path))
    }

    @Test("群任务的 reply 回执说明已发到群里，post 不显示")
    func collaborationRepliesInGroup() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "在吗")
        let task = try #require(try f.chat.prepareDeliveries(groupId: group.id).first { $0.bot.id == f.alice.id }?.task)
        _ = try f.store.updateTask(id: task.id) { $0.status = .running }

        let collab = BotCollaboration(dispatcher: BotDispatcher(store: f.store), caller: f.alice)
        #expect(try await collab.post(taskId: task.id, text: "处理中").contains("群聊"))
        #expect(try await collab.reply(taskId: task.id, text: "在").contains("群聊「产品组」"))
    }

    @Test("侧栏：Bot 与群聊混排，完全按保存的顺序；未保存过顺序的群排在 Bot 之后")
    func railMixesBotsAndGroups() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        let order = { BotStore.railOrder(bots: f.store.loadBots(), groups: f.store.loadGroups(), saved: f.store.loadRailOrder()) }
        #expect(order() == [f.alice.id, f.bob.id, f.carol.id, group.id])

        try f.store.arrangeConversations(order: [f.alice.id, group.id, f.bob.id, f.carol.id])
        #expect(order() == [f.alice.id, group.id, f.bob.id, f.carol.id])
        #expect(f.store.loadBots().map(\.id) == [f.alice.id, f.bob.id, f.carol.id])
    }

    @Test("群任务已回复后再次 reply（如回复途中收到插话）：作为该成员的一条新发言发到群里，不丢失")
    func secondReplyInGroupBecomesNewMessage() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "列三类")
        let task = try #require(try f.chat.prepareDeliveries(groupId: group.id).first { $0.bot.id == f.alice.id }?.task)
        _ = try f.store.updateTask(id: task.id) { $0.status = .running }

        let collab = BotCollaboration(dispatcher: BotDispatcher(store: f.store), caller: f.alice)
        _ = try await collab.reply(taskId: task.id, text: "三类：A、B、C")
        #expect(try await collab.reply(taskId: task.id, text: "更正，只列两类：A、B").contains("群聊「产品组」"))
        let texts = GroupMessage.messages(from: f.store.loadTasks(), groupId: group.id).filter { $0.senderBotId == f.alice.id }.map(\.text)
        // 两次回复落在同一秒时先后不定，只校验都在
        #expect(Set(texts) == ["三类：A、B、C", "更正，只列两类：A、B"])
    }

    @Test("群里手打的 @Bot名 发送时转成 Bot 胶囊（长名字优先，已有胶囊不动）")
    func typedMentionsBecomeTokens() {
        let bots = [Bot(name: "Lulu", agentId: "agy", workspacePath: "/a"), Bot(name: "Lulu Pro", agentId: "agy", workspacePath: "/b")]
        let existing = InlineToken(kind: .bot, title: "Lulu", symbol: "person.crop.circle", referenceName: "Lulu")
        let result = GroupChat.tokenizingMentions(in: [.text("@Lulu Pro 和 @Lulu 看看，邮箱 a@Lulu"), .token(existing)], bots: bots)
        let titles = result.inlineTokens.map(\.title)
        #expect(titles == ["Lulu Pro", "Lulu", "Lulu"])
        #expect(result.plainText == "@Lulu Pro 和 @Lulu 看看，邮箱 a@Lulu @Lulu")
    }

    @Test("旧版任务记录没有 groupId 时照常解码")
    func legacyTaskDecodesWithoutGroupId() throws {
        let json = #"{"id":"t1","botId":"b","botName":"B","prompt":"p","inboxDirPath":"","createdAt":"2026-01-01T00:00:00Z","status":"completed"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let task = try decoder.decode(DispatchTask.self, from: Data(json.utf8))
        #expect(task.groupId == nil)
    }

    @Test("关闭协作能力的 Bot：建群被拒、@ 不拉群、旧群不投递且忽略其 @ 拉人、手打 @ 不转胶囊")
    func collaborationDisabledBotIsIsolatedInGroupChat() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let solo = f.carol.togglingToolGroup(.collaboration, enabled: false)
        try f.store.upsertBot(solo)

        // 1. 新建群聊包含关闭协作的 Bot 直接拒绝
        #expect(throws: GroupChat.Failure.self) {
            try f.chat.createGroup(name: "非法群", memberIds: [f.alice.id, solo.id])
        }

        // 2. 群外未开启协作的 Bot 被用户或 Bot @ 时不会拉进群
        let group = try f.chat.createGroup(name: "产品组", memberIds: [f.alice.id, f.bob.id])
        try f.chat.postUserMessage(groupId: group.id, prompt: "@Carol 你来看看")
        #expect(f.store.loadGroups().first?.memberIds == [f.alice.id, f.bob.id])
        // @ 未开启协作的群外 Bot 也不应触发其他成员误抢答
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)

        // 3. 旧群中已有成员后续关闭协作：不再投递群消息，prompt 成员列表也不包含它
        let bobDisabled = f.bob.togglingToolGroup(.collaboration, enabled: false)
        try f.store.upsertBot(bobDisabled)

        try f.chat.postUserMessage(groupId: group.id, prompt: "大家好")
        let deliveries = try f.chat.prepareDeliveries(groupId: group.id)
        #expect(deliveries.map(\.bot.id) == [f.alice.id])
        #expect(deliveries.first?.task.prompt.contains("Bob") == false)
        _ = try reply(f, deliveries[0].task, "收到")

        // 用户显式 @ 旧群里已关闭协作的成员也不投递
        try f.chat.postUserMessage(groupId: group.id, prompt: "@Bob 回答一下")
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)

        // 4. 旧群里已关闭协作的成员发出的回复：忽略其 @ 拉群与群内触发
        let dave = Bot(name: "Dave", agentId: ExternalAgent.agy.id, workspacePath: f.root.appendingPathComponent("bots/Dave").path)
        try f.store.upsertBot(dave)
        let bobLateTask = DispatchTask(
            botId: bobDisabled.id, botName: bobDisabled.name, prompt: "旧任务", groupId: group.id,
            inboxDirPath: "", status: .completed, reply: TaskReply(text: "@Alice @Dave 帮我看一下")
        )
        try f.store.upsertTask(bobLateTask)
        try f.chat.recordCompletion(of: bobLateTask)
        #expect(f.store.loadGroups().first?.memberIds == [f.alice.id, f.bob.id])
        #expect(try f.chat.prepareDeliveries(groupId: group.id).isEmpty)

        // 5. 手打 @Bot名 转胶囊时跳过未开启协作的 Bot
        let tokenized = GroupChat.tokenizingMentions(in: [.text("@Alice 和 @Bob 看看")], bots: [f.alice, bobDisabled])
        #expect(tokenized.inlineTokens.map(\.title) == ["Alice"])
    }

    @Test("BotCollaboration：listBots 隐藏未开启协作的 Bot，sendMessage 拒绝发给未开启协作的目标或由未开启协作的发起方调用")
    func botCollaborationRespectsCollaborationFlag() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let solo = f.carol.togglingToolGroup(.collaboration, enabled: false)
        try f.store.upsertBot(solo)

        let dispatcher = BotDispatcher(store: f.store)
        let aliceCollab = BotCollaboration(dispatcher: dispatcher, caller: f.alice)

        // listBots 不列出关闭协作的 Carol
        let list = await aliceCollab.listBots()
        #expect(list.contains("Alice"))
        #expect(list.contains("Bob"))
        #expect(!list.contains("Carol"))

        // sendMessage 发给关闭协作的 Carol 直接报错且不写入任务
        do {
            _ = try await aliceCollab.sendMessage(to: "Carol", message: "帮个忙")
            Issue.record("目标未开启协作时应抛出错误")
        } catch let error as BotCollaboration.Failure {
            #expect(error.errorDescription?.contains("未开启协作能力") == true)
        }
        #expect(f.store.loadTasks().isEmpty)

        // 关闭协作的发起方调用 sendMessage 同样被拒绝
        let soloCollab = BotCollaboration(dispatcher: dispatcher, caller: solo)
        await #expect(throws: BotCollaboration.Failure.self) {
            _ = try await soloCollab.sendMessage(to: "Alice", message: "帮个忙")
        }
        #expect(f.store.loadTasks().isEmpty)
    }
}
