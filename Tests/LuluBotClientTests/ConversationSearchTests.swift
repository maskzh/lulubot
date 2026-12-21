import Foundation
import Testing
@testable import LuluBotClient

@Suite("会话列表搜索")
struct ConversationSearchTests {
    @Test("空查询或纯空白匹配全部字段")
    func emptyQueryMatchesAll() {
        #expect(ConversationSearch.matches(query: "", fields: ["Lumi", "最近回复"]))
        #expect(ConversationSearch.matches(query: " \n\t ", fields: []))
    }

    @Test("中文标题与副标题子串命中")
    func chineseSubstring() {
        #expect(ConversationSearch.matches(query: "搜索", fields: ["会话搜索", "最近回复"]))
        #expect(ConversationSearch.matches(query: "回复", fields: ["会话搜索", "最近回复"]))
        #expect(!ConversationSearch.matches(query: "不存在", fields: ["会话搜索", "最近回复"]))
    }

    @Test("忽略大小写、变音符号与全半角差异")
    func normalizedMatching() {
        #expect(ConversationSearch.matches(query: "LUMI", fields: ["Lumi"]))
        #expect(ConversationSearch.matches(query: "cafe", fields: ["Café"]))
        #expect(ConversationSearch.matches(query: "claude", fields: ["Ｃｌａｕｄｅ Code"]))
    }

    @Test("多个关键词需要分别命中，可跨字段组合")
    func allTokensMustMatchAcrossFields() {
        let fields = ["Lumi", "Claude Code", "正在搜索日志"]
        #expect(ConversationSearch.matches(query: "lumi 日志", fields: fields))
        #expect(ConversationSearch.matches(query: "claude 搜索", fields: fields))
        #expect(!ConversationSearch.matches(query: "lumi 不存在", fields: fields))
    }
}
