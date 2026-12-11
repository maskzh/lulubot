import Foundation
import LuluBotCore

extension MCPToolbox {
    /// 记忆工具（bot_memory_*）：普通 Bot 管自己的记忆、读共享记忆；Lead 还能读写共享与其他 Bot 的记忆，负责整理共享记忆
    static func memoryTools(memory: BotMemory, isLead: Bool) -> [MCPTool] {
        let string: [String: Any] = ["type": "string"]
        let integer: [String: Any] = ["type": "integer"]
        let tags: [String: Any] = ["type": "array", "items": string, "description": "可选标签"]
        let shared = MemoryBootHook.sharedNamespace

        func text(_ args: [String: Any], _ key: String) -> String? {
            (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        func requiredText(_ args: [String: Any], _ key: String) throws -> String {
            guard let value = text(args, key) else { throw ToolError("缺少参数 \(key)") }
            return value
        }
        func limit(_ args: [String: Any]) -> Int {
            (args["limit"] as? Int) ?? (args["limit"] as? NSNumber)?.intValue ?? BotMemory.defaultLimit
        }
        func tagList(_ args: [String: Any]) -> [String]? {
            (args["tags"] as? [String]) ?? text(args, "tags").map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        }
        // Lead 才有 namespace 参数；普通 Bot 的范围由 server 决定
        func withNamespace(_ properties: [String: [String: Any]], _ hint: String) -> [String: [String: Any]] {
            guard isLead else { return properties }
            return properties.merging(["namespace": string.merging(["description": hint]) { $1 }]) { $1 }
        }

        return [
            MCPTool(
                name: "bot_memory_search",
                group: .memory,
                description: isLead
                    ? "按关键词（空格分隔，中文也可）搜索记忆。默认搜你自己的与共享（\(shared)）的；可用 namespace 指定某个 Bot 的或 all。"
                    : "按关键词（空格分隔，中文也可）搜索你自己的与共享（\(shared)）的记忆。",
                properties: withNamespace(["query": string, "limit": integer], "可选：某个 namespace，或 all 搜全部"),
                required: ["query"],
                handler: { args in
                    BotMemory.format(try await memory.search(query: try requiredText(args, "query"), namespace: text(args, "namespace"), limit: limit(args)))
                }
            ),
            MCPTool(
                name: "bot_memory_list",
                group: .memory,
                description: isLead
                    ? "列出记忆，用于整理（合并重复、更新过时、删掉没用的）。默认列你自己的；namespace 可指定共享（\(shared)）、某个 Bot 的或 all。"
                    : "列出你自己的记忆，用于整理（合并重复、更新过时、删掉没用的）。namespace 传 \(shared) 可查看共享记忆。",
                properties: ["namespace": string, "limit": integer],
                required: [],
                handler: { args in
                    BotMemory.format(try await memory.list(namespace: text(args, "namespace"), limit: limit(args)))
                }
            ),
            MCPTool(
                name: "bot_memory_save",
                group: .memory,
                description: isLead
                    ? "保存一条记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。默认存到你自己的；对所有 Bot 都适用的事实存到共享（namespace 传 \(shared)），只有你能写共享记忆。"
                    : "保存一条你自己的记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。共享记忆只有 lead 能写，对所有 Bot 都适用的事实请告诉 lead。",
                properties: withNamespace(["title": string, "content": string, "tags": tags], "可选：\(shared) 或某个 Bot 的 namespace"),
                required: ["title", "content"],
                handler: { args in
                    let record = try await memory.save(
                        title: try requiredText(args, "title"),
                        content: try requiredText(args, "content"),
                        tags: tagList(args) ?? [],
                        namespace: text(args, "namespace")
                    )
                    return "已保存：\(record.id)（\(record.namespace)）"
                }
            ),
            MCPTool(
                name: "bot_memory_update",
                group: .memory,
                description: isLead ? "修改一条记忆（按 id，只传要改的字段）。" : "修改你自己的一条记忆（按 id，只传要改的字段）。",
                properties: ["id": string, "title": string, "content": string, "tags": tags],
                required: ["id"],
                handler: { args in
                    let record = try await memory.update(
                        id: try requiredText(args, "id"),
                        title: text(args, "title"),
                        content: text(args, "content"),
                        tags: tagList(args)
                    )
                    return "已更新：\(record.id)"
                }
            ),
            MCPTool(
                name: "bot_memory_delete",
                group: .memory,
                description: isLead ? "删除一条记忆（按 id）。" : "删除你自己的一条记忆（按 id）。",
                properties: ["id": string],
                required: ["id"],
                handler: { args in
                    let id = try requiredText(args, "id")
                    try await memory.delete(id: id)
                    return "已删除：\(id)"
                }
            )
        ]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
