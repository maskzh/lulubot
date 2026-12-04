import Foundation

/// 最小 stdio MCP 服务：逐行读取 JSON-RPC，支持 initialize / tools/list / tools/call / ping。
/// 工具清单与执行都来自 lulubot-server，这里只做协议转换
@MainActor
struct MCPServer {
    /// 未收到客户端版本时使用的协议版本
    static let defaultProtocolVersion = "2025-06-18"

    let name: String
    let instructions: String?
    /// tools/list 的 tools 数组（JSON 文本）
    let tools: String
    /// 执行工具：工具名 + JSON 对象文本的参数 → 返回给 Agent 的文本
    let call: (String, String) async throws -> String

    func run() async {
        let toolList = (try? JSONSerialization.jsonObject(with: Data(tools.utf8))) as? [Any] ?? []
        // 在后台线程阻塞读 stdin，主线程留给与 server 的连接
        while let line = await Task.detached(operation: { readLine(strippingNewline: true) }).value {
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
                respond(id: id, result: ["tools": toolList])
            case "tools/call":
                let toolName = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let argumentsJSON = (try? JSONSerialization.data(withJSONObject: arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                do {
                    respond(id: id, result: toolResult(try await call(toolName, argumentsJSON), isError: false))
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
