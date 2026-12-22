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

    @Test("高亮区间命中归一化后的关键词并合并重叠区间")
    func matchRanges() {
        let text = "帮我看下 cafe 和 Café 的归档"
        let ranges = ConversationSearch.matchRanges(in: text, query: "cafe")
        #expect(ranges.count == 2)
        #expect(ranges.map { String(text[$0]) } == ["cafe", "Café"])
        #expect(ConversationSearch.matchRanges(in: text, query: "不存在").isEmpty)
        #expect(ConversationSearch.matchRanges(in: text, query: "  ").isEmpty)
    }

    @Test("命中片段截取关键词附近内容并压成单行")
    func snippet() {
        let text = "第一行\n" + String(repeating: "前", count: 50) + "关键归档内容" + String(repeating: "后", count: 50)
        let result = ConversationSearch.snippet(in: text, query: "归档", contextLength: 4)
        #expect(result.hasPrefix("…"))
        #expect(result.hasSuffix("…"))
        #expect(result.contains("关键归档内容"))
        #expect(!result.contains("\n"))
        #expect(ConversationSearch.snippet(in: "短消息", query: "消息") == "短消息")
    }
}
