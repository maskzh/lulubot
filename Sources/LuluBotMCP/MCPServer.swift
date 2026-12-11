import Foundation
import LuluBotKit

/// 最小 stdio MCP 服务：逐行读取 JSON-RPC 交给共用的 `MCPProtocol`，响应逐行写回 stdout
@MainActor
struct MCPServer {
    let name: String
    let instructions: String?
    /// tools/list 的 tools 数组（JSON 文本）
    let tools: String
    /// 执行工具：工具名 + JSON 对象文本的参数 → 返回给 Agent 的文本
    let call: (String, String) async throws -> String

    func run() async {
        let mcp = MCPProtocol(name: name, instructions: instructions, toolsJSON: tools, call: call)
        // 在后台线程阻塞读 stdin，主线程留给与 server 的连接
        while let line = await Task.detached(operation: { readLine(strippingNewline: true) }).value {
            guard !line.isEmpty, var response = await mcp.respond(to: Data(line.utf8)) else { continue }
            response.append(0x0A)
            FileHandle.standardOutput.write(response)
        }
    }
}
