import Foundation

/// 输入框 `@` 分类：上下文、工具、技能、Bot（后续扩展都放在这里）
public enum MentionCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case context
    case tool
    case skill
    case bot

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .context: return "上下文"
        case .skill: return "技能"
        case .tool: return "工具"
        case .bot: return "Bot"
        }
    }
}

/// 内置核心上下文动作标识（与 `@` 菜单绑定）
public enum ContextMentionAction: String, Codable, Sendable {
    case regionScreenshot
    case clipboard
    case selection
    case calendarToday
    case remindersPending
}

/// 输入框 `@` 能力菜单的单条候选项
public struct MentionItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let category: MentionCategory
    public let title: String
    public let subtitle: String
    public let symbol: String
    /// 搜索匹配的关键词列表（支持中英文与拼音首字母）
    public let keywords: [String]
    /// 上下文动作（仅 `.context` 项有值）
    public let contextAction: ContextMentionAction?
    /// 选中后作为结构化能力标签附加的名称（如 skill 名或 tool 名）
    public let referenceName: String?
    /// 能力是否当前可用（受权限或开关门控）
    public let isAvailable: Bool
    public let unavailableReason: String?

    public init(
        id: String,
        category: MentionCategory,
        title: String,
        subtitle: String,
        symbol: String,
        keywords: [String] = [],
        contextAction: ContextMentionAction? = nil,
        referenceName: String? = nil,
        isAvailable: Bool = true,
        unavailableReason: String? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.keywords = keywords
        self.contextAction = contextAction
        self.referenceName = referenceName
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
    }
}

/// 解析与过滤输入框 `@` 触发查询的纯逻辑工具
public enum MentionParser {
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

    /// 从文本中提取已识别的能力/Bot 引用（按出现顺序去重）
    public static func extractMentions(in text: String, catalog: [MentionItem]) -> [MentionItem] {
        let refItems = catalog.filter { $0.referenceName != nil }
        let byName = Dictionary(refItems.compactMap { item in item.referenceName.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
        let ranges = findInlineMentions(in: text, knownNames: Array(byName.keys), matchUnknown: false)
        var seen = Set<String>()
        var matched: [MentionItem] = []
        for range in ranges {
            let name = String(text[text.index(after: range.lowerBound)..<range.upperBound])
            if let item = byName[name], seen.insert(item.id).inserted {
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
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { item in
            if item.title.lowercased().contains(q) { return true }
            if item.subtitle.lowercased().contains(q) { return true }
            if let ref = item.referenceName?.lowercased(), ref.contains(q) { return true }
            return item.keywords.contains { $0.lowercased().contains(q) }
        }
    }

    /// 构造 `@` 候选：上下文 → 工具 → 技能 → Bot（bots 为可协作的其他 Bot：名字与简介）
    public static func buildCatalog(
        features: EffectiveFeatures,
        skills: [String],
        tools: [String],
        bots: [(name: String, summary: String?)] = []
    ) -> [MentionItem] {
        var items: [MentionItem] = [
            MentionItem(
                id: "ctx-region-screenshot",
                category: .context,
                title: "框选截图",
                subtitle: "框选屏幕区域，截图交给 Agent",
                symbol: "crop",
                keywords: ["screenshot", "capture", "jt", "kx", "截图"],
                contextAction: .regionScreenshot,
                isAvailable: features.screenshot.isActive,
                unavailableReason: features.screenshot.unavailableReason
            ),
            MentionItem(
                id: "ctx-clipboard",
                category: .context,
                title: "剪贴板",
                subtitle: "读入剪贴板中的文字、图片或文件",
                symbol: "doc.on.clipboard",
                keywords: ["clipboard", "paste", "jtb", "粘贴", "图片", "文件", "文字"],
                contextAction: .clipboard,
                isAvailable: features.attachments.isActive,
                unavailableReason: features.attachments.unavailableReason
            ),
            MentionItem(
                id: "ctx-selection",
                category: .context,
                title: "选中文本",
                subtitle: "读取当前前台 App 选中的文字",
                symbol: "text.quote",
                keywords: ["selection", "selected", "xz", "划词", "选区", "文字"],
                contextAction: .selection,
                isAvailable: features.selectionCapture.isActive,
                unavailableReason: features.selectionCapture.unavailableReason
            ),
            MentionItem(
                id: "ctx-reminders-pending",
                category: .context,
                title: "待办提醒",
                subtitle: "附上 Apple 提醒事项中未完成的待办",
                symbol: "checklist",
                keywords: ["reminders", "todo", "tx", "db", "提醒", "提醒事项", "待办"],
                contextAction: .remindersPending,
                isAvailable: features.reminders.isActive || features.reminders.blockingPermission == .reminders,
                unavailableReason: features.reminders.isActive ? nil : "在设置中已关闭提醒事项"
            ),
            MentionItem(
                id: "ctx-calendar-today",
                category: .context,
                title: "近期日程",
                subtitle: "附上 Apple 日历今明两天的日程安排",
                symbol: "calendar",
                keywords: ["calendar", "schedule", "event", "rl", "rc", "日历", "日程", "会议"],
                contextAction: .calendarToday,
                isAvailable: features.calendar.isActive || features.calendar.blockingPermission == .calendars,
                unavailableReason: features.calendar.isActive ? nil : "在设置中已关闭日历"
            )
        ]

        var seenTools = Set<String>()
        for tool in tools where seenTools.insert(tool).inserted {
            items.append(
                MentionItem(
                    id: "tool-\(tool)",
                    category: .tool,
                    title: tool,
                    subtitle: "MCP 工具",
                    symbol: "wrench.and.screwdriver",
                    keywords: ["tool", "mcp", "工具", tool],
                    referenceName: tool
                )
            )
        }

        var seenSkills = Set<String>()
        for skill in skills where seenSkills.insert(skill).inserted {
            items.append(
                MentionItem(
                    id: "skill-\(skill)",
                    category: .skill,
                    title: skill,
                    subtitle: "技能",
                    symbol: "wand.and.stars",
                    keywords: ["skill", "技能", skill],
                    referenceName: skill
                )
            )
        }

        for bot in bots {
            items.append(
                MentionItem(
                    id: "bot-\(bot.name)",
                    category: .bot,
                    title: bot.name,
                    subtitle: bot.summary ?? "请它协作",
                    symbol: "person.crop.circle",
                    keywords: ["bot", "协作", bot.name],
                    referenceName: bot.name
                )
            )
        }

        return items
    }
}
