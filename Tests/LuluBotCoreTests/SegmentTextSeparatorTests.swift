import Foundation
import Testing
@testable import LuluBotCore

@Suite("消息片段转文本：标签前后不粘连")
struct SegmentTextSeparatorTests {
    private let researcher = InlineToken(kind: .bot, title: "研究员", symbol: "person", referenceName: "研究员")
    private let memory = InlineToken(kind: .memory, title: "记忆", symbol: "brain", referenceName: "记忆")

    @Test("标签紧贴文字时 plainText 在两侧补空格")
    func separatesTokenFromAdjacentText() {
        let segments: [MessageSegment] = [.text("请"), .token(researcher), .text("的结论")]
        #expect(segments.plainText == "请 @研究员 的结论")
    }

    @Test("相邻两个标签之间补空格")
    func separatesAdjacentTokens() {
        let segments: [MessageSegment] = [.token(researcher), .token(memory), .text("看下")]
        #expect(segments.plainText == "@研究员 @记忆 看下")
    }

    @Test("原本带空格、换行或在首尾时不重复补")
    func keepsExistingWhitespace() {
        #expect(([.text("请 "), .token(researcher), .text(" 看下")] as [MessageSegment]).plainText == "请 @研究员 看下")
        #expect(([.text("第一行\n"), .token(researcher), .text("\n第二行")] as [MessageSegment]).plainText == "第一行\n@研究员\n第二行")
        #expect(([.token(researcher)] as [MessageSegment]).plainText == "@研究员")
        #expect(([.text("纯文字")] as [MessageSegment]).plainText == "纯文字")
    }

    @Test("补出的分隔能被提及解析识别为完整名称")
    func mentionParsingSeesSeparatedName() {
        let catalog = [MentionItem(id: "bot:r", category: .bot, title: "研究员", subtitle: "", symbol: "person", referenceName: "研究员")]
        let text = ([.text("请"), .token(researcher), .text("的结论")] as [MessageSegment]).plainText
        #expect(MentionParser.extractMentions(in: text, catalog: catalog).map(\.referenceName) == ["研究员"])
    }
}
