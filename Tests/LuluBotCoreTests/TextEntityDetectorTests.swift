import Foundation
import Testing
@testable import LuluBotCore

@Suite("文本实体与本地路径识别")
struct TextEntityDetectorTests {
    private func substring(_ text: String, _ range: NSRange) -> String {
        (text as NSString).substring(with: range)
    }

    @Test("识别 http/https 与 www. 网页链接，且不重复匹配 URL 内路径")
    func webURLsAndNoDuplicatePathMatch() {
        let text = "参考 https://example.com/foo/bar/baz、http://localhost:8080/api?x=1 和 www.apple.com/macos。"
        let entities = TextEntityDetector.detect(in: text)
        #expect(entities.count == 3)

        #expect(substring(text, entities[0].range) == "https://example.com/foo/bar/baz")
        #expect(entities[0].kind == .webURL(URL(string: "https://example.com/foo/bar/baz")!))

        #expect(substring(text, entities[1].range) == "http://localhost:8080/api?x=1")
        #expect(entities[1].kind == .webURL(URL(string: "http://localhost:8080/api?x=1")!))

        #expect(substring(text, entities[2].range) == "www.apple.com/macos")
        #expect(entities[2].url?.host == "www.apple.com")
        #expect(entities[2].url?.path == "/macos")
        #expect(["http", "https"].contains(entities[2].url?.scheme ?? ""))
    }

    @Test("识别 file://、~/... 与 /绝对路径并规范化为 file:// URL")
    func localFilePaths() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let text = "文件：file:///tmp/demo.txt，配置 ~/notes/todo.md，代码 /Users/demo/Workspaces/app.swift"
        let entities = TextEntityDetector.detect(in: text)
        #expect(entities.count == 3)

        #expect(substring(text, entities[0].range) == "file:///tmp/demo.txt")
        #expect(entities[0].kind == .localFile(URL(fileURLWithPath: "/tmp/demo.txt").standardizedFileURL))

        #expect(substring(text, entities[1].range) == "~/notes/todo.md")
        #expect(entities[1].kind == .localFile(URL(fileURLWithPath: "\(home)/notes/todo.md").standardizedFileURL))

