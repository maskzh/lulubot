// 仅 App 使用，Linux 不可用
#if canImport(Darwin)
import Foundation

/// 文本中识别出的可交互实体（预留扩展点，后续可按需增加日期、工单号等）
public struct TextEntity: Equatable, Sendable {
    /// 实体类型与规范化后的目标值
    public enum Kind: Equatable, Sendable {
        /// 网页链接（http://、https://、www.）
        case webURL(URL)
        /// 本地文件或目录路径（已规范化为 file:// URL）
        case localFile(URL)
    }

    /// 在原文中的 UTF-16 区间
    public let range: NSRange
    /// 识别出的实体类型与目标
    public let kind: Kind

    public init(range: NSRange, kind: Kind) {
        self.range = range
        self.kind = kind
    }

    /// 实体对应的规范化打开链接
    public var url: URL? {
        switch kind {
        case .webURL(let url), .localFile(let url):
            return url
        }
    }
}

/// 轻量文本实体识别器：负责网页链接与本地文件路径识别（纯 Foundation，无 UI 依赖，可在后台线程调用）
public enum TextEntityDetector {
    /// 启用的实体检测类型（便于后续扩展日期等新实体）
    public struct Options: OptionSet, Sendable {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        /// 网页链接（http://、https://、www.）
        public static let webURL = Options(rawValue: 1 << 0)
        /// 本地文件路径（file://、~/...、/绝对路径）
        public static let localFile = Options(rawValue: 1 << 1)
        /// 默认启用全部已支持的实体类型
        public static let all: Options = [.webURL, .localFile]
    }

    /// 复用系统 NSDataDetector 识别网页链接
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// 本地路径候选正则：匹配 file://...、~/... 或两段以上 /绝对路径（排除空白、引号、尖括号与全角中文标点）
    private static let localPathRegex = try? NSRegularExpression(
        pattern: #"(?:file://[^\s<>\"'，。！？；：“”‘’（）【】《》「」『』、…—]+|~/[^\s<>\"'，。！？；：“”‘’（）【】《》「」『』、…—]+|/(?:[^\s/<>\"'，。！？；：“”‘’（）【】《》「」『』、…—]+/)+[^\s/<>\"'，。！？；：“”‘’（）【】《》「」『』、…—]+)"#
    )

    /// 路径末尾行号 / 列号后缀正则：匹配 :12、:12:5、#L12、#L12-L20、#L12-20
    private static let lineSuffixRegex = try? NSRegularExpression(
        pattern: #"(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)$"#
    )

