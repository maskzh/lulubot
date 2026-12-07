import Foundation
import LuluBotCore

extension MCPToolbox {
    /// 构建 Artifacts 组的 4 个内置 MCP 工具（publish / list / read / delete）
    static func artifactTools(
        caller: Bot,
        store: ArtifactStore,
        baseURL: String?
    ) -> [MCPTool] {
        let string: [String: Any] = ["type": "string"]
        let boolean: [String: Any] = ["type": "boolean"]
        let integer: [String: Any] = ["type": "integer"]

        func text(_ args: [String: Any], _ key: String) -> String? {
            (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func requiredText(_ args: [String: Any], _ key: String) throws -> String {
            guard let value = text(args, key), !value.isEmpty else { throw ToolError("缺少参数 \(key)") }
            return value
        }
        func intArg(_ args: [String: Any], _ key: String) -> Int? {
            if let i = args[key] as? Int { return i }
            if let n = args[key] as? NSNumber { return n.intValue }
            if let s = args[key] as? String { return Int(s) }
            return nil
        }
        func boolArg(_ args: [String: Any], _ key: String) -> Bool? {
            if let b = args[key] as? Bool { return b }
            if let s = args[key] as? String {
                if s.lowercased() == "true" { return true }
                if s.lowercased() == "false" { return false }
            }
            return nil
        }
        func formatURLs(id: String, version: Int? = nil) -> (canonical: String, httpURL: String?) {
            let ref = ArtifactReference(id: id, version: version)
            let http = baseURL.map { "\($0)\(ref.httpPath)" }
            return (ref.canonicalURLString, http)
        }

        return [
            MCPTool(
                name: "publish_artifact",
                group: .artifacts,
                description: "发布一个沙箱托管的可交互网页作品（Artifact）或为已有作品发布新版本（v1 → v2 → …）。至少通过 html、files[\"index.html\"] 或 source_dir 提供入口 index.html。页面在严格 CSP 沙箱中运行（connect-src 'none'，建议内联 CSS/JS 自包含）。发布后请在 reply 中附上返回的跨端链接 [标题](artifact://<id>)，Mac 与 iPhone 均可直接在应用内打开。",
                properties: [
                    "title": string.merging(["description": "作品标题"]) { $1 },
                    "id": string.merging(["description": "可选。小写字母/数字/连字符标识；传入已有 id 会发布新版本（v2/v3…），留空自动生成"]) { $1 },
                    "description": string.merging(["description": "可选。一句话说明作品内容"]) { $1 },
                    "html": string.merging(["description": "可选。入口页面 index.html 的完整 HTML 源码"]) { $1 },
                    "files": [
                        "type": "object",
                        "description": "可选。附加静态文件映射（相对路径 -> UTF-8 文本内容，如 {\"app.js\": \"...\", \"style.css\": \"...\"}）",
                        "additionalProperties": ["type": "string"]
                    ],
                    "source_dir": string.merging(["description": "可选。本机静态站点目录绝对路径（须含 index.html），将打包复制到新版本目录"]) { $1 }
                ],
                required: ["title"],
                handler: { args in
                    let title = try requiredText(args, "title")
                    let rawFiles = args["files"] as? [String: String]
                    let meta = try store.publish(
                        id: text(args, "id"),
                        title: title,
                        description: text(args, "description"),
                        botId: caller.id,
                        botName: caller.name,
                        html: args["html"] as? String,
                        files: rawFiles,
                        sourceDir: text(args, "source_dir")
                    )
                    let urls = formatURLs(id: meta.id)
                    var lines = [
                        "已发布 Artifact「\(meta.title)」",
                        "- id: \(meta.id)",
                        "- version: v\(meta.currentVersion)",
                        "- 跨端链接（请放到 reply 中）: [\(meta.title)](\(urls.canonical))"
                    ]
                    if let httpURL = urls.httpURL {
                        lines.append("- 本机 HTTP 预览: \(httpURL)")
                    }
                    return lines.joined(separator: "\n")
                }
            ),
            MCPTool(
                name: "list_artifacts",
                group: .artifacts,
                description: "列出已发布的 Artifacts 作品（id、标题、最新版本、更新时间与跨端链接）。",
                properties: [
                    "bot_only": boolean.merging(["description": "是否仅列出当前 Bot 创建的作品，默认 false"]) { $1 }
                ],
                required: [],
                handler: { args in
                    let botOnly = boolArg(args, "bot_only") ?? false
                    let items = store.list(botId: botOnly ? caller.id : nil)
                    if items.isEmpty {
                        return "暂无已发布的 Artifact。"
                    }
                    let formatter = ISO8601DateFormatter()
                    return items.map { meta in
                        let urls = formatURLs(id: meta.id)
                        let desc = meta.description.map { " — \($0)" } ?? ""
                        let owner = meta.botName.map { " · by \($0)" } ?? ""
                        return "- `\(meta.id)` (v\(meta.currentVersion)) **\(meta.title)**\(desc)\(owner) · \(urls.canonical) · 更新于 \(formatter.string(from: meta.updatedAt))"
                    }.joined(separator: "\n")
                }
            ),
            MCPTool(
                name: "read_artifact",
                group: .artifacts,
                description: "读取指定 Artifact 的元信息、文件列表及指定文件源码（默认 index.html），便于在已有版本基础上继续迭代。",
                properties: [
                    "id": string.merging(["description": "Artifact ID"]) { $1 },
                    "version": integer.merging(["description": "可选，版本号（如 1、2）；留空读最新版本"]) { $1 },
                    "file": string.merging(["description": "可选，相对文件路径；默认 index.html"]) { $1 }
                ],
                required: ["id"],
                handler: { args in
                    let id = try requiredText(args, "id")
                    let meta = try store.loadMeta(id: id)
                    let version = intArg(args, "version") ?? meta.currentVersion
                    let file = text(args, "file") ?? ArtifactStore.entryFileName
                    let files = try store.listFiles(id: id, version: version)
                    let (content, truncated) = try store.readFileText(id: id, version: version, relativePath: file)
                    let urls = formatURLs(id: id, version: version == meta.currentVersion ? nil : version)
                    var lines = [
                        "# \(meta.title) (`\(meta.id)` · v\(version)/v\(meta.currentVersion))",
                        "链接: \(urls.canonical)",
                        "文件: \(files.joined(separator: ", "))",
                        "",
                        "## \(file)\(truncated ? "（已截断前 \(ArtifactStore.maxReadTextBytes / 1024) KB）" : "")",
                        "```",
                        content,
                        "```"
                    ]
                    if let desc = meta.description {
                        lines.insert("说明: \(desc)", at: 1)
                    }
                    return lines.joined(separator: "\n")
                }
            ),
            MCPTool(
                name: "delete_artifact",
                group: .artifacts,
                description: "永久删除指定 ID 的 Artifact 及其所有历史版本。",
                properties: [
                    "id": string.merging(["description": "要删除的 Artifact ID"]) { $1 }
                ],
                required: ["id"],
                handler: { args in
                    let id = try requiredText(args, "id")
                    try store.delete(id: id)
                    return "已删除 Artifact：\(id)"
                }
            )
        ]
    }
}
