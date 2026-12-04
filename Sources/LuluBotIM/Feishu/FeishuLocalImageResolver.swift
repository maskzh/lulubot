import Foundation
import LuluBotCore

/// 飞书本地图片路径识别、Markdown 改写与 A2UI Surface 图片解析工具
public enum FeishuLocalImageResolver {
    /// 飞书 IM 图片上传接口支持的单文件最大字节数（官方文档上限 10MB）
    public static let maxUploadImageBytes = 10 * 1024 * 1024

    /// 飞书 IM 图片上传接口支持的文件扩展名与 MIME 类型映射
    public static let supportedImageMimeTypes: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "bmp": "image/bmp",
        "ico": "image/x-icon",
        "tif": "image/tiff",
        "tiff": "image/tiff"
    ]

    /// 飞书已上传图片 key 前缀
    private static let feishuImageKeyPrefix = "img_"
    /// 本地 file URL 协议前缀
    private static let fileSchemePrefix = "file://"
    /// HTTP 协议前缀
    private static let httpSchemePrefix = "http://"
    /// HTTPS 协议前缀
    private static let httpsSchemePrefix = "https://"

    /// 根据文件扩展名返回上传所需的 MIME 类型；不支持的格式返回 nil
    public static func mimeType(for fileURL: URL) -> String? {
        let ext = fileURL.pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return supportedImageMimeTypes[ext]
    }

    /// 将 Markdown 或 A2UI 中的图片地址解析为本地文件 URL；远程 URL、飞书 img_key 或相对路径返回 nil
    public static func localFileURL(from rawDestination: String) -> URL? {
        let trimmed = rawDestination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix(httpSchemePrefix)
            || lowered.hasPrefix(httpsSchemePrefix)
            || lowered.hasPrefix(feishuImageKeyPrefix) {
            return nil
        }

        if lowered.hasPrefix(fileSchemePrefix) {
            if let parsed = URL(string: trimmed), parsed.isFileURL, !parsed.path.isEmpty {
                return parsed.standardizedFileURL
            }
            // 兼容未做百分号编码的 file:///path/含空格或中文.png
            var remainder = String(trimmed.dropFirst(fileSchemePrefix.count))
            if remainder.lowercased().hasPrefix("localhost/") {
                remainder = String(remainder.dropFirst("localhost".count))
            }
            guard remainder.hasPrefix("/") else { return nil }
            let decoded = remainder.removingPercentEncoding ?? remainder
            return URL(fileURLWithPath: decoded).standardizedFileURL
        }

        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }

        if trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }

        return nil
    }

    /// 扫描 Markdown 中的本地图片语法并上传替换为飞书 image_key（忽略代码块/行内代码、去重上传、失败降级保留原文）
    public static func resolveMarkdownImages(
        in markdown: String,
        upload: @Sendable (URL) async throws -> String
    ) async -> String {
        let matches = scanMarkdownImageMatches(in: markdown)
        guard !matches.isEmpty else { return markdown }

        var uploadCache: [String: String?] = [:]
        var replacements: [(range: Range<String.Index>, replacement: String)] = []
        replacements.reserveCapacity(matches.count)

        for match in matches {
            guard let fileURL = localFileURL(from: match.destination) else { continue }
            let cacheKey = fileURL.standardizedFileURL.path
            let resolvedKey: String?
            if let cached = uploadCache[cacheKey] {
                resolvedKey = cached
            } else if FileManager.default.fileExists(atPath: cacheKey) {
                let uploaded = try? await upload(fileURL)
                let valid = (uploaded?.isEmpty == false) ? uploaded : nil
                uploadCache[cacheKey] = valid
                resolvedKey = valid
            } else {
                uploadCache[cacheKey] = nil
                resolvedKey = nil
            }

            if let imageKey = resolvedKey {
                replacements.append((range: match.targetRange, replacement: imageKey))
            }
        }

        guard !replacements.isEmpty else { return markdown }
        var rewritten = markdown
        for item in replacements.reversed() {
            rewritten.replaceSubrange(item.range, with: item.replacement)
        }
        return rewritten
    }

    /// 解析 A2UI BotSurface 中所有 Image 组件的本地路径并上传，返回「原始 url -> image_key」映射
    public static func resolveSurfaceImageKeys(
        for surface: BotSurface,
        upload: @Sendable (URL) async throws -> String
    ) async -> [String: String] {
        let rawURLs = A2UIFeishuTranslator.extractImageURLs(from: surface)
        guard !rawURLs.isEmpty else { return [:] }

        var uploadCache: [String: String?] = [:]
        var resolvedByRawURL: [String: String] = [:]

        for rawURL in rawURLs {
            if resolvedByRawURL[rawURL] != nil { continue }
            guard let fileURL = localFileURL(from: rawURL) else { continue }
            let cacheKey = fileURL.standardizedFileURL.path

            let resolvedKey: String?
            if let cached = uploadCache[cacheKey] {
                resolvedKey = cached
            } else if FileManager.default.fileExists(atPath: cacheKey) {
                let uploaded = try? await upload(fileURL)
                let valid = (uploaded?.isEmpty == false) ? uploaded : nil
                uploadCache[cacheKey] = valid
                resolvedKey = valid
            } else {
                uploadCache[cacheKey] = nil
                resolvedKey = nil
            }

            if let imageKey = resolvedKey {
                resolvedByRawURL[rawURL] = imageKey
            }
        }

        return resolvedByRawURL
    }

    // MARK: - Markdown 词法扫描（跳过围栏代码块与行内代码）

    private struct MarkdownImageMatch {
        /// `(...)` 内需替换掉的目标区间（含可选的 `<...>` 包裹与可选 title）
        let targetRange: Range<String.Index>
        /// 解析出的纯目标地址（已剥离 `<...>` 与 title）
        let destination: String
    }

    private static func scanMarkdownImageMatches(in markdown: String) -> [MarkdownImageMatch] {
        var matches: [MarkdownImageMatch] = []
        var index = markdown.startIndex
        var atLineStart = true
        var activeFenceChar: Character?
        var activeFenceLength = 0

        while index < markdown.endIndex {
            // 行首检测围栏代码块（``` 或 ~~~，允许最多 3 个前导空格）
            if atLineStart {
                if let fence = parseFenceHeader(in: markdown, from: index) {
                    if let currentChar = activeFenceChar {
                        if fence.char == currentChar, fence.length >= activeFenceLength, fence.isClosingOnly {
                            activeFenceChar = nil
                            activeFenceLength = 0
                        }
                    } else {
                        activeFenceChar = fence.char
                        activeFenceLength = fence.length
                    }
                    index = advancePastLine(in: markdown, from: index)
                    atLineStart = true
                    continue
                }
                if activeFenceChar != nil {
                    index = advancePastLine(in: markdown, from: index)
                    atLineStart = true
                    continue
                }
            }

            let ch = markdown[index]
            if ch == "\n" {
                index = markdown.index(after: index)
                atLineStart = true
                continue
            }
            atLineStart = false

            // 跳过反斜杠转义字符
            if ch == "\\" {
                let next = markdown.index(after: index)
                index = next < markdown.endIndex ? markdown.index(after: next) : next
                continue
            }

            // 跳过行内代码（按反引号长度精确配对）
            if ch == "`" {
                let openEnd = skipRepeated(ch, in: markdown, from: index)
                let tickCount = markdown.distance(from: index, to: openEnd)
                if let closeEnd = findClosingBackticks(count: tickCount, in: markdown, from: openEnd) {
                    index = closeEnd
                } else {
                    index = openEnd
                }
                continue
            }

            // 匹配图片语法 ![alt](destination)
            if ch == "!" {
                let afterBang = markdown.index(after: index)
                if afterBang < markdown.endIndex, markdown[afterBang] == "[",
                   let parsed = parseImageSyntax(in: markdown, from: afterBang) {
                    matches.append(parsed.match)
                    index = parsed.nextIndex
                    continue
                }
            }

            index = markdown.index(after: index)
        }

        return matches
    }

    private struct FenceHeader {
        let char: Character
        let length: Int
        let isClosingOnly: Bool
    }

    private static func parseFenceHeader(in text: String, from lineStart: String.Index) -> FenceHeader? {
        var cursor = lineStart
        var leadingSpaces = 0
        while cursor < text.endIndex, text[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = text.index(after: cursor)
        }
        guard cursor < text.endIndex else { return nil }
        let fenceChar = text[cursor]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }

        let fenceEnd = skipRepeated(fenceChar, in: text, from: cursor)
        let length = text.distance(from: cursor, to: fenceEnd)
        guard length >= 3 else { return nil }

        var tail = fenceEnd
        var hasNonWhitespace = false
        while tail < text.endIndex, text[tail] != "\n", text[tail] != "\r" {
            if text[tail] != " " && text[tail] != "\t" {
                hasNonWhitespace = true
            }
            tail = text.index(after: tail)
        }
        return FenceHeader(char: fenceChar, length: length, isClosingOnly: !hasNonWhitespace)
    }

    private static func advancePastLine(in text: String, from start: String.Index) -> String.Index {
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            cursor = text.index(after: cursor)
            if ch == "\n" { break }
        }
        return cursor
    }

    private static func skipRepeated(_ target: Character, in text: String, from start: String.Index) -> String.Index {
        var cursor = start
        while cursor < text.endIndex, text[cursor] == target {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func findClosingBackticks(count: Int, in text: String, from start: String.Index) -> String.Index? {
        var cursor = start
        while cursor < text.endIndex {
            if text[cursor] == "`" {
                let runEnd = skipRepeated("`", in: text, from: cursor)
                if text.distance(from: cursor, to: runEnd) == count {
                    return runEnd
                }
                cursor = runEnd
            } else {
                cursor = text.index(after: cursor)
            }
        }
        return nil
    }

    private static func parseImageSyntax(
        in text: String,
        from openBracket: String.Index
    ) -> (match: MarkdownImageMatch, nextIndex: String.Index)? {
        // 1. 扫描 [alt]
        var cursor = text.index(after: openBracket)
        var bracketDepth = 1
        while cursor < text.endIndex, bracketDepth > 0 {
            let ch = text[cursor]
            if ch == "\\" {
                let next = text.index(after: cursor)
                cursor = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            if ch == "\n" { return nil }
            if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 { break }
            }
            cursor = text.index(after: cursor)
        }
        guard bracketDepth == 0, cursor < text.endIndex else { return nil }

        let openParen = text.index(after: cursor)
        guard openParen < text.endIndex, text[openParen] == "(" else { return nil }

        // 2. 扫描 (destination [title])
        var destCursor = text.index(after: openParen)
        while destCursor < text.endIndex, text[destCursor] == " " || text[destCursor] == "\t" {
            destCursor = text.index(after: destCursor)
        }
        guard destCursor < text.endIndex else { return nil }

        let targetStart = destCursor
        let destination: String
        let targetEnd: String.Index

        if text[destCursor] == "<" {
            // 尖括号包裹的路径，允许包含空格：![alt](</path/with space.png>)
            let innerStart = text.index(after: destCursor)
            var scan = innerStart
            while scan < text.endIndex, text[scan] != ">", text[scan] != "\n" {
                scan = text.index(after: scan)
            }
            guard scan < text.endIndex, text[scan] == ">" else { return nil }
            destination = String(text[innerStart..<scan])
            targetEnd = text.index(after: scan)
            destCursor = targetEnd
        } else {
            // 普通路径，支持成对括号如 /tmp/photo(1).png，遇空白或闭括号结束
            var scan = destCursor
            var parenDepth = 0
            while scan < text.endIndex {
                let ch = text[scan]
                if ch == "\n" || ch == "\r" { return nil }
                if ch == " " || ch == "\t" { break }
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                }
                scan = text.index(after: scan)
            }
            destination = String(text[targetStart..<scan])
            targetEnd = scan
            destCursor = scan
        }

        // 跳过目标与闭括号之间的可选空白/title，寻找匹配的 ')'
        while destCursor < text.endIndex, text[destCursor] != ")" {
            if text[destCursor] == "\n" { return nil }
            destCursor = text.index(after: destCursor)
        }
        guard destCursor < text.endIndex, text[destCursor] == ")" else { return nil }

        let nextIndex = text.index(after: destCursor)
        guard !destination.isEmpty else { return nil }

        // 将 `(...)` 内从目标起始到闭括号前的完整区间替换（连同可选 title 一起替换为纯 img_key）
        return (
            match: MarkdownImageMatch(targetRange: targetStart..<destCursor, destination: destination),
            nextIndex: nextIndex
        )
    }
}
