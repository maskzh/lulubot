import Foundation
import Testing
@testable import LuluBotCore

@Suite("MentionParser：触发边界、光标感知、IME 组字态与相关性过滤")
struct MentionParserTests {
    @Test("activeQuery 支持句首、中文紧跟 @、光标在中间，并拒绝邮箱误触发")
    func activeQueryBoundaryAndCursor() throws {
        let start = try #require(MentionParser.activeQuery(in: "@cla"))
        #expect(start.query == "cla")
        #expect(start.utf16Range == NSRange(location: 0, length: 4))

        // 中文后紧跟 @ 不再要求空白边界
        let chinese = try #require(MentionParser.activeQuery(in: "请@claude"))
        #expect(chinese.query == "claude")
        #expect(chinese.utf16Range == NSRange(location: 1, length: 7))

        // 邮箱本地部分常见字符紧跟 @ 前不触发
        #expect(MentionParser.activeQuery(in: "test@example.com") == nil)
        #expect(MentionParser.activeQuery(in: "a.b+c%_-@host") == nil)
        #expect(MentionParser.activeQuery(in: "前.@名字") == nil)

        // 光标在文本中间编辑 @query：只取光标前内容，不因后文空格关掉面板
        let midText = "请 @cla 好的"
        let mid = try #require(MentionParser.activeQuery(in: midText, cursorUTF16Offset: 6))
        #expect(mid.query == "cla")
        #expect(mid.utf16Range == NSRange(location: 2, length: 4))
        #expect(String(midText[mid.range]) == "@cla")

        // 空格与换行结束匹配
        #expect(MentionParser.activeQuery(in: "@日历 好了") == nil)
        #expect(MentionParser.activeQuery(in: "@日历\n下一行") == nil)
        #expect(MentionParser.activeQuery(in: "@")?.query == "")
    }

