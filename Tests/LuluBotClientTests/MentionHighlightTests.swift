import AppKit
import Testing
@testable import LuluBotDesign

@Suite("群聊发言「@成员名」高亮（原生 Markdown 正文装饰）")
struct MentionHighlightTests {
    private func highlightedRanges(_ text: NSAttributedString) -> [String] {
        var result: [String] = []
        text.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { result.append((text.string as NSString).substring(with: range)) }
        }
        return result
    }

    @Test("成员名加主题色与浅底，长名字优先，非成员不动")
    func highlightsKnownNames() {
        let source = NSAttributedString(string: "请 @Lulu 和 @Lulu Pro 看一下，@路人 不用")
        let decorated = MentionHighlight.decorate(source, names: ["Lulu", "Lulu Pro"])
        #expect(highlightedRanges(decorated) == ["@Lulu", "@Lulu Pro"])
        #expect(decorated.string == source.string)
    }

    @Test("没有成员名或没有命中时原样返回")
    func untouchedWithoutMatches() {
        let source = NSAttributedString(string: "@Lulu")
        #expect(MentionHighlight.decorate(source, names: []) === source)
        #expect(MentionHighlight.decorate(source, names: ["Pi"]) === source)
    }
}