        #expect(substring(text, entities[2].range) == "/Users/demo/Workspaces/app.swift")
        #expect(entities[2].kind == .localFile(URL(fileURLWithPath: "/Users/demo/Workspaces/app.swift").standardizedFileURL))
    }

    @Test("剥离 :行号、:行:列、#L行号 与中英文标点")
    func stripLineSuffixAndPunctuation() {
        let text = "见（/Users/demo/a.swift:12:5），以及 [~/docs/readme.md#L10-L20] 和 file:///tmp/log.txt:42。"
        let entities = TextEntityDetector.detect(in: text)
        #expect(entities.count == 3)

        #expect(substring(text, entities[0].range) == "/Users/demo/a.swift:12:5")
        #expect(entities[0].url == URL(fileURLWithPath: "/Users/demo/a.swift").standardizedFileURL)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(substring(text, entities[1].range) == "~/docs/readme.md#L10-L20")
        #expect(entities[1].url == URL(fileURLWithPath: "\(home)/docs/readme.md").standardizedFileURL)

        #expect(substring(text, entities[2].range) == "file:///tmp/log.txt:42")
        #expect(entities[2].url == URL(fileURLWithPath: "/tmp/log.txt").standardizedFileURL)
    }

    @Test("保留路径内平衡括号，剥离外层包裹括号")
    func balancedBrackets() {
        let text = "(/Users/demo/dir(1)/file(2).txt) 与 (https://en.wikipedia.org/wiki/Swift_(language))"
        let entities = TextEntityDetector.detect(in: text)
        #expect(entities.count == 2)

        #expect(substring(text, entities[0].range) == "/Users/demo/dir(1)/file(2).txt")
        #expect(substring(text, entities[1].range) == "https://en.wikipedia.org/wiki/Swift_(language)")
    }

    @Test("支持中文文件名与中文标点紧邻")
    func chineseFilenameAndPunctuation() {
        let text = "请打开「/Users/demo/文档/设计稿.md」，或者看 ~/桌面/会议纪要.pdf！"
        let entities = TextEntityDetector.detect(in: text)
        #expect(entities.count == 2)

        #expect(substring(text, entities[0].range) == "/Users/demo/文档/设计稿.md")
        #expect(entities[0].url == URL(fileURLWithPath: "/Users/demo/文档/设计稿.md").standardizedFileURL)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(substring(text, entities[1].range) == "~/桌面/会议纪要.pdf")
        #expect(entities[1].url == URL(fileURLWithPath: "\(home)/桌面/会议纪要.pdf").standardizedFileURL)
    }

    @Test("防误判：单段斜杠命令、普通斜杠词、日期与无前缀相对路径不匹配")
    func falsePositiveGuards() {
        let samples = [
            "执行 /btw 或 /plan 看看",
            "选项 A/B 和 a/b/c 都行",
            "日期 2026/12/01 不应识别",
            "相对路径 Sources/LuluBot/App.swift 不识别",
            "前缀紧邻 foo~/bar 或 bar/baz/qux 不识别",
            "注释 //foo/bar/baz 不识别",
            "纯标点 /--/-- 不识别"
        ]
        for sample in samples {
            let entities = TextEntityDetector.detect(in: sample)
            #expect(entities.isEmpty, "不应误识别：\(sample) -> \(entities)")
        }
    }

    @Test("行内代码独立实体识别：仅整段为 URL 或本地路径时命中")
    func standaloneInlineCodeDetection() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(TextEntityDetector.detectStandaloneURL(in: "https://example.com/a") == URL(string: "https://example.com/a"))
        #expect(TextEntityDetector.detectStandaloneURL(in: "~/notes/a.md:18") == URL(fileURLWithPath: "\(home)/notes/a.md").standardizedFileURL)
        #expect(TextEntityDetector.detectStandaloneURL(in: "/Users/demo/app.swift#L12-L20") == URL(fileURLWithPath: "/Users/demo/app.swift").standardizedFileURL)
        #expect(TextEntityDetector.detectStandaloneURL(in: "file:///tmp/a.txt") == URL(fileURLWithPath: "/tmp/a.txt").standardizedFileURL)

        // 非整段路径或单段命令不应命中
        #expect(TextEntityDetector.detectStandaloneURL(in: "cat /Users/demo/app.swift") == nil)
        #expect(TextEntityDetector.detectStandaloneURL(in: "/btw") == nil)
        #expect(TextEntityDetector.detectStandaloneURL(in: "Sources/LuluBotCore/App.swift") == nil)
    }

    @Test("Markdown 解析：行内代码路径保留 .code 样式并挂 .link，显式本地路径链接规范化为 file://")
    func markdownIntegration() {
        let md = "查看 `/Users/demo/app.swift:12`、`/btw`、[配置](~/notes/a.md#L5) 与 [代码](/etc/hosts)。"
        guard case .paragraph(let text) = MarkdownDocument.parse(md).first else {
            Issue.record("应解析为段落")
            return
        }

        let runs = Array(text.runs)
        let codePathRun = runs.first { String(text[$0.range].characters) == "/Users/demo/app.swift:12" }
        #expect(codePathRun?.inlinePresentationIntent?.contains(.code) == true)
        #expect(codePathRun?.link == URL(fileURLWithPath: "/Users/demo/app.swift").standardizedFileURL)

        let commandRun = runs.first { String(text[$0.range].characters) == "/btw" }
        #expect(commandRun?.inlinePresentationIntent?.contains(.code) == true)
        #expect(commandRun?.link == nil)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let tildeLinkRun = runs.first { String(text[$0.range].characters) == "配置" }
        #expect(tildeLinkRun?.link == URL(fileURLWithPath: "\(home)/notes/a.md").standardizedFileURL)

        let absLinkRun = runs.first { String(text[$0.range].characters) == "代码" }
        #expect(absLinkRun?.link == URL(fileURLWithPath: "/etc/hosts").standardizedFileURL)
    }

    @Test("annotate 保留基础样式并允许自定义实体样式")
    func annotateStyles() {
        let attributed = TextEntityDetector.annotate(
            "见 /Users/demo/a.swift。",
            applyBase: { piece in
                piece.inlinePresentationIntent = .stronglyEmphasized
            },
            applyEntity: { _, piece in
                piece.inlinePresentationIntent = [.stronglyEmphasized, .emphasized]
            }
        )
        #expect(String(attributed.characters) == "见 /Users/demo/a.swift。")
        let linkRun = attributed.runs.first { $0.link != nil }
        #expect(linkRun != nil)
        #expect(linkRun?.link == URL(fileURLWithPath: "/Users/demo/a.swift").standardizedFileURL)
        #expect(linkRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        #expect(linkRun?.inlinePresentationIntent?.contains(.emphasized) == true)
    }

    @Test("指定远程 homeDirectory 时 ~ 路径按远程主目录展开（覆盖检测、行内代码、链接规范化与 Markdown 解析）")
    func remoteHomeDirectoryExpansion() {
        let remoteHome = "/Users/server-user/"
        let expected = URL(fileURLWithPath: "/Users/server-user/notes/a.md").standardizedFileURL

        let entities = TextEntityDetector.detect(in: "见 ~/notes/a.md:12。", homeDirectory: remoteHome)
        #expect(entities.count == 1)
        #expect(entities[0].url == expected)

        #expect(TextEntityDetector.detectStandaloneURL(in: "~/notes/a.md#L5", homeDirectory: remoteHome) == expected)
        #expect(TextEntityDetector.normalizeLinkDestination("~/notes/a.md#L5", homeDirectory: remoteHome) == expected)
        #expect(
            TextEntityDetector.normalizeLinkDestination("file:///Users/server-user/文档/说明.md#L10-L20", homeDirectory: remoteHome)
                == URL(fileURLWithPath: "/Users/server-user/文档/说明.md").standardizedFileURL
        )

        let annotated = TextEntityDetector.annotate("看 ~/notes/a.md", homeDirectory: remoteHome)
        #expect(annotated.runs.compactMap(\.link).first == expected)

        let md = "查看 `~/notes/a.md:10`、[配置](~/notes/a.md#L5) 与 ~/notes/a.md。\n\n![图](~/Pictures/demo.png)"
        let blocks = MarkdownDocument.parse(md, homeDirectory: remoteHome)
        guard case .paragraph(let para) = blocks.first else {
            Issue.record("首块应为段落")
            return
        }
        let links = para.runs.compactMap(\.link)
        #expect(links == [expected, expected, expected])

        let segments = MarkdownDocument.segments(md, homeDirectory: remoteHome)
        let imageSegment = segments.first { if case .image = $0 { true } else { false } }
        #expect(imageSegment == .image(alt: "图", url: URL(fileURLWithPath: "/Users/server-user/Pictures/demo.png")))
    }
}
