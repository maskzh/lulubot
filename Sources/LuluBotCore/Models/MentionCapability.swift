import Foundation

/// 输入框 `@` 分类：能力（Apple / 记忆 / MCP 工具）、技能、Bot（与「+」内容/附件入口职责彻底分离）
public enum MentionCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case tool
    case skill
    case bot

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .tool: return L("能力", "Tools")
        case .skill: return L("技能", "Skills")
        case .bot: return L("Bot", "Bots")
        }
    }
}

/// 输入框 `@` 菜单的单条候选项
public struct MentionItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let category: MentionCategory
    public let title: String
    public let subtitle: String
    public let symbol: String
    /// 搜索匹配的关键词列表（支持中英文与拼音首字母）
    public let keywords: [String]
    /// 选中后作为结构化能力引用的规范标识（如 reminders / calendar / notes / shortcuts / memory / 技能名 / Bot 名）
    public let referenceName: String
    /// 注入给 Agent 的明确调用提示（为空时按 category + referenceName 生成默认提示）
    public let agentHint: String?
    /// 能力是否当前可用
    public let isAvailable: Bool
    /// 不可用 / 禁用原因（向后兼容旧字段名）
    public let unavailableReason: String?

    /// 禁用原因（与 `unavailableReason` 同源）
    public var disabledReason: String? { unavailableReason }

    /// 是否处于禁用态
    public var isDisabled: Bool { !isAvailable }

    /// 预计算的小写标题（避免过滤热路径重复转换）
    let searchTitle: String
    /// 预计算的小写规范引用名
    let searchReferenceName: String
    /// 预计算的小写自定义简介（默认占位副标题为空串，不参与匹配）
    let searchSubtitle: String
    /// 预计算的小写有效关键词（已剔除泛化分类词）
    let searchKeywords: [String]

    public init(
        id: String,
        category: MentionCategory,
        title: String,
        subtitle: String,
        symbol: String,
        keywords: [String] = [],
        referenceName: String,
        agentHint: String? = nil,
        isAvailable: Bool = true,
        unavailableReason: String? = nil,
        disabledReason: String? = nil
    ) {
        let resolvedReason = disabledReason ?? unavailableReason
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.keywords = keywords
        self.referenceName = referenceName
        self.agentHint = agentHint
        self.isAvailable = isAvailable && resolvedReason == nil
        self.unavailableReason = resolvedReason
        self.searchTitle = title.lowercased()
        self.searchReferenceName = referenceName.lowercased()
        self.searchSubtitle = MentionParser.isPlaceholderSubtitle(subtitle) ? "" : subtitle.lowercased()
        self.searchKeywords = keywords
            .filter { !MentionParser.isGenericCategoryKeyword($0) }
            .map { $0.lowercased() }
    }
}

/// 输入框中正在输入的 `@` 查询：文本范围、UTF-16 范围与归一化后的查询词
public struct MentionQuery: Equatable, Sendable {
    /// `@query` 在完整文本中的 UTF-16 范围（用于编辑器精准替换）
    public let utf16Range: NSRange
    /// `@query` 在完整文本中的字符范围
    public let range: Range<String.Index>
    /// 用于过滤候选的查询词（IME 组字期已清理拼音分词空格与撇号）
    public let query: String

    public init(utf16Range: NSRange, range: Range<String.Index>, query: String) {
        self.utf16Range = utf16Range
        self.range = range
        self.query = query
    }
}

/// 解析与过滤输入框 `@` 触发查询的纯逻辑工具
public enum MentionParser {
    /// 隐藏给用户看的内部系统技能名（如收件箱协议技能）
    public static let hiddenInternalSkills: Set<String> = [
        BotStore.retiredInboxSkillName
    ]

    /// 默认占位副标题（无自定义简介时的通用说明）：不参与关键词搜索，避免 `@c` / `@l` 误拉出整类条目
    private static let placeholderSubtitles: Set<String> = [
        "请它协作", "Collaborate with this Bot",
        "技能", "Skill",
        "扩展工具", "MCP Tool"
    ]

