import Foundation
import Testing
@testable import LuluBotCore

@Suite("Markdown 纯文本预览（cmark-gfm 轻量遍历）")
struct MarkdownPlainPreviewTests {
    @Test("ATX 标题、setext 下划线与分隔线整行丢弃")
    func headingsAndRules() {
        let markdown = """
        # 一级
        ## 二级 ##

        Setext 标题
        ===

        另一标题
        ---

        ***
        ___

        正文结尾
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "一级 二级 Setext 标题 另一标题 正文结尾")
    }

    @Test("围栏代码块跳过围栏行保留正文，行内代码保留内容不误剥符号")
    func fencesAndInlineCode() {
        let markdown = """
        前言

        ```swift
        let a_b = foo_bar * 2 // `raw`
        | pipe | *star*
        ```

        ~~~bash
        echo "a_b" | grep *x*
        ~~~

        行内 `a_b *c* | d` 与 `snake_case` 保留
        """
        let expected = "前言 let a_b = foo_bar * 2 // `raw` | pipe | *star* echo \"a_b\" | grep *x* 行内 a_b *c* | d 与 snake_case 保留"
        #expect(MarkdownDocument.plainPreview(markdown) == expected)
    }

    @Test("表格分隔行丢弃，数据行竖线转空格且行内代码中的竖线保留")
    func tables() {
        let markdown = """
        | 名称 | 状态 |
        | --- | :---: |
        | `a\\|b` | **完成** |
        | foo_bar | *进行中* |
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "名称 状态 a|b 完成 foo_bar 进行中")
    }

    @Test("嵌套引用、无序 / 有序 / 任务列表前缀剥离")
    func quotesAndLists() {
        let markdown = """
        > > 嵌套引用
        - 无序一
        * 无序二
        + 无序三
        1. 有序一
        2) 有序二
        - [ ] 待办
        - [x] 完成
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "嵌套引用 无序一 无序二 无序三 有序一 有序二 待办 完成")
    }

    @Test("图片取 alt、链接取文字、引用链接取文字、引用定义跳过、自动链接与 HTML 标签剥离")
    func linksImagesAndHTML() {
        let markdown = """
        ![架构图](https://cdn.example.com/a.png)
        [文档](https://example.com/page?x=1)
        [引用链接][1]

        [1]: https://example.com/ref

        <https://example.com/auto>
        <details><summary>展开</summary><br>内容</details>
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "架构图 文档 引用链接 https://example.com/auto 展开 内容")
    }

    @Test("超长链接截断裁掉未闭合目标不泄出 URL")
    func linkNeverLeaksURL() {
        let longURL = "a" + String(repeating: "x", count: MarkdownDocument.maxPlainPreviewScanCharacters * 2)
        let markdown = "[标题](https://example.com/\(longURL)) 后续"
        let preview = MarkdownDocument.plainPreview(markdown)
        #expect(preview == "[标题")
        #expect(!preview.contains("https://"))
    }

    @Test("反斜杠转义还原字面字符，成对强调剥离且不误删词内下划线 / 星号")
    func escapesAndEmphasis() {
        let markdown = """
        \\*不是斜体\\* 与 \\_下划线\\_
        **粗体** *斜体* __粗二__ _斜二_ ~~删除~~
        foo_bar snake_case a*b

        2*3
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "*不是斜体* 与 _下划线_ 粗体 斜体 粗二 斜二 删除 foo_bar snake_case a*b 2*3")
    }

    @Test("空白折叠、默认上限 200 与达到上限早停")
    func whitespaceLimitAndEarlyStop() {
        #expect(MarkdownDocument.plainPreview("  a\n\n  b\t c  ") == "a b c")
        #expect(MarkdownDocument.defaultPlainPreviewLimit == 200)
        let long = String(repeating: "0123456789", count: 50) + "**尾部**"
        #expect(MarkdownDocument.plainPreview(long) == String(repeating: "0123456789", count: 20))
        #expect(MarkdownDocument.plainPreview("abcdefghij", limit: 4) == "abcd")
        #expect(MarkdownDocument.plainPreview("", limit: 10) == "")
    }

    @Test("超长空白受扫描上限约束不扫完整文")
    func scanCharacterBudget() {
        let spaces = String(repeating: " ", count: MarkdownDocument.maxPlainPreviewScanCharacters + 50)
        #expect(MarkdownDocument.plainPreview(spaces + "尾部") == "")
        // 超长行中的链接被截断后仍只保留标签
        let line = "[标签](" + String(repeating: "z", count: MarkdownDocument.maxPlainPreviewScanCharacters + 100) + ")"
        #expect(MarkdownDocument.plainPreview(line) == "[标签")
    }

    @Test("真实风格回复前 200 字输出与耗时验证")
    func realisticPreviewAndTiming() {
        var lines: [String] = [
            "## 本周发布汇总",
            "",
            "下面是 **核心改动** 与 `lulubot status` 的检查结果，详见 [发布说明](https://example.com/release?from=bot)。",
            "",
            "| 模块 | 状态 | 耗时 | 备注 |",
            "| --- | :---: | ---: | --- |"
        ]
        for i in 1...8 {
            lines.append("| 模块_\(i) | 完成 | \(i * 12)ms | `run_\(i)` 通过 *检查* |")
        }
        lines.append("")
        for i in 1...18 {
            lines.append("- `item_\(i)`: **value** is `foo_bar_\(i)` and [doc](https://example.com/doc/\(i))")
            lines.append("  - 详情：`snake_case_\(i)` 保留 | 分隔 `a|b` 不误剥")
        }
        lines.append("")
        lines.append("```swift")
        for i in 1...10 {
            lines.append("let value_\(i) = call_api(\"endpoint_\(i)\", flag: true)")
        }
        lines.append("```")
        let markdown = lines.joined(separator: "\n")

        let preview = MarkdownDocument.plainPreview(markdown)
        #expect(preview.count == MarkdownDocument.defaultPlainPreviewLimit)
        #expect(preview.hasPrefix("本周发布汇总 下面是 核心改动 与 lulubot status 的检查结果，详见 发布说明。 模块 状态 耗时 备注 模块_1 完成 12ms run_1 通过 检查"))
        #expect(!preview.contains("https://"))
        #expect(!preview.contains("**"))

        let iterations = 50
        let start = ContinuousClock.now
        var checksum = 0
        for _ in 0..<iterations {
            checksum &+= MarkdownDocument.plainPreview(markdown).count
        }
        let elapsed = ContinuousClock.now - start
        #expect(checksum == iterations * MarkdownDocument.defaultPlainPreviewLimit)
        // 轻量剥离应在几十毫秒内完成 50 次（旧 AST 解析耗时是其百倍以上）
        #expect(elapsed < .seconds(1))
    }

    @Test("跨行链接目标在扫描预算内被跳过不泄出 URL，截断时不泄出残片")
    func crossLineLinkTarget() {
        let markdown = """
        [下载](
        https://example.com/file?token=demo
        ) 结束
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "下载 结束")

        let nested = "[标签](https://example.com/a_(b)) 中间 [第二个](https://example.com/two) 结尾"
        #expect(MarkdownDocument.plainPreview(nested) == "标签 中间 第二个 结尾")

        let truncated = "[下载](\n" + String(repeating: "x", count: MarkdownDocument.maxPlainPreviewScanCharacters) + "\n) 尾部"
        #expect(MarkdownDocument.plainPreview(truncated) == "[下载")
    }

    @Test("边界仅剩 1 位时放不下分隔空格则直接停写")
    func stopsWhenSpaceAndNextCharacterDoNotFit() {
        #expect(MarkdownDocument.plainPreview("12 34", limit: 3) == "12")
        #expect(MarkdownDocument.plainPreview("a b", limit: 3) == "a b")
        #expect(MarkdownDocument.plainPreview("12 3", limit: 4) == "12 3")
    }

    @Test("引用定义仅跳过 URL / 路径目标，普通方括号文本与非法引用标记完整保留")
    func referenceDefinitionsAndLinks() {
        let markdown = """
        [1]: https://example.com/doc
        [2]: <https://example.com/angle>
        [3]: /abs/path
        [4]: ~/local/file
        [5]: mailto:a@b.com
        [空引用]: https://example.com/empty
        [ERROR]: build failed at step 3
        [P1][修复] 已上线
        [文档][1] 与 [空引用][]
        """
        let expected = "[ERROR]: build failed at step 3 [P1][修复] 已上线 文档 与 空引用"
        #expect(MarkdownDocument.plainPreview(markdown) == expected)
    }

    @Test("中文紧贴成对强调直接剥离，CRLF / CR 换行正常处理")
    func chineseAdjacentEmphasisAndCRLF() {
        #expect(MarkdownDocument.plainPreview("本次**已完成**部署") == "本次已完成部署")
        #expect(MarkdownDocument.plainPreview("中文 __强调__ 文本 与 ~~删除~~完成") == "中文 强调 文本 与 删除完成")
        let crlf = "# 标题\r\n- 项目一\r\n- 项目二\r\n1. 有序\r\n"
        #expect(MarkdownDocument.plainPreview(crlf) == "标题 项目一 项目二 有序")
        #expect(MarkdownDocument.plainPreview("甲\r- 乙") == "甲 乙")
    }

    @Test("Luke Review：跨行链接标签 / 目标与引用定义回归")
    func lukeReviewRegressions() {
        #expect(MarkdownDocument.plainPreview("[下载\n报告](https://example.com/?token=demo) 结束") == "下载 报告 结束")
        #expect(MarkdownDocument.plainPreview("[下载](\nhttps://example.com/file?token=demo\n) 结束") == "下载 结束")
        #expect(MarkdownDocument.plainPreview("[下载\n报告](\nhttps://example.com/?token=demo\n) 结束") == "下载 报告 结束")
        #expect(MarkdownDocument.plainPreview("[下载报告][1]\n\n[1]:\n  https://example.com/?token=demo") == "下载报告")
        #expect(MarkdownDocument.plainPreview("[ERROR]: /tmp/build.log 不存在") == "[ERROR]: /tmp/build.log 不存在")
        #expect(MarkdownDocument.plainPreview("[P1][修复] 已上线") == "[P1][修复] 已上线")
    }

    @Test("超长截断保守裁掉截断末行、尖括号链接目标与引用定义残片")
    func truncationTailProtection() {
        // 场景 A：超长尖括号引用定义被截断，不泄出 token
        let refTruncated = "[报告][r]\n\n[r]: <https://example.com/?token=demo" + String(repeating: "a", count: 4500) + ">"
        let refPreview = MarkdownDocument.plainPreview(refTruncated)
        #expect(!refPreview.contains("token"))
        #expect(!refPreview.contains("https://"))

        // 场景 B：行内尖括号目标含字面 ) 被截断，不误判闭合泄出 token
        let inlineAngle = "[下载](<https://example.com/a)b?token=demo" + String(repeating: "a", count: 4500) + ">)"
        let inlinePreview = MarkdownDocument.plainPreview(inlineAngle)
        #expect(!inlinePreview.contains("token"))
        #expect(!inlinePreview.contains("https://"))

        // 单行被截断的引用定义残片整体裁掉
        let singleRef = "[r]: <https://example.com/?token=demo" + String(repeating: "a", count: 4500) + ">"
        #expect(MarkdownDocument.plainPreview(singleRef) == "")
    }

    @Test("50 万字超长输入只扫描前缀窗口")
    func hugeInputStaysFast() {
        let huge = String(repeating: "字", count: 500_000)
        let start = ContinuousClock.now
        let preview = MarkdownDocument.plainPreview(huge)
        let elapsed = ContinuousClock.now - start
        #expect(preview.count == MarkdownDocument.defaultPlainPreviewLimit)
        #expect(preview.allSatisfy { $0 == "字" })
        #expect(elapsed < .seconds(1))
    }


    @Test("冷缓存长回复占位为零 AST 前缀提取：折叠空白、不解析 Markdown、受扫描与输出上限约束")
    func replyPlaceholderIsLightweightPrefix() {
        let markdown = "# 标题\n\n**粗体**   正文" + String(repeating: "长文本", count: 300)
        let placeholder = MarkdownDocument.replyPlaceholder(markdown)
        #expect(placeholder.hasPrefix("# 标题 **粗体** 正文"))
        #expect(!placeholder.contains("\n"))
        #expect(placeholder.count == MarkdownDocument.defaultReplyPlaceholderCharacters)
        // 最多只扫描前 400 字符
        let sparse = String(repeating: " ", count: 399) + "X" + String(repeating: "长", count: 1000)
        #expect(MarkdownDocument.replyPlaceholder(sparse) == "X")
        // 连续空白折叠为单空格
        #expect(MarkdownDocument.replyPlaceholder("  第一段\t\t第二段\n\n\n第三段  ", limit: 200) == "第一段 第二段 第三段")
        #expect(MarkdownDocument.replyPlaceholder("   \n\t  ") == "")
        // 20 条长回复总耗时远低于旧的主线程 AST 解析（回归主线程零解析约定）
        let heavy = String(repeating: "长文本\n", count: 1000)
        let start = ContinuousClock.now
        for _ in 0..<20 { _ = MarkdownDocument.replyPlaceholder(heavy) }
        #expect(ContinuousClock.now - start < .milliseconds(5))
    }
}
