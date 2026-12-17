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
    }
}

/// 解析与过滤输入框 `@` 触发查询的纯逻辑工具
public enum MentionParser {
    /// 隐藏给用户看的内部系统技能名（如收件箱协议技能）
    public static let hiddenInternalSkills: Set<String> = [
        BotStore.retiredInboxSkillName
    ]

    /// 光标位于文本末尾时，解析正在输入的 `@query`（要求 `@` 在开头或紧跟空白字符）
    /// 返回 `(triggerRange, query)`，未处于 `@` 输入态时返回 nil
    public static func activeQuery(in text: String) -> (range: Range<String.Index>, query: String)? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }
        if atIndex > text.startIndex {
            let prev = text[text.index(before: atIndex)]
            if !prev.isWhitespace && !prev.isNewline {
                return nil
            }
        }
        let queryStart = text.index(after: atIndex)
        let query = String(text[queryStart...])
        // 一旦输入空格或换行即结束 @ 匹配
        if query.contains(where: { $0.isWhitespace || $0.isNewline }) {
            return nil
        }
        return (atIndex..<text.endIndex, query)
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
            let validLeading = index == text.startIndex || {
                let prev = text[text.index(before: index)]
                return prev.isWhitespace || prev.isNewline
            }()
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
        return ch.isWhitespace || ch.isNewline || trailingBoundaryPunctuation.contains(ch)
    }

    /// 按关键词模糊过滤候选项（空查询返回全部）
    public static func filter(_ items: [MentionItem], query: String) -> [MentionItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { item in
            if item.title.range(of: q, options: .caseInsensitive) != nil { return true }
            if item.subtitle.range(of: q, options: .caseInsensitive) != nil { return true }
            if item.referenceName.range(of: q, options: .caseInsensitive) != nil { return true }
            return item.keywords.contains { $0.range(of: q, options: .caseInsensitive) != nil }
        }
    }

    /// 构造 `@` 候选时的 Bot 描述
    public struct BotCandidate: Sendable {
        public let name: String
        public let summary: String?
        public let disabledReason: String?

        public init(name: String, summary: String?, disabledReason: String? = nil) {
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
    /// 能力项用不了就不列：设置里关掉，或当前 Bot 关了对应工具组（Apple 服务、记忆）
    /// - Parameter disabledToolGroups: 当前 Bot 关掉的工具组（群聊传空）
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
                    id: "bot-\(bot.name)",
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