    /// 泛化分类关键词：不再作为子串参与匹配，仅在输入完整分类词时按分类兜底
    private static let genericCategoryKeywords: Set<String> = ["bot", "skill", "tool"]

    /// 完整分类词到分类的兜底映射
    private static let categoryFallbackKeywords: [String: MentionCategory] = [
        "bot": .bot,
        "skill": .skill,
        "tool": .tool
    ]

    /// 副标题是否为默认占位说明
    static func isPlaceholderSubtitle(_ subtitle: String) -> Bool {
        placeholderSubtitles.contains(subtitle)
    }

    /// 关键词是否为泛化分类词
    static func isGenericCategoryKeyword(_ keyword: String) -> Bool {
        genericCategoryKeywords.contains(keyword.lowercased())
    }

    /// 是否为邮箱本地部分常见字符（ASCII 字母数字与 `._%+-`）：紧跟 `@` 前出现时不触发提及
    private static func isEmailLocalCharacter(_ ch: Character) -> Bool {
        guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 48...57, 65...90, 97...122, 46, 95, 37, 43, 45: return true
        default: return false
        }
    }

    /// 解析指定 UTF-16 光标位置前的 `@query`（缺省为文本末尾）；支持中文后紧跟 `@` 与 IME 组字态
    /// - Parameters:
    ///   - cursorUTF16Offset: 光标 UTF-16 偏移（缺省为文本末尾）
    ///   - markedUTF16Range: IME 组字区 UTF-16 范围（无组字传 nil）；仅组字区内的空白与撇号是拼音分词符，会归一化清理；
    ///     组字区外的任何空白、以及任意位置的内联附件占位符 `\u{FFFC}` 都会立即终止向前扫描，避免跨空格/跨胶囊误触发
    public static func activeQuery(
        in text: String,
        cursorUTF16Offset: Int? = nil,
        markedUTF16Range: NSRange? = nil
    ) -> MentionQuery? {
        let totalUTF16 = text.utf16.count
        let cursor = min(max(cursorUTF16Offset ?? totalUTF16, 0), totalUTF16)
        let endIndex = String.Index(utf16Offset: cursor, in: text)
        let marked = markedUTF16Range.flatMap { $0.length > 0 ? $0 : nil }
        // 从光标向前找最近的 `@`（逐字符回退，避免热路径构造中间字符串）
        var atIndex: String.Index?
        var scan = endIndex
        while scan > text.startIndex {
            let previous = text.index(before: scan)
            let ch = text[previous]
            if ch == "@" {
                atIndex = previous
                break
            }
            // 内联胶囊占位符与换行一律终止，绝不跨胶囊/跨行匹配
            if ch == "\u{FFFC}" || ch.isNewline { break }
            if ch.isWhitespace {
                // 仅 IME 组字区内的分词空格允许继续向前扫描
                let offset = utf16Offset(of: previous, in: text)
                guard let marked, NSLocationInRange(offset, marked) else { break }
            }
            scan = previous
        }
        guard let atIndex else { return nil }
        if atIndex > text.startIndex, isEmailLocalCharacter(text[text.index(before: atIndex)]) {
            return nil
        }
        // 逐字符构造查询词：仅组字区内的空白与撇号被清理，组字区外空白视为结束
        var query = ""
        var offset = utf16Offset(of: atIndex, in: text) + 1
        var idx = text.index(after: atIndex)
        while idx < endIndex {
            let next = text.index(after: idx)
            let ch = text[idx]
            let charUTF16Length = utf16Offset(of: next, in: text) - offset
            if ch == "\u{FFFC}" || ch.isNewline {
                return nil
            }
            let insideMarked = marked.map { NSLocationInRange(offset, $0) } ?? false
            if ch.isWhitespace {
                guard insideMarked else { return nil }
            } else if (ch == "'" || ch == "’"), insideMarked {
                // 组字区内的撇号是拼音分隔符，丢弃
            } else {
                query.append(ch)
            }
            offset += charUTF16Length
            idx = next
        }
        let range = atIndex..<endIndex
        return MentionQuery(utf16Range: NSRange(range, in: text), range: range, query: query)
    }

    /// 字符索引对应的 UTF-16 偏移
    private static func utf16Offset(of index: String.Index, in text: String) -> Int {
        guard let utf16Index = index.samePosition(in: text.utf16) else { return 0 }
        return text.utf16.distance(from: text.utf16.startIndex, to: utf16Index)
    }

    /// 常见中英文标点，可视为内联 `@名称` 的自然结束边界
    private static let trailingBoundaryPunctuation: Set<Character> = [
        ",", ".", ";", ":", "!", "?", ")", "]", "}",
        "，", "。", "、", "；", "：", "！", "？", "）", "】", "」", "》"
    ]

    /// 查找文本中的内联 `@名称` 范围（支持含空格的 Bot 名称；`matchUnknown` 为 true 时也兜底高亮历史消息中的 `@词`）
    public static func findInlineMentions(
        in text: String,
        knownNames: [String],
        matchUnknown: Bool = false
    ) -> [Range<String.Index>] {
        let sortedNames = Array(Set(knownNames.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
        var results: [Range<String.Index>] = []
        var index = text.startIndex

        while index < text.endIndex {
            guard text[index] == "@" else {
                index = text.index(after: index)
                continue
            }
            let validLeading = index == text.startIndex
                || !isEmailLocalCharacter(text[text.index(before: index)])
            guard validLeading else {
                index = text.index(after: index)
                continue
            }

            let afterAt = text.index(after: index)
            var matchedEnd: String.Index?

            for name in sortedNames {
                if text[afterAt...].hasPrefix(name) {
                    let candidateEnd = text.index(afterAt, offsetBy: name.count)
                    if isBoundary(at: candidateEnd, in: text) {
                        matchedEnd = candidateEnd
                        break
                    }
                }
            }

            if matchedEnd == nil, matchUnknown, afterAt < text.endIndex {
                var end = afterAt
                while end < text.endIndex,
                      !text[end].isWhitespace,
                      !text[end].isNewline,
                      text[end] != "@",
                      !trailingBoundaryPunctuation.contains(text[end]) {
                    end = text.index(after: end)
                }
                if end > afterAt {
                    matchedEnd = end
                }
            }

            if let end = matchedEnd {
                results.append(index..<end)
                index = end
            } else {
                index = afterAt
            }
        }
        return results
    }

    /// 从文本中提取已识别的可用能力/技能/Bot 引用（按出现顺序去重，跳过禁用项）
    public static func extractMentions(in text: String, catalog: [MentionItem]) -> [MentionItem] {
        var lookup: [String: MentionItem] = [:]
        for item in catalog where !item.isDisabled {
            if lookup[item.title] == nil { lookup[item.title] = item }
            if lookup[item.referenceName] == nil { lookup[item.referenceName] = item }
        }
        let ranges = findInlineMentions(in: text, knownNames: Array(lookup.keys), matchUnknown: false)
        var seen = Set<String>()
        var matched: [MentionItem] = []
        for range in ranges {
            let name = String(text[text.index(after: range.lowerBound)..<range.upperBound])
            if let item = lookup[name], seen.insert(item.id).inserted {
                matched.append(item)
            }
        }
        return matched
    }

    private static func isBoundary(at index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex else { return true }
        let ch = text[index]
        if ch.isWhitespace || ch.isNewline || trailingBoundaryPunctuation.contains(ch) { return true }
        // 后接非邮箱本地字符（如中文）同样视为自然结束边界，避免把 `@Writer看看` 判成未结束
        return !isEmailLocalCharacter(ch)
    }

    /// 按相关性过滤并排序候选项（空查询返回全部）：
    /// 保持 Bot → 能力 → 技能分组顺序，分类内按 title 精确 > title 前缀 > referenceName 前缀 > title 包含 > 自定义简介/关键词命中分层稳定排序
    public static func filter(_ items: [MentionItem], query: String) -> [MentionItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        let fallbackCategory = categoryFallbackKeywords[q]
        var ranked: [(item: MentionItem, categoryOrder: Int, relevance: Int, offset: Int)] = []
        ranked.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            guard let relevance = relevance(of: item, lowerQuery: q, fallbackCategory: fallbackCategory) else { continue }
            ranked.append((item, categoryOrder(of: item.category), relevance, offset))
        }
        ranked.sort { lhs, rhs in
            if lhs.categoryOrder != rhs.categoryOrder { return lhs.categoryOrder < rhs.categoryOrder }
            if lhs.relevance != rhs.relevance { return lhs.relevance < rhs.relevance }
            return lhs.offset < rhs.offset
        }
        return ranked.map(\.item)
    }

    /// 分类展示顺序：Bot → 能力 → 技能
    private static func categoryOrder(of category: MentionCategory) -> Int {
        switch category {
        case .bot: return 0
        case .tool: return 1
        case .skill: return 2
        }
    }

    /// 计算单条候选的相关性档位（数值越小越靠前），不匹配返回 nil
    private static func relevance(of item: MentionItem, lowerQuery q: String, fallbackCategory: MentionCategory?) -> Int? {
        if item.searchTitle == q { return 0 }
        if item.searchTitle.hasPrefix(q) { return 1 }
        if item.searchReferenceName.hasPrefix(q) { return 2 }
        if item.searchTitle.contains(q) { return 3 }
        if !item.searchSubtitle.isEmpty, item.searchSubtitle.contains(q) { return 4 }
        if item.searchKeywords.contains(where: { $0.contains(q) }) { return 4 }
        if let fallbackCategory, item.category == fallbackCategory { return 5 }
        return nil
    }

    /// 构造 `@` 候选时的 Bot 描述
    public struct BotCandidate: Sendable {
        /// Bot 唯一 ID（为空时退回用名称作为目录项 ID）
        public let id: String
        public let name: String
        public let summary: String?
        public let disabledReason: String?

        public init(id: String = "", name: String, summary: String?, disabledReason: String? = nil) {
            self.id = id
            self.name = name
            self.summary = summary
            self.disabledReason = disabledReason
        }
    }

    /// 构造 `@` 候选：能力（Apple 工具 + 记忆 + 扩展 MCP）→ 技能（自动过滤内部协议技能）→ Bot
    public static func buildCatalog(
        preferences: ClientPreferences = ClientPreferences(),
        skills: [String],
        extraTools: [String] = [],
        bots: [(name: String, summary: String?)] = []
    ) -> [MentionItem] {
        buildCatalog(
            preferences: preferences,
            skills: skills,
            extraTools: extraTools,
            botCandidates: bots.map { BotCandidate(name: $0.name, summary: $0.summary) }
        )
    }

    /// 构造 `@` 候选（支持为 Bot 标记禁用原因）：Bot → 能力 → 技能。
    /// 能力项用不了就不列：设置里关掉，或当前 Bot 关了对应工具组（苹果服务、记忆）
    /// - Parameter disabledToolGroups: 当前 Bot 关掉的工具组
    public static func buildCatalog(
        preferences: ClientPreferences = ClientPreferences(),
        skills: [String],
        extraTools: [String] = [],
        botCandidates: [BotCandidate],
        disabledToolGroups: Set<BotToolGroup> = []
    ) -> [MentionItem] {
        var items: [MentionItem] = []
        let appleEnabled = !disabledToolGroups.contains(.appleServices)

        for bot in botCandidates {
            items.append(
                MentionItem(
                    id: bot.id.isEmpty ? "bot:\(bot.name)" : "bot:\(bot.id)",
                    category: .bot,
                    title: bot.name,
                    subtitle: bot.summary ?? L("请它协作", "Collaborate with this Bot"),
                    symbol: "person.crop.circle",
                    keywords: ["bot", "协作", bot.name],
                    referenceName: bot.name,
                    agentHint: "与 Bot「\(bot.name)」协作（bot_message_send）",
                    disabledReason: bot.disabledReason
                )
            )
        }

        if appleEnabled, preferences.enableReminders {
            items.append(
                MentionItem(
                    id: "cap-reminders",
                    category: .tool,
                    title: L("提醒事项", "Reminders"),
                    subtitle: L("查看、新建或完成待办", "View, create, or complete reminders"),
                    symbol: "checklist",
                    keywords: ["reminders", "todo", "tx", "db", "待办", "提醒", "提醒事项"],
                    referenceName: "reminders",
                    agentHint: "使用 Apple 提醒事项工具（reminders_list / reminders_create / reminders_complete）"
                )
            )
        }
        if appleEnabled, preferences.enableCalendar {
            items.append(
                MentionItem(
                    id: "cap-calendar",
                    category: .tool,
                    title: L("日历", "Calendar"),
                    subtitle: L("查询或创建日程安排", "Query or create calendar events"),
                    symbol: "calendar",
                    keywords: ["calendar", "schedule", "event", "rl", "rc", "日程", "会议", "日历"],
                    referenceName: "calendar",
                    agentHint: "使用 Apple 日历工具（calendar_events_list / calendar_events_create）"
                )
            )
        }
        if appleEnabled, preferences.enableNotes {
            items.append(
                MentionItem(
                    id: "cap-notes",
                    category: .tool,
                    title: L("备忘录", "Notes"),
                    subtitle: L("搜索或新建备忘录", "Search or create Apple Notes"),
                    symbol: "note.text",
                    keywords: ["notes", "note", "bwl", "笔记", "备忘录"],
                    referenceName: "notes",
                    agentHint: "使用 Apple 备忘录工具（notes_search / notes_create）"
                )
            )
        }
        if appleEnabled, preferences.enableShortcuts {
            items.append(
                MentionItem(
                    id: "cap-shortcuts",
                    category: .tool,
                    title: L("快捷指令", "Shortcuts"),
                    subtitle: L("列出并运行本机快捷指令", "List and run Apple Shortcuts"),
                    symbol: "bolt.horizontal",
                    keywords: ["shortcuts", "kj", "kjzl", "自动化", "快捷指令"],
                    referenceName: "shortcuts",
                    agentHint: "使用 Apple 快捷指令工具（shortcuts_list / shortcuts_run）"
                )
            )
        }
        if !disabledToolGroups.contains(.memory) {
            items.append(
                MentionItem(
                    id: "cap-memory",
                    category: .tool,
                    title: L("记忆", "Memory"),
                    subtitle: L("检索或写入长期记忆", "Search or save long-term memory"),
                    symbol: "brain",
                    keywords: ["memory", "jy", "记住", "回忆", "记忆"],
                    referenceName: "memory",
                    agentHint: "使用 memory 工具"
                )
            )
        }

        var seenTools: Set<String> = ["reminders", "calendar", "notes", "shortcuts", "memory"]
        for tool in extraTools where seenTools.insert(tool).inserted {
            items.append(
                MentionItem(
                    id: "tool-\(tool)",
                    category: .tool,
                    title: tool,
                    subtitle: L("扩展工具", "MCP Tool"),
                    symbol: "wrench.and.screwdriver",
                    keywords: ["tool", "mcp", "工具", tool],
                    referenceName: tool,
                    agentHint: "使用工具 \(tool)"
                )
            )
        }

        var seenSkills = Set<String>()
        for skill in skills where !hiddenInternalSkills.contains(skill) && seenSkills.insert(skill).inserted {
            items.append(
                MentionItem(
                    id: "skill-\(skill)",
                    category: .skill,
                    title: skill,
                    subtitle: L("技能", "Skill"),
                    symbol: "wand.and.stars",
                    keywords: ["skill", "技能", skill],
                    referenceName: skill,
                    agentHint: "使用技能 \(skill)"
                )
            )
        }

        return items
    }
}

extension Array where Element == MentionItem {
    /// `@` 菜单可选位置：从 index（越界按循环折回）起沿 step 方向找第一个可用项（含起点）；全部不可用返回 nil
    public func availableMentionIndex(from index: Int, step: Int) -> Int? {
        guard !isEmpty else { return nil }
        let direction = step < 0 ? -1 : 1
        for offset in 0..<count {
            let candidate = ((index + offset * direction) % count + count) % count
            if !self[candidate].isDisabled { return candidate }
        }
        return nil
    }
}