    @Test("IME 组字区内的分词空格与撇号归一化清理，不因空格关闭面板")
    func activeQueryComposingNormalizesPinyin() throws {
        let text = "请 @kai ' fa" as NSString
        let marked = text.range(of: "kai ' fa")
        let composing = try #require(
            MentionParser.activeQuery(
                in: text as String,
                cursorUTF16Offset: NSMaxRange(marked),
                markedUTF16Range: marked
            )
        )
        #expect(composing.query == "kaifa")
        #expect(composing.utf16Range.length == text.length - 2)
        // 无组字区时同一文本含空格即结束匹配
        #expect(MentionParser.activeQuery(in: text as String, cursorUTF16Offset: text.length) == nil)
        // 组字区内换行仍结束匹配
        let multiline = "@ka\nifa" as NSString
        let multilineMarked = NSRange(location: 1, length: multiline.length - 1)
        #expect(
            MentionParser.activeQuery(
                in: multiline as String,
                cursorUTF16Offset: multiline.length,
                markedUTF16Range: multilineMarked
            ) == nil
        )
    }

    @Test("组字区外空白与内联胶囊占位符都会终止向前扫描，避免跨空格/跨胶囊误触发")
    func activeQueryStopsAtOutsideWhitespaceAndAttachment() throws {
        // 同一行前缀已有无关 @ 与空格，仅 "ni hao" 是组字区：不得撞回前面的 @
        let spaced = "@ 3pm ni hao" as NSString
        let spacedMarked = spaced.range(of: "ni hao")
        #expect(
            MentionParser.activeQuery(
                in: spaced as String,
                cursorUTF16Offset: NSMaxRange(spacedMarked),
                markedUTF16Range: spacedMarked
            ) == nil
        )
        // 组字区里只有尾部 "hao" 也不行（前面空格在组字区外）
        let tailOnly = "@foo hao" as NSString
        let tailMarked = tailOnly.range(of: "hao")
        #expect(
            MentionParser.activeQuery(
                in: tailOnly as String,
                cursorUTF16Offset: NSMaxRange(tailMarked),
                markedUTF16Range: tailMarked
            ) == nil
        )
        // 内联胶囊占位符无论是否组字都终止扫描
        let withAttachment = "@foo\u{FFFC}bar" as NSString
        #expect(MentionParser.activeQuery(in: withAttachment as String) == nil)
        let attachmentMarked = withAttachment.range(of: "bar")
        #expect(
            MentionParser.activeQuery(
                in: withAttachment as String,
                cursorUTF16Offset: NSMaxRange(attachmentMarked),
                markedUTF16Range: attachmentMarked
            ) == nil
        )
    }

    @Test("内联提及识别同样放宽中文前缀边界且忽略邮箱")
    func findInlineMentionsRelaxedBoundary() {
        let ranges = MentionParser.findInlineMentions(in: "请@Writer看看，邮件 a@Writer 不匹配", knownNames: ["Writer"])
        #expect(ranges.count == 1)
        #expect(ranges.first.map { String("请@Writer看看，邮件 a@Writer 不匹配"[$0]) } == "@Writer")
    }

    @Test("filter 按相关性分层排序：Claude 在龙虾开发之前")
    func filterRanksClaudeBeforeOtherBots() {
        let catalog = MentionParser.buildCatalog(
            preferences: ClientPreferences(),
            skills: [],
            botCandidates: [
                MentionParser.BotCandidate(id: "b1", name: "龙虾开发", summary: "用 Claude 写代码"),
                MentionParser.BotCandidate(id: "b2", name: "Claude", summary: "Anthropic 助手")
            ]
        )
        #expect(MentionParser.filter(catalog, query: "cla").map(\.title) == ["Claude", "龙虾开发"])
        #expect(MentionParser.filter(catalog, query: "claude").map(\.title) == ["Claude", "龙虾开发"])
        // 同级保持原有顺序
        let stable = MentionParser.buildCatalog(
            preferences: ClientPreferences(),
            skills: ["alpha-one", "alpha-two"],
            botCandidates: []
        )
        #expect(MentionParser.filter(stable, query: "alpha").filter { $0.category == .skill }.map(\.title) == ["alpha-one", "alpha-two"])
    }

    @Test("@c / @l 不被默认占位副标题与泛化分类词污染")
    func filterIgnoresPlaceholderSubtitleAndGenericKeywords() {
        let skills = (0..<84).map { String(format: "beta-%02d", $0) }
        let catalog = MentionParser.buildCatalog(
            preferences: ClientPreferences(),
            skills: skills,
            extraTools: ["mcpz"],
            botCandidates: [
                MentionParser.BotCandidate(id: "b1", name: "Ops", summary: nil)
            ]
        )
        // 无简介 Bot 的占位副标题 Collaborate 不再让 @c 命中
        #expect(MentionParser.filter(catalog, query: "c").filter { $0.category == .bot }.isEmpty)
        // 技能占位副标题 Skill / 泛化关键词 skill 不再让 @l 命中全部 84 个技能
        #expect(MentionParser.filter(catalog, query: "l").filter { $0.category == .skill }.isEmpty)
        // 泛化分类词前缀也不再污染：@bo / @sk 不拉出整类
        #expect(MentionParser.filter(catalog, query: "bo").filter { $0.category == .bot }.isEmpty)
        #expect(MentionParser.filter(catalog, query: "sk").filter { $0.category == .skill }.isEmpty)
        // 输入完整分类词时按分类兜底
        #expect(MentionParser.filter(catalog, query: "bot").filter { $0.category == .bot }.map(\.title) == ["Ops"])
        #expect(MentionParser.filter(catalog, query: "skill").filter { $0.category == .skill }.count == 84)
        #expect(MentionParser.filter(catalog, query: "tool").contains { $0.referenceName == "mcpz" })
        // 分组顺序保持 Bot → 能力 → 技能
        let mixed = MentionParser.filter(catalog, query: "o")
        let order = mixed.map(\.category).reduce(into: [MentionCategory]()) { result, category in
            if result.last != category { result.append(category) }
        }
        let ranks = order.map { category -> Int in
            switch category {
            case .bot: return 0
            case .tool: return 1
            case .skill: return 2
            }
        }
        #expect(ranks == ranks.sorted())
    }

    @Test("Bot 目录项 ID 统一为 bot:<bot.id>，同名 Bot 不撞 ID")
    func botItemIdentifiersAreUnique() {
        let sameName = MentionParser.buildCatalog(
            preferences: ClientPreferences(),
            skills: [],
            botCandidates: [
                MentionParser.BotCandidate(id: "a1", name: "同名", summary: nil),
                MentionParser.BotCandidate(id: "b2", name: "同名", summary: nil)
            ]
        )
        #expect(sameName.filter { $0.category == .bot }.map(\.id) == ["bot:a1", "bot:b2"])

        // 旧元组入口无 id 时退回用名称兜底
        let legacy = MentionParser.buildCatalog(
            preferences: ClientPreferences(),
            skills: [],
            bots: [("Writer", "润色稿件")]
        )
        #expect(legacy.first?.id == "bot:Writer")
    }
}
