import Foundation

/// 输入框 `@` 能力分类（可扩展：初期为上下文、技能、工具，后续可扩展文件/App/Bot 等）
public enum MentionCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case context
    case skill
    case tool

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .context: return "上下文"
        case .skill: return "技能"
        case .tool: return "工具"
        }
    }
}

/// 内置核心上下文动作标识（与 `@` 菜单绑定）
public enum ContextMentionAction: String, Codable, Sendable {
    case regionScreenshot
    case clipboard
    case selection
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

    /// 构造默认核心上下文 `@` 候选项 + 技能 + 工具列表
    public static func buildCatalog(
        features: EffectiveFeatures,
        skills: [String],
        tools: [String]
    ) -> [MentionItem] {
        var items: [MentionItem] = [
            MentionItem(
                id: "ctx-region-screenshot",
                category: .context,
                title: "框选截图",
                subtitle: "框选屏幕区域并自动 OCR 识别",
                symbol: "crop",
                keywords: ["screenshot", "ocr", "capture", "jt", "kx", "截图", "识别"],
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
            )
        ]

        var seenSkills = Set<String>()
        for skill in skills where seenSkills.insert(skill).inserted {
            items.append(
                MentionItem(
                    id: "skill-\(skill)",
                    category: .skill,
                    title: skill,
                    subtitle: "调用技能 \(skill)",
                    symbol: "wand.and.stars",
                    keywords: ["skill", "技能", skill],
                    referenceName: skill
                )
            )
        }

        var seenTools = Set<String>()
        for tool in tools where seenTools.insert(tool).inserted {
            items.append(
                MentionItem(
                    id: "tool-\(tool)",
                    category: .tool,
                    title: tool,
                    subtitle: "使用工具 / MCP \(tool)",
                    symbol: "wrench.and.screwdriver",
                    keywords: ["tool", "mcp", "工具", tool],
                    referenceName: tool
                )
            )
        }

        return items
    }
}
