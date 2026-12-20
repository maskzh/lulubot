import Foundation

/// 统一的多模态文件分类与 Markdown 媒体引用提取（纯 Foundation，可直接单测）
public enum MediaFileClassifier {
    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp", "svg", "ico"
    ]
    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "mpeg", "mpg"
    ]
    public static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff", "aif", "opus"
    ]

    public static func kind(forPath path: String) -> AttachmentItem.Kind {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        return .file
    }

    public static func kind(for url: URL) -> AttachmentItem.Kind {
        guard url.isFileURL else { return .url }
        return kind(forPath: url.path)
    }

    public static func symbol(for kind: AttachmentItem.Kind, path: String? = nil) -> String {
        switch kind {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .url: return "link"
        case .file:
            if let path {
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if ext == "pdf" { return "doc.richtext" }
                if ["zip", "tar", "gz", "tgz", "rar", "7z", "dmg"].contains(ext) { return "doc.zipper" }
                if ["md", "txt", "json", "yaml", "yml", "swift", "ts", "js", "py", "rs", "go", "html", "css"].contains(ext) {
                    return "doc.text"
                }
            }
            return "doc"
        }
    }
}

/// 聊天记录中可预览的多模态媒体/文件条目（用户消息附件与 Bot 回复引用共用）
public struct MediaReference: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: AttachmentItem.Kind
    public let title: String
    public let url: URL

    public var isRemote: Bool { !url.isFileURL }

    public init(id: String? = nil, kind: AttachmentItem.Kind, title: String, url: URL) {
        self.id = id ?? url.absoluteString
        self.kind = kind
        self.title = title
        self.url = url
    }
}

/// 从 Bot 的 Markdown 回复中提取可展示的本地媒体/文件引用（排除已在正文中内联展示的独立图片与已链接的普通文件）
public enum MediaReferenceExtractor {
    private static let markdownLinkPattern = #"(!?)\[([^\]]*)\]\(([^)\s]+)\)"#
    private static let inlineCodePathPattern = #"`((?:~|/)[^`\n]+)`"#
    private static let fileURLPattern = #"file://[^\s<>)"'`]+"#
    /// 链接标题外层成对包裹符（反引号、中英文引号与 Markdown 强调符），按长到短匹配以便先剥 `**`/`__`
    private static let titleWrapperPairs: [(String, String)] = [
        ("**", "**"), ("__", "__"),
        ("`", "`"), ("\"", "\""), ("'", "'"),
        ("“", "”"), ("‘", "’"),
        ("*", "*"), ("_", "_")
    ]

    /// 应用包 / 文档包等目录类扩展名：远程模式下无法同步判断目录，按扩展名直接跳过，避免误提取成附件卡片
    private static let packageDirectoryExtensions: Set<String> = [
        "app", "appex", "bundle", "framework", "xcarchive", "xcodeproj", "xcworkspace",
        "xcassets", "playground", "photoslibrary", "rtfd", "scnassets", "lproj",
        "kext", "plugin", "prefpane", "qlgenerator", "saver", "service", "workflow",
    ]

    /// 清理 Markdown 链接标题外层的反引号、引号与强调符，为空时返回 nil 以便回退到文件名
    private static func cleanedTitle(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        var changed = true
        while changed {
            changed = false
            for (open, close) in titleWrapperPairs {
                if text.count >= open.count + close.count,
                   text.hasPrefix(open), text.hasSuffix(close) {
                    text = String(text.dropFirst(open.count).dropLast(close.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return text.isEmpty ? nil : text
    }

    public static func extract(
        from markdown: String,
        excludingURLs: Set<URL> = [],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        homeDirectory: String? = nil
    ) -> [MediaReference] {
        var results: [MediaReference] = []
        var seen = Set(excludingURLs.map { $0.standardizedFileURL.absoluteString })

        func appendLocal(path rawPath: String, preferredTitle: String?) {
            // 远程客户端按 server 的主目录展开 ~，本机按自己的
            let expanded = if let homeDirectory, rawPath == "~" || rawPath.hasPrefix("~/") {
                homeDirectory + rawPath.dropFirst()
            } else {
                (rawPath as NSString).expandingTildeInPath
            }
            guard expanded.hasPrefix("/") else { return }
            let cleaned = expanded.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'"))
            guard !cleaned.isEmpty, fileExists(cleaned) else { return }
            if packageDirectoryExtensions.contains(URL(fileURLWithPath: cleaned).pathExtension.lowercased()) { return }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: cleaned, isDirectory: &isDir)
            // 目录不做媒体预览，避免把工作区路径误渲染成文件卡片
            if isDir.boolValue { return }

            let url = URL(fileURLWithPath: cleaned).standardizedFileURL
            let kind = MediaFileClassifier.kind(forPath: cleaned)
            guard seen.insert(url.absoluteString).inserted else { return }
            let title = cleanedTitle(preferredTitle) ?? url.lastPathComponent
            results.append(MediaReference(kind: kind, title: title, url: url))
        }

        let nsText = markdown as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        // 1. Markdown 链接 / 图片：[label](/path/to/file) 或 ![alt](/path/to/img.png)
        if let regex = try? NSRegularExpression(pattern: markdownLinkPattern) {
            for match in regex.matches(in: markdown, range: fullRange) {
                let label = nsText.substring(with: match.range(at: 2))
                let target = nsText.substring(with: match.range(at: 3))
                if target.hasPrefix("file://"), let url = URL(string: target), url.isFileURL {
                    appendLocal(path: url.path, preferredTitle: label)
                } else if target.hasPrefix("/") || target.hasPrefix("~") {
                    appendLocal(path: target, preferredTitle: label)
                }
            }
        }

        // 2. file:// 本地链接
        if let regex = try? NSRegularExpression(pattern: fileURLPattern) {
            for match in regex.matches(in: markdown, range: fullRange) {
                let raw = nsText.substring(with: match.range)
                if let url = URL(string: raw), url.isFileURL {
                    appendLocal(path: url.path, preferredTitle: nil)
                }
            }
        }

        // 3. 行内代码中的本地路径（例如 Agent 回复「已生成 `/tmp/demo.mp4`」或 `~/Desktop/chart.png`）
        if let regex = try? NSRegularExpression(pattern: inlineCodePathPattern) {
            for match in regex.matches(in: markdown, range: fullRange) {
                let raw = nsText.substring(with: match.range(at: 1))
                // 仅对含明确文件扩展名的本地路径展示预览卡片，避免代码片段里的普通目录/路径噪音
                let ext = URL(fileURLWithPath: raw).pathExtension
                guard !ext.isEmpty else { continue }
                appendLocal(path: raw, preferredTitle: nil)
            }
        }

        return results
    }
}
