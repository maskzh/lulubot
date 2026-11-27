import Foundation

/// 一个 MCP 工具的声明与实现
struct MCPTool {
    let name: String
    let description: String
    /// JSON Schema 的 properties
    let properties: [String: [String: Any]]
    let required: [String]
    let handler: ([String: Any]) async throws -> String

    var listing: [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required]
        ]
    }
}

/// 工具执行时返回给 Agent 的错误
struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// 最小 stdio MCP 服务：逐行读取 JSON-RPC，支持 initialize / tools/list / tools/call / ping
struct MCPServer {
    /// 未收到客户端版本时使用的协议版本
    static let defaultProtocolVersion = "2025-06-18"

    let name: String
    let instructions: String?
    let tools: [MCPTool]

    func run() async {
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty,
                  let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = request["method"] as? String else { continue }
            // 没有 id 的是通知，无需响应
            guard let id = request["id"] else { continue }
            let params = request["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                var result: [String: Any] = [
                    "protocolVersion": params["protocolVersion"] as? String ?? Self.defaultProtocolVersion,
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": name, "version": "1.0.0"]
                ]
                if let instructions { result["instructions"] = instructions }
                respond(id: id, result: result)
            case "tools/list":
                respond(id: id, result: ["tools": tools.map(\.listing)])
            case "tools/call":
                let toolName = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                guard let tool = tools.first(where: { $0.name == toolName }) else {
                    respond(id: id, result: toolResult("未知工具：\(toolName)", isError: true))
                    continue
                }
                do {
                    respond(id: id, result: toolResult(try await tool.handler(arguments), isError: false))
                } catch {
                    respond(id: id, result: toolResult(error.localizedDescription, isError: true))
                }
            case "ping":
                respond(id: id, result: [:])
            default:
                write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
    }

    private func toolResult(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func respond(id: Any, result: [String: Any]) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func write(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }
}
