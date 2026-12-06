import Foundation
import Testing
@testable import LuluBotCore

@Suite("IM 回复并进卡片")
struct IMReplyCardTests {
    private func source(chat: String) -> IMMessageSource {
        IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: chat, messageId: "om_1", chatType: .direct)
    }

    private func card(_ id: String, chat: String?) -> BotSurface {
        BotSurface(id: id, botId: "b", imSource: chat.map { source(chat: $0) }, components: [])
    }

    private func task(surfaceIds: [String]?, chat: String? = "oc_1") -> DispatchTask {
        var task = DispatchTask(botId: "b", botName: "B", prompt: "p", inboxDirPath: "")
        task.imSource = chat.map { source(chat: $0) }
        task.reply = TaskReply(text: "结论", surfaceIds: surfaceIds)
        return task
    }

    @Test("回复引用了发往同一 IM 会话的卡片时，并进其中最后一张")
    func picksLastCardInSameChat() {
        let surfaces = [card("a", chat: "oc_1"), card("b", chat: "oc_1"), card("c", chat: "oc_2")]
        #expect(BotSurface.imReplyCard(for: task(surfaceIds: ["a", "b", "c"]), in: surfaces)?.id == "b")
    }

    @Test("没引用卡片、卡片不在 IM、或任务不来自 IM 时不合并")
    func skipsWhenNoMatchingCard() {
        let surfaces = [card("a", chat: "oc_1"), card("d", chat: nil)]
        #expect(BotSurface.imReplyCard(for: task(surfaceIds: nil), in: surfaces) == nil)
        #expect(BotSurface.imReplyCard(for: task(surfaceIds: ["d"]), in: surfaces) == nil)
        #expect(BotSurface.imReplyCard(for: task(surfaceIds: ["a"], chat: nil), in: surfaces) == nil)
    }

    @Test("并入结论不刷新卡片更新时间，客户端不会误显示「已更新」")
    func mergingReplyKeepsUpdatedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imreply-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let created = Date(timeIntervalSince1970: 1_000)
        try store.upsertSurface(BotSurface(id: "a", botId: "b", components: [], createdAt: created, updatedAt: created))
        let merged = try #require(try store.updateSurface(id: "a", touch: false) { $0.imReplyText = "结论" })
        #expect(merged.imReplyText == "结论")
        #expect(store.surface(id: "a")?.updatedAt == created)
    }
}
