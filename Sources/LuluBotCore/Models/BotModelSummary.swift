import Foundation

/// Bot 当前生效模型与思考等级的展示摘要（供对话列表、聊天页顶栏与悬停提示共用）
public struct BotModelSummary: Equatable, Hashable, Sendable {
    /// 精简可读模型名（已剥离网关路径前缀与方括号上下文后缀）
    public let displayName: String
    /// 原始有效模型 ID（保留完整路径与后缀，用于悬停提示与无障碍说明）
    public let rawModelId: String
    /// 生效的思考等级（仅当目标 Agent 支持且用户显式配置了合法等级时有值）
    public let effort: AgentEffort?

    public init(displayName: String, rawModelId: String, effort: AgentEffort?) {
        self.displayName = displayName
        self.rawModelId = rawModelId
        self.effort = effort
    }

    /// 完整辅助说明文案（用于 Mac 悬停提示与无障碍朗读）
    public var detailLabel: String {
        guard let effort else { return displayName }
        return "\(displayName) · \(effort.displayTitle)"
    }

    /// 常见模型词元规范化大小写映射表
    private static let canonicalTokens: [String: String] = [
        "gpt": "GPT",
        "deepseek": "DeepSeek",
        "gemini": "Gemini",
        "claude": "Claude",
        "sonnet": "Sonnet",
        "opus": "Opus",
        "haiku": "Haiku",
        "fable": "Fable",
        "flash": "Flash",
        "pro": "Pro",
        "lite": "Lite",
        "mini": "Mini",
        "nano": "Nano",
        "turbo": "Turbo",
        "ultra": "Ultra",
        "neon": "Neon",
        "astra": "Astra",
        "codex": "Codex",
        "qwen": "Qwen",
        "glm": "GLM",
        "kimi": "Kimi",
        "llama": "Llama",
        "mistral": "Mistral",
        "o1": "o1",
        "o3": "o3",
        "o4": "o4",
    ]

    /// 解析 Bot 当前生效模型摘要：优先使用显式 `bot.model`，未配置时回退运行时上报的 `reportedModel`
    public static func resolve(
        configuredModel: String?,
        reportedModel: String?,
        catalog: [AgentModelOption] = [],
        configuredEffort: String? = nil,
        supportsEffort: Bool = true
    ) -> BotModelSummary? {
        let configured = configuredModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reported = reportedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = !configured.isEmpty ? configured : reported
        guard !raw.isEmpty else { return nil }

        let effort: AgentEffort? = if supportsEffort,
            let rawEffort = configuredEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !rawEffort.isEmpty {
            AgentEffort(rawValue: rawEffort)
        } else {
            nil
        }

        // 若服务端探测目录提供了明确且可读的 label（且与原始 ID 不同），优先精简该 label；否则直接精简原始 ID
        let catalogLabel = catalog.first { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == raw }?
            .label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredSource: String
        if let catalogLabel, !catalogLabel.isEmpty, catalogLabel != raw {
            preferredSource = prettify(catalogLabel)
        } else {
            preferredSource = prettify(raw)
        }
        let display = preferredSource.isEmpty ? raw : preferredSource
        return BotModelSummary(displayName: display, rawModelId: raw, effort: effort)
    }

    /// 将模型 ID 或目录标题提炼为精简可读名（剥离路径前缀、方括号后缀与 8 位日期尾巴）
    public static func prettify(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // 目录 label 常带「· 厂商」后缀（如 "deepseek-flash · magpie"、"GPT-6.3 Astra · ChatGPT · Max"），只取首个分隔符前的模型名
        let modelOnly = trimmed.split(separator: "·", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = modelOnly.isEmpty ? trimmed : modelOnly

        // 仅取最后一段路径（如 tw/google/models/gemini-4-neon[1m] -> gemini-4-neon[1m]）
        var segment = source.split(separator: "/").last.map(String.init) ?? source
        segment = segment.replacing(/\[[^\]]+\]/, with: "")
        segment = segment.replacing(/:[^\/]+$/, with: "")
        segment = segment.replacing(/-(?:20\d{6})$/, with: "")
        segment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !segment.isEmpty else { return trimmed }

        // 已经是带空格的自然可读标题（如 "Gemini 4 Neon" / "Claude Sonnet 5.5"）时，仅做首尾清理返回
        if segment.contains(" ") {
            return segment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        let parts = segment.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return segment }

        var normalized: [String] = []
        normalized.reserveCapacity(parts.count)
        for part in parts {
            let lower = part.lowercased()
            if let canonical = Self.canonicalTokens[lower] {
                normalized.append(canonical)
            } else if part.allSatisfy({ $0.isNumber || $0 == "." }) {
                normalized.append(part)
            } else {
                normalized.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }

        // 合并常见版本写法：GPT + 6.3 -> GPT-6.3；纯整数相邻段（如 5 + 5）-> 5.5
        var merged: [String] = []
        merged.reserveCapacity(normalized.count)
        var index = 0
        while index < normalized.count {
            let current = normalized[index]
            if current == "GPT",
               index + 1 < normalized.count,
               normalized[index + 1].first?.isNumber == true {
                merged.append("GPT-\(normalized[index + 1])")
                index += 2
                continue
            }
            if current.allSatisfy(\.isNumber),
               index + 1 < normalized.count,
               normalized[index + 1].allSatisfy(\.isNumber) {
                merged.append("\(current).\(normalized[index + 1])")
                index += 2
                continue
            }
            merged.append(current)
            index += 1
        }
        return merged.joined(separator: " ")
    }
}

public extension AgentEffort {
    /// 思考等级仪表盘进度（0.0 = 关闭，1.0 = 最高），驱动仪表盘弧线与指针角度
    var gaugeProgress: Double {
        switch self {
        case .off, .none: return 0.0
        case .minimal: return 0.18
        case .low: return 0.32
        case .medium: return 0.52
        case .high: return 0.76
        case .xhigh: return 0.90
        case .max: return 1.0
        }
    }
}
