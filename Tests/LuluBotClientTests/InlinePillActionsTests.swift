import Foundation
import LuluBotCore
@testable import LuluBotDesign
import Testing

/// 气泡胶囊交互两端共用一份：点按、菜单与悬停提示与原 SwiftUI 胶囊逐项一致
@Suite("内联胶囊交互：InlinePillActions")
@MainActor
struct InlinePillActionsTests {
    private let path = "/tmp/lulubot-pill-actions/report.md"

    @Test("可达的本地文件：点按打开，菜单含快速查看、拷贝路径；有文件位置能力时再加打开与访达")
    func reachableFile() {
        let token = InlineToken(kind: .file, title: "report.md", symbol: "doc", openPathOrURL: path)
        let url = URL(fileURLWithPath: path)
        let plain = InlinePillActions(token: token, reachableFilePaths: [path], hasFileLocationActions: false)
        #expect(plain.primary == .open(url))
        #expect(plain.menuItems == [.quickLook(url), .copyPath(path)])
        #expect(plain.helpText == "report.md")
        let mac = InlinePillActions(token: token, reachableFilePaths: [path], hasFileLocationActions: true)
        #expect(mac.menuItems == [.quickLook(url), .openInDefaultApp(url), .revealInFinder(url), .copyPath(path)])
    }

    @Test("已不存在的本地文件：仍可点按，菜单只剩拷贝路径，悬停提示原文件已移动或删除")
    func unreachableFile() {
        let token = InlineToken(kind: .file, title: "report.md", symbol: "doc", openPathOrURL: path)
        let actions = InlinePillActions(token: token, reachableFilePaths: [], hasFileLocationActions: true)
        #expect(actions.isInteractive)
        #expect(actions.menuItems == [.copyPath(path)])
        #expect(actions.helpText == L("原文件已移动或删除", "Original file was moved or deleted"))
    }

    @Test("网页链接：点按打开，菜单为在浏览器中打开与拷贝路径")
    func webLink() throws {
        let token = InlineToken(kind: .url, title: "example", symbol: "link", openPathOrURL: "https://example.com/a")
        let url = try #require(URL(string: "https://example.com/a"))
        let actions = InlinePillActions(token: token, reachableFilePaths: nil, hasFileLocationActions: true)
        #expect(actions.primary == .open(url))
        #expect(actions.menuItems == [.openInBrowser(url), .copyPath("https://example.com/a")])
    }

    @Test("文本型胶囊：点按弹原文，菜单为查看原文与拷贝原文")
    func selectionText() {
        let token = InlineToken(kind: .selection, title: "选区", symbol: "text.quote", detail: "完整原文")
        let actions = InlinePillActions(token: token, reachableFilePaths: nil, hasFileLocationActions: false)
        #expect(actions.primary == .showText)
        #expect(actions.menuItems == [.viewText, .copyText("完整原文")])
    }

    @Test("引用胶囊：点按跳到原消息")
    func quoteJump() {
        let token = InlineToken.fromQuote(QuotedMessage(taskId: "t1", source: .reply, text: "原回复"))
        let actions = InlinePillActions(token: token, reachableFilePaths: nil, hasFileLocationActions: false)
        #expect(actions.primary == .jumpToQuote(.reply(taskId: "t1")))
    }

    @Test("能力类胶囊：不可点按、无菜单，悬停显示说明")
    func capabilityIsInert() {
        let token = InlineToken(kind: .memory, title: "记忆", symbol: "brain", detail: "检索或写入长期记忆", referenceName: "记忆")
        let actions = InlinePillActions(token: token, reachableFilePaths: nil, hasFileLocationActions: true)
        #expect(!actions.isInteractive)
        #expect(actions.menuItems.isEmpty)
        #expect(actions.helpText == "检索或写入长期记忆")
    }
}
