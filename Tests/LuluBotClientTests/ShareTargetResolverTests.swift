import Testing
import LuluBotClient

@Suite("分享内容落到最近打开的会话")
struct ShareTargetResolverTests {
    private func candidate(_ id: String) -> ShareTargetCandidate {
        ShareTargetCandidate(id: id)
    }

    @Test("优先落到最近打开的会话")
    func prefersLastOpened() {
        let rail = [candidate("b1"), candidate("t1"), candidate("b2")]
        #expect(ShareTargetResolver.resolve(lastOpenedId: "t1", candidates: rail) == "t1")
    }

    @Test("最近会话已不存在时落到第一个会话")
    func fallsBackToFirst() {
        let rail = [candidate("t1"), candidate("b1"), candidate("b2")]
        #expect(ShareTargetResolver.resolve(lastOpenedId: "gone", candidates: rail) == "t1")
    }

    @Test("没有最近打开记录时落到第一个会话")
    func fallsBackToFirstConversation() {
        let rail = [candidate("t1"), candidate("t2")]
        #expect(ShareTargetResolver.resolve(lastOpenedId: nil, candidates: rail) == "t1")
    }

    @Test("没有会话时返回 nil")
    func emptyRail() {
        #expect(ShareTargetResolver.resolve(lastOpenedId: "b1", candidates: []) == nil)
    }
}

@Suite("分享意图携带的目标会话")
struct ShareIntentTargetTests {
    @Test("优先使用会话标识")
    func prefersConversationIdentifier() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: "bot-1",
            recipientIdentifiers: ["bot-2"]
        ) == "bot-1")
    }

    @Test("没有会话标识时使用第一个收件人")
    func fallsBackToFirstRecipient() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: nil,
            recipientIdentifiers: ["bot-2", "bot-3"]
        ) == "bot-2")
    }

    @Test("跳过空白标识")
    func skipsBlankValues() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: "  ",
            recipientIdentifiers: ["", " bot-3 "]
        ) == "bot-3")
    }

    @Test("没有任何标识时返回 nil")
    func noTarget() {
        #expect(ShareIntentTarget.conversationId(conversationIdentifier: nil, recipientIdentifiers: []) == nil)
        #expect(ShareIntentTarget.conversationId(conversationIdentifier: "", recipientIdentifiers: [" "]) == nil)
    }
}
