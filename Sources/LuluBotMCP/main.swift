import Foundation
import LuluBotCore
import LuluBotKit

// lulubot-mcp：注入到每个 Bot 的 Agent 中，是 lulubot-server 的工具类客户端
//   serve  — LuluBot 协作工具（工具清单与执行都在 server，这里只转发 stdio MCP 请求）
//   memory — 内置 memory（ai-memory，关键词检索，所有 Bot 共用一个库）
//   hook   — Agent 生命周期钩子上报（由工作区入口脚本在后台异步调用）

/// 启动时连接 lulubot-server 的等待上限
let connectTimeout: Duration = .seconds(5)
/// 钩子进程的存活上限：任何意外（server 无响应、磁盘卡顿）都不让钩子进程滞留
let hookWatchdogSeconds = 2.0

let arguments = Array(CommandLine.arguments.dropFirst())
let mode = arguments.first ?? "serve"
let environment = ProcessInfo.processInfo.environment

func value(after flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let store = value(after: "--home").map { BotStore(rootURL: URL(fileURLWithPath: $0, isDirectory: true)) } ?? BotStore()
let client = EngineClient(socketURL: EngineProtocol.socketURL(store: store), serverURL: nil, kind: .tool)

/// 向 server 识别调用方 Bot 并取得工具清单；连不上 server 或不是 Bot 的工作目录时为 nil
func loadSession() async -> MCPSession? {
    guard await client.waitUntilReady(timeout: connectTimeout) else {
        FileHandle.standardError.write(Data("无法连接 lulubot-server，请确认 LuluBot 已打开\n".utf8))
        return nil
    }
    let reply = try? await client.request(.mcpSession(botId: environment["LULUBOT_BOT_ID"], cwds: BotIdentity.ancestorDirectories()))
    guard case .mcpSession(let session) = reply else { return nil }
    return session
}

switch mode {
case "hook":
    DispatchQueue.global().asyncAfter(deadline: .now() + hookWatchdogSeconds) { exit(0) }
    let payload = FileHandle.standardInput.readDataToEndOfFile()
    client.start()
    let botId = value(after: "--bot-id") ?? environment["LULUBOT_BOT_ID"] ?? ""
    if await client.waitUntilReady(timeout: .seconds(hookWatchdogSeconds)) {
        _ = try? await client.request(.hook(botId: botId, sessionKey: environment[Bot.sessionKeyEnvName], payload: payload))
    }
    exit(0)

case "statusline":
    DispatchQueue.global().asyncAfter(deadline: .now() + hookWatchdogSeconds) { exit(0) }
    let payload = FileHandle.standardInput.readDataToEndOfFile()
    client.start()
    let botId = value(after: "--bot-id") ?? environment["LULUBOT_BOT_ID"] ?? ""
    if await client.waitUntilReady(timeout: .seconds(hookWatchdogSeconds)) {
        _ = try? await client.request(.statusLine(botId: botId, sessionKey: environment[Bot.sessionKeyEnvName], payload: payload))
    }
    exit(0)

case "memory":
    client.start()
    guard let caller = await loadSession()?.caller, let memory = LuluBotHelpers.locate().memoryPath else {
        // 非 LuluBot 工作目录（如用户自己在用 agy）：不暴露任何工具
        await MCPServer(name: "memory", instructions: nil, tools: "[]") { name, _ in throw ToolError("未知工具：\(name)") }.run()
        exit(0)
    }
    let home = store.memoryHomeURL.path
    try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    // 独立 HOME：不读取用户自己的 ai-memory 配置
    setenv("HOME", home, 1)
    let memoryArgs = [memory, "mcp", "--tier", "keyword", "--db", store.memoryDatabaseURL.path, "--agent-id", caller.memoryNamespace]
    let cArgs = memoryArgs.map { strdup($0) } + [nil]
    execv(memory, cArgs)
    FileHandle.standardError.write(Data("无法启动 memory：\(String(cString: strerror(errno)))\n".utf8))
    exit(1)

default:
    client.start()
    guard let session = await loadSession() else {
        await MCPServer(name: "lulubot", instructions: nil, tools: "[]") { name, _ in throw ToolError("未知工具：\(name)") }.run()
        exit(0)
    }
    await MCPServer(name: "lulubot", instructions: session.instructions, tools: session.tools) { name, argumentsJSON in
        let reply = try await client.request(.mcpCall(botId: session.caller.id, tool: name, arguments: argumentsJSON))
        guard case .text(let text) = reply else { return "" }
        return text
    }.run()
}

/// 工具执行时返回给 Agent 的错误
struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
