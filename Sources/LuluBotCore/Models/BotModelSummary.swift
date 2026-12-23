import Foundation

/// 模型厂商（用于在模型标签前展示厂商品牌图标，未知厂商不展示图标）
public enum ModelProvider: String, Equatable, Hashable, Sendable {
    case google
    case deepseek
    case openai
    case anthropic
    case unknown

    /// 从原始模型 ID（含网关路径前缀）推断模型厂商
    public static func detect(from rawModelId: String) -> ModelProvider {
        let lower = rawModelId.lowercased()
        if lower.contains("deepseek") { return .deepseek }
        if lower.contains("gemini") || lower.contains("google") { return .google }
        if lower.contains("claude") || lower.contains("sonnet") || lower.contains("opus")
            || lower.contains("haiku") || lower.contains("anthropic") {
            return .anthropic
        }
        if lower.contains("gpt") || lower.contains("openai") || lower.contains("codex")
            || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
            || lower.contains("/o1") || lower.contains("/o3") || lower.contains("/o4") {
            return .openai
        }
        return .unknown
    }

    /// 厂商展示名（用于悬停提示与无障碍朗读，补全模型微标签里省去的厂商前缀）
    public var displayTitle: String? {
        switch self {
        case .google: return "Gemini"
        case .deepseek: return "DeepSeek"
        case .openai: return "OpenAI"
        case .anthropic: return "Claude"
        case .unknown: return nil
        }
    }
}

/// Bot 当前生效模型与思考等级的展示摘要（供对话列表、聊天页顶栏与悬停提示共用）
public struct BotModelSummary: Equatable, Hashable, Sendable {
    /// 精简可读模型名（已剥离网关路径前缀、方括号上下文后缀与厂商词，由前置厂商图标表达）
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

    /// 模型所属厂商（驱动模型标签前的厂商图标）
    public var provider: ModelProvider {
        ModelProvider.detect(from: rawModelId)
    }

    /// 完整辅助说明文案（用于 Mac 悬停提示与无障碍朗读；微标签已靠厂商图标省去厂商前缀，这里补回）
    public var detailLabel: String {
        let fullName = provider.displayTitle.map { "\($0) \(displayName)" } ?? displayName
        guard let effort else { return fullName }
        return "\(fullName) · \(effort.displayTitle)"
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

        // 若服务端探测目录提供了明确且可读的 label（且与原始 ID 不同），优先精简该 label；否则直接精简原始 ID
        let catalogLabel = catalog.first { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == raw }?
            .label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDisplaySource: String
        if let catalogLabel, !catalogLabel.isEmpty, catalogLabel != raw {
            rawDisplaySource = catalogLabel
        } else {
            rawDisplaySource = raw
        }

        // AGY 等 Agent 会将思考等级直接嵌在模型名/ID 末尾（如 "Gemini Neon (High)" / "gemini-4-neon-xhigh"），
        // 在未显式配置独立 effort（或 Agent 本身不支持独立 effort 开关）时提取为统一思考等级图标展示
        let extractedFromSource = extractEmbeddedEffort(from: rawDisplaySource)
        let embeddedEffort = extractedFromSource.effort ?? extractEmbeddedEffort(from: raw).effort

        let effort: AgentEffort? = if supportsEffort,
            let rawEffort = configuredEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !rawEffort.isEmpty,
            let parsed = AgentEffort(rawValue: rawEffort) {
            parsed
        } else {
            embeddedEffort
        }

        let preferredSource = prettify(extractedFromSource.cleaned)
        let display = preferredSource.isEmpty ? raw : preferredSource
        return BotModelSummary(displayName: display, rawModelId: raw, effort: effort)
    }

    /// 从模型标题或 ID 末尾提取内嵌思考等级（如 "(High)" / "(XHigh)" / "-high"），并返回剥离后缀后的纯净模型名
    public static func extractEmbeddedEffort(from raw: String) -> (cleaned: String, effort: AgentEffort?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }

