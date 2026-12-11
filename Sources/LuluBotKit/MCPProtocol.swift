import Foundation

/// MCP 的 JSON-RPC 处理（stdio 的 lulubot-mcp 与 server 的 HTTP 入口共用）：支持 initialize / tools/list / tools/call / ping。
/// 工具清单与执行由调用方提供，这里只做协议转换
@MainActor
public struct MCPProtocol {
    /// 未收到客户端版本时使用的协议版本
    static let defaultProtocolVersion = "2025-06-18"
    /// JSON-RPC「方法不存在」错误码
    static let methodNotFoundCode = -32601

    let name: String
    let instructions: String?
    /// tools/list 的 tools 数组
    let tools: [Any]
    /// 执行工具：工具名 + JSON 对象文本的参数 → 返回给 Agent 的文本
    let call: (String, String) async throws -> String

    public init(name: String, instructions: String?, toolsJSON: String, call: @escaping (String, String) async throws -> String) {
        self.name = name
        self.instructions = instructions
        self.tools = (try? JSONSerialization.jsonObject(with: Data(toolsJSON.utf8))) as? [Any] ?? []
        self.call = call
    }

    /// 处理一条 JSON-RPC 消息，返回响应；通知与无法解析的消息返回 nil
    public func respond(to message: Data) async -> Data? {
        guard let request = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let method = request["method"] as? String,
              // 没有 id 的是通知，无需响应
              let id = request["id"] else { return nil }
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            var result: [String: Any] = [
                "protocolVersion": params["protocolVersion"] as? String ?? Self.defaultProtocolVersion,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": name, "version": "1.0.0"]
            ]
            if let instructions { result["instructions"] = instructions }
            return encode(["jsonrpc": "2.0", "id": id, "result": result])
        case "tools/list":
            return encode(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
        case "tools/call":
            let toolName = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let argumentsJSON = (try? JSONSerialization.data(withJSONObject: arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let result: [String: Any]
            do {
                result = Self.toolResult(try await call(toolName, argumentsJSON), isError: false)
            } catch {
                result = Self.toolResult(error.localizedDescription, isError: true)
            }
            return encode(["jsonrpc": "2.0", "id": id, "result": result])
        case "ping":
            return encode(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
        default:
            return encode(["jsonrpc": "2.0", "id": id, "error": ["code": Self.methodNotFoundCode, "message": "Method not found: \(method)"]])
        }
    }

    private static func toolResult(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func encode(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }
}
