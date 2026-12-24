import Foundation

/// 异步子代理唤醒胶囊的展示模型（Mac 与 iOS 共用）：将服务端汇报文本提炼为简洁的单行胶囊摘要与详情弹窗标题，与跨 Bot 协作胶囊明确区分
public struct SubagentWakePresentation: Equatable, Sendable {
    /// 与项目现有子代理工具组（`BotToolGroup.subagents`）及终端入口对齐的 SF Symbol 图标名
    public static let symbolName = BotToolGroup.subagents.systemImage
    /// 服务端 `formatSubagentBoardReport` 写入的标准中文前缀
    private static let reportPrefix = "异步编码子代理"
    /// 汇报首行句尾需要剥离的标点集合
    private static let trailingPunctuation = CharacterSet(charactersIn: "。.")

    /// 从汇报首行解析出的子代理标识（合并唤醒或自定义文案时为 nil）
    public let subagentName: String?
    /// 胶囊内的前缀标签（如「子代理」/「Subagent」）
    public let pillLabel: String
    /// 胶囊内的单行摘要正文（去除冗长的「异步编码子代理 …（agent · cwd）」前缀）
    public let pillSummary: String
    /// 详情弹窗主标题（如「子代理汇报」/「Subagent Report」）
    public let detailTitle: String
    /// 详情弹窗副标题（解析出子代理标识时为该标识，否则为 nil）
    public let detailSubtitle: String?
    /// 标签与摘要之间的本地化分隔符
    public let separator: String

    /// 用于会话列表副标题与跨任务引用等单行纯文本场景的紧凑预览
    public var inlinePreview: String {
        guard !pillSummary.isEmpty else { return detailTitle }
        return "\(pillLabel)\(separator)\(pillSummary)"
    }

    /// 从异步子代理唤醒任务文本解析展示模型
    public static func parse(_ rawText: String, language: ResolvedLanguage? = nil) -> SubagentWakePresentation {
        let pick: (String, String) -> String = { zh, en in
            if let language { return language == .en ? en : zh }
            return L(zh, en)
        }
        let pillLabel = pick("子代理", "Subagent")
        let detailTitle = pick("子代理汇报", "Subagent Report")
        let separator = pick("：", ": ")

        let firstLine = rawText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        if let parsed = parseStandardReportLine(firstLine) {
            let summary = parsed.headline.isEmpty ? parsed.name : "\(parsed.name) · \(parsed.headline)"
            return SubagentWakePresentation(
                subagentName: parsed.name,
                pillLabel: pillLabel,
                pillSummary: summary,
                detailTitle: detailTitle,
                detailSubtitle: parsed.name,
                separator: separator
            )
        }

        let cleaned = cleanPlainLine(firstLine)
        return SubagentWakePresentation(
            subagentName: nil,
            pillLabel: pillLabel,
            pillSummary: cleaned,
            detailTitle: detailTitle,
            detailSubtitle: nil,
            separator: separator
        )
    }

    /// 解析 `异步编码子代理 \`<name>\`（<agent> · cwd: <cwd>）<headline>。` 首行格式
    private static func parseStandardReportLine(_ line: String) -> (name: String, headline: String)? {
        guard line.hasPrefix(Self.reportPrefix) else { return nil }
        var rest = line.dropFirst(Self.reportPrefix.count).drop { $0.isWhitespace }
        guard rest.first == "`" else { return nil }
        rest = rest.dropFirst()
        guard let closingTick = rest.firstIndex(of: "`") else { return nil }
        let name = String(rest[..<closingTick]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        rest = rest[rest.index(after: closingTick)...].drop { $0.isWhitespace }

        // 按匹配深度跳过紧随名称后的元数据括号段 `（agent · cwd: ...）` 或 `(...)`，避免 cwd 中嵌套括号误截断
        if let openChar = rest.first, openChar == "（" || openChar == "(" {
            let closeChar: Character = openChar == "（" ? "）" : ")"
            var depth = 0
            var cursor = rest.startIndex
            while cursor < rest.endIndex {
                let ch = rest[cursor]
                if ch == openChar {
                    depth += 1
                } else if ch == closeChar {
                    depth -= 1
                    if depth == 0 {
                        rest = rest[rest.index(after: cursor)...]
                        break
                    }
                }
                cursor = rest.index(after: cursor)
            }
        }

        let headline = cleanPlainLine(String(rest))
            .trimmingCharacters(in: Self.trailingPunctuation)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name: name, headline: headline)
    }

    /// 去除行内反引号并折叠连续空白，保持单行胶囊整洁可读
    private static func cleanPlainLine(_ line: String) -> String {
        line
            .replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

extension DispatchTask {
    /// 是否为异步子代理汇报触发的内部唤醒任务（服务端将单聊唤醒的 `senderBotId` 设为自身 `botId` 且 `fromBotId == nil`；正常跨 Bot 协作禁止发给自己）
    public var isSubagentWake: Bool {
        groupId == nil && fromBotId == nil && senderBotId == botId
    }
}