        let modelOnly = trimmed.split(separator: "·", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = modelOnly.isEmpty ? trimmed : modelOnly

        // 1. 优先识别末尾括号形式的思考等级：如 "Gemini Neon (High)" / "Gemini Helium (XHigh)"
        if let match = source.firstMatch(of: /\s*\(([A-Za-z]+)\)\s*$/) {
            let token = String(match.1).lowercased()
            if let parsed = AgentEffort(rawValue: token) {
                let prefix = String(source[..<match.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    return (prefix, parsed)
                }
            }
        }

        // 2. 兼容无空格模型 ID 末尾的连字符/下划线等级后缀：如 "gemini-4-neon-high" / "gemini-4-neon-xhigh"
        // 避开 max/none/off 以免误伤模型系列名（如 Qwen-Max）
        let suffixEfforts: Set<AgentEffort> = [.minimal, .low, .medium, .high, .xhigh]
        let lastSegment = source.split(separator: "/").last.map(String.init) ?? source
        let strippedSegment = lastSegment
            .replacing(/\[[^\]]+\]/, with: "")
            .replacing(/:[^\/]+$/, with: "")
            .replacing(/-(?:20\d{6})$/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !strippedSegment.contains(" "),
           let match = strippedSegment.firstMatch(of: /[-_]([A-Za-z]+)$/),
           let parsed = AgentEffort(rawValue: String(match.1).lowercased()),
           suffixEfforts.contains(parsed) {
            let prefix = String(strippedSegment[..<match.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, prefix.contains(where: \.isLetter) {
                return (prefix, parsed)
            }
        }

        return (source, nil)
    }

    /// 将模型 ID 或目录标题提炼为精简可读名（剥离路径前缀、方括号后缀与 8 位日期尾巴）
    public static func prettify(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // 目录 label 常带「· 厂商」后缀（如 "deepseek-flash · magpie"、"GPT-6.3 Astra · ChatGPT · Max"），并剥离内嵌思考等级后缀
        let source = extractEmbeddedEffort(from: trimmed).cleaned
        guard !source.isEmpty else { return "" }

        // 仅取最后一段路径（如 tw/google/models/gemini-4-neon[1m] -> gemini-4-neon[1m]）
        var segment = source.split(separator: "/").last.map(String.init) ?? source
        segment = segment.replacing(/\[[^\]]+\]/, with: "")
        segment = segment.replacing(/:[^\/]+$/, with: "")
        segment = segment.replacing(/-(?:20\d{6})$/, with: "")
        segment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !segment.isEmpty else { return trimmed }

        // 带空格的自然可读标题（如 "Gemini 4 Neon" / "Claude Sonnet 5.5"）直接按空格切词，其余按连字符/下划线切词
        let parts: [String]
        if segment.contains(" ") {
            parts = segment.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            parts = segment.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init).filter { !$0.isEmpty }
        }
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
            // 带 V 前缀的版本号相邻段（如 V4 + 1）合并为 V4.1
            if let letter = current.first, letter == "V" || letter == "v",
               current.dropFirst().allSatisfy(\.isNumber), !current.dropFirst().isEmpty,
               index + 1 < normalized.count,
               normalized[index + 1].allSatisfy(\.isNumber) {
                merged.append("V\(current.dropFirst()).\(normalized[index + 1])")
                index += 2
                continue
            }
            merged.append(current)
            index += 1
        }
        return compact(merged).joined(separator: " ")
    }

    /// 进一步精简词元：去掉上下文标注、厂商名与版本号，只留模型代号（如 "Neon"、"Astra"、"Flash"、"Sonnet"）；无代号时退回保留版本号
    private static func compact(_ tokens: [String]) -> [String] {
        // 已有厂商图标时可直接去掉的模型名前缀词
        let vendorPrefixTokens: Set<String> = ["claude", "gemini", "ds", "deepseek", "openai"]
        var result = tokens.filter { token in
            // 去掉 "(1M)" 这类上下文窗口标注
            if token.wholeMatch(of: /\(\d+[kmKM]\)/) != nil { return false }
            return true
        }
        guard !result.isEmpty else { return tokens }
        // GPT-6.3 -> 6.3（保留独立 "GPT" 本身）
        if let first = result.first, first.hasPrefix("GPT-"), first.count > 4 {
            result[0] = String(first.dropFirst(4))
        }
        // 多词模型名去掉开头的厂商关键词；单词模型名保持原样避免变成空名
        if result.count > 1, let first = result.first, vendorPrefixTokens.contains(first.lowercased()) {
            result.removeFirst()
        }
        // 版本号前的 V 前缀（如 V4.1 -> 4.1）
        if let first = result.first, first.count > 1, first.first == "V", first.dropFirst().first?.isNumber == true {
            result[0] = String(first.dropFirst())
        }
        // 统一为「版本 + 模型名」顺序（如 Opus 5.5 -> 5.5 Opus）
        if result.count > 1,
           let versionIndex = result.firstIndex(where: { $0.contains(where: \.isNumber) }),
           versionIndex > 0 {
            let version = result.remove(at: versionIndex)
            result.insert(version, at: 0)
        }
        // 版本号由前置厂商图标与代号区分，去掉中间的版本号只留模型名（如 4 Neon -> Neon、6.3 Astra -> Astra）；无模型名时保留版本号
        if result.count > 1 {
            let named = result.filter { !$0.contains(where: \.isNumber) }
            if !named.isEmpty { result = named }
        }
        return result.isEmpty ? tokens : result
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