    /// 无条件从实体末尾剥离的常见标点集合
    private static let trailingTrimPunctuation: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "\"", "'", "<", ">",
        "。", "，", "、", "；", "：", "！", "？", "”", "’",
        "）", "】", "》", "」", "』"
    ]

    /// 末尾需按成对平衡规则剥离的右括号与对应左括号映射
    private static let closingToOpeningBracket: [Character: Character] = [
        ")": "(",
        "]": "[",
        "}": "{"
    ]

    /// 本地路径允许紧邻的前置标点字符（行首与空白之外）
    private static let allowedLeadingPunctuation: Set<Character> = [
        "(", "[", "{", "<", "\"", "'", "`", ":", "=", ",", ";",
        "（", "【", "《", "「", "『", "、", "，", "：", "；", "。", "！", "？", "“", "‘", "—"
    ]

    /// 识别文本中的所有可交互实体，按位置升序排列且互不重叠
    /// - Parameter homeDirectory: 展开 `~/` 时使用的主目录（远程模式传 server 主目录，nil 时按本机展开）
    public static func detect(in text: String, options: Options = .all, homeDirectory: String? = nil) -> [TextEntity] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        var entities: [TextEntity] = []
        var occupiedRanges: [NSRange] = []

        if options.contains(.webURL) {
            for match in linkDetector?.matches(in: text, range: fullRange) ?? [] {
                let raw = ns.substring(with: match.range)
                let lower = raw.lowercased()
                guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www."),
                      let detectedURL = match.url else { continue }

                let trimmed = trimTrailingPunctuation(raw)
                guard !trimmed.isEmpty else { continue }
                let trimmedLength = (trimmed as NSString).length
                let entityRange = NSRange(location: match.range.location, length: trimmedLength)

                let finalURL: URL
                if trimmed == raw {
                    finalURL = detectedURL
                } else {
                    let scheme = detectedURL.scheme ?? "https"
                    let candidate = trimmed.lowercased().hasPrefix("www.") ? "\(scheme)://\(trimmed)" : trimmed
                    finalURL = URL(string: candidate) ?? detectedURL
                }

                entities.append(TextEntity(range: entityRange, kind: .webURL(finalURL)))
                occupiedRanges.append(entityRange)
            }
        }

        if options.contains(.localFile), let regex = localPathRegex {
            for match in regex.matches(in: text, range: fullRange) {
                let candidateRange = match.range
                // 已匹配为网页链接的区间不再被路径规则重复匹配
                if overlapsAny(candidateRange, in: occupiedRanges) { continue }
                guard hasValidLeadingBoundary(in: ns, at: candidateRange.location) else { continue }

                let raw = ns.substring(with: candidateRange)
                let trimmed = trimTrailingPunctuation(raw)
                guard !trimmed.isEmpty,
                      let fileURL = resolveLocalFileURL(from: trimmed, requireMultiSegmentAbsolute: true, homeDirectory: homeDirectory) else {
                    continue
                }

                let entityRange = NSRange(location: candidateRange.location, length: (trimmed as NSString).length)
                if overlapsAny(entityRange, in: occupiedRanges) { continue }

                entities.append(TextEntity(range: entityRange, kind: .localFile(fileURL)))
                occupiedRanges.append(entityRange)
            }
        }

        return entities.sorted { $0.range.location < $1.range.location }
    }

    /// 识别单段文本（如行内代码）是否整体为 URL 或本地路径，返回规范化 URL
    public static func detectStandaloneURL(in text: String, homeDirectory: String? = nil) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let entities = detect(in: trimmed, homeDirectory: homeDirectory)
        guard entities.count == 1,
              let entity = entities.first,
              entity.range.location == 0,
              entity.range.length == (trimmed as NSString).length else {
            return nil
        }
        return entity.url
    }

    /// 规范化 Markdown 显式链接目标：支持 file://、~/...、/绝对路径（含行号后缀）与常规 URL
    public static func normalizeLinkDestination(_ destination: String, homeDirectory: String? = nil) -> URL? {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("file://") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/") {
            return resolveLocalFileURL(from: trimmed, requireMultiSegmentAbsolute: false, homeDirectory: homeDirectory)
        }
        return URL(string: trimmed)
    }

    /// 展开 `~` / `~/...` 路径：提供 `homeDirectory` 时按远程 server 主目录展开，否则回退本机主目录
    public static func expandTildePath(_ path: String, homeDirectory: String? = nil) -> String {
        if let homeDirectory, !homeDirectory.isEmpty, path == "~" || path.hasPrefix("~/") {
            let normalizedHome = homeDirectory.count > 1 && homeDirectory.hasSuffix("/")
                ? String(homeDirectory.dropLast())
                : homeDirectory
            return normalizedHome + path.dropFirst()
        }
        return (path as NSString).expandingTildeInPath
    }

    /// 将纯文本标注为带 `.link` 的 AttributedString
    /// - Parameters:
    ///   - text: 原始纯文本
    ///   - options: 启用的实体检测类型
    ///   - homeDirectory: 展开 `~/` 时使用的主目录（远程模式传 server 主目录，nil 时按本机展开）
    ///   - applyBase: 对所有分段应用的基础样式（例如 Markdown 的 inlinePresentationIntent）
    ///   - applyEntity: 对识别出的实体片段应用的附加样式（默认已设置 `.link`，可按需定制颜色或下划线）
    public static func annotate(
        _ text: String,
        options: Options = .all,
        homeDirectory: String? = nil,
        applyBase: (inout AttributedString) -> Void = { _ in },
        applyEntity: (TextEntity, inout AttributedString) -> Void = { _, _ in }
    ) -> AttributedString {
        guard !text.isEmpty else { return AttributedString() }
        let entities = detect(in: text, options: options, homeDirectory: homeDirectory)
        if entities.isEmpty {
            var piece = AttributedString(text)
            applyBase(&piece)
            return piece
        }

        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0

        for entity in entities {
            if entity.range.location > cursor {
                var plain = AttributedString(ns.substring(with: NSRange(location: cursor, length: entity.range.location - cursor)))
                applyBase(&plain)
                result += plain
            }

            var piece = AttributedString(ns.substring(with: entity.range))
            applyBase(&piece)
            if let url = entity.url {
                piece.link = url
            }
            applyEntity(entity, &piece)
            result += piece

            cursor = entity.range.location + entity.range.length
        }

        if cursor < ns.length {
            var tail = AttributedString(ns.substring(from: cursor))
            applyBase(&tail)
            result += tail
        }

        return result
    }

    // MARK: - 内部规则辅助

    /// 检查候选路径起始位置前一个字符是否为合法边界（行首、空白或常见左括号/引导标点，避免紧邻字母数字）
    private static func hasValidLeadingBoundary(in ns: NSString, at location: Int) -> Bool {
        guard location > 0 else { return true }
        let prevRange = ns.rangeOfComposedCharacterSequence(at: location - 1)
        guard let ch = ns.substring(with: prevRange).first else { return true }
        if ch.isWhitespace || ch.isNewline { return true }
        return allowedLeadingPunctuation.contains(ch)
    }

    /// 判断区间是否与已有已占用区间存在重叠
    private static func overlapsAny(_ range: NSRange, in occupied: [NSRange]) -> Bool {
        occupied.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// 剥离实体末尾的常见标点与不成对右括号
    private static func trimTrailingPunctuation(_ raw: String) -> String {
        var current = raw
        while let last = current.last {
            if trailingTrimPunctuation.contains(last) {
                current.removeLast()
                continue
            }
            if let opening = closingToOpeningBracket[last] {
                let openCount = current.filter { $0 == opening }.count
                let closeCount = current.filter { $0 == last }.count
                if closeCount > openCount {
                    current.removeLast()
                    continue
                }
            }
            break
        }
        return current
    }

    /// 剥离路径末尾的 `:行号` / `:行:列` / `#L行号` 后缀
    private static func stripLineSuffix(from path: String) -> String {
        guard let regex = lineSuffixRegex else { return path }
        let ns = path as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: path, range: range), match.range.location > 0 else {
            return path
        }
        return ns.substring(to: match.range.location)
    }

    /// 将本地路径文本规范化为 `file://` URL（零磁盘 I/O）
    private static func resolveLocalFileURL(
        from raw: String,
        requireMultiSegmentAbsolute: Bool,
        homeDirectory: String? = nil
    ) -> URL? {
        let stripped = stripLineSuffix(from: raw)
        guard !stripped.isEmpty else { return nil }
        let lower = stripped.lowercased()

        if lower.hasPrefix("file://") {
            if let parsed = URL(string: stripped), parsed.isFileURL, !parsed.path.isEmpty {
                return URL(fileURLWithPath: parsed.path).standardizedFileURL
            }
            // 兜底：处理含未转义中文或特殊字符的 file:// 路径
            let afterScheme = String(stripped.dropFirst("file://".count))
            let rawPath = afterScheme.lowercased().hasPrefix("localhost/")
                ? String(afterScheme.dropFirst("localhost".count))
                : afterScheme
            guard rawPath.hasPrefix("/") else { return nil }
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            return URL(fileURLWithPath: decoded).standardizedFileURL
        }

        if stripped.hasPrefix("~/") {
            let suffix = String(stripped.dropFirst(2))
            guard !suffix.isEmpty, suffix.contains(where: isMeaningfulPathCharacter) else { return nil }
            let expanded = expandTildePath(stripped, homeDirectory: homeDirectory)
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }

        if stripped.hasPrefix("/") {
            guard !stripped.hasPrefix("//") else { return nil }
            let segments = stripped.split(separator: "/", omittingEmptySubsequences: true)
            if requireMultiSegmentAbsolute {
                guard segments.count >= 2 else { return nil }
            } else {
                guard !segments.isEmpty else { return nil }
            }
            // 要求每一段都包含至少一个有效路径字符，排除纯标点段（如 /--/--）
            guard segments.allSatisfy({ $0.contains(where: isMeaningfulPathCharacter) }) else { return nil }
            return URL(fileURLWithPath: stripped).standardizedFileURL
        }

        return nil
    }

    /// 判断字符是否为有意义的路径内容字符（字母、数字、下划线或非 ASCII 字符如中文）
    private static func isMeaningfulPathCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || !ch.isASCII
    }
}
#endif
