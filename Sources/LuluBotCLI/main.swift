import Foundation
import LuluBotCore
import LuluBotKit

// lulubot：lulubot-server 的命令行客户端（工具类客户端，不拉起 server）
//   lulubot status                    各 Bot 的运行状态
//   lulubot tasks [Bot 名] [-n 条数]   最近的任务与回复
//   lulubot send <Bot 名> <消息>       给 Bot 发一条消息

/// 连接 lulubot-server 的等待上限
let connectTimeout: Duration = .seconds(3)
/// `tasks` 默认列出的条数
let defaultTaskLimit = 10
/// 列表里单行文本的最大长度
let previewLength = 60

let usage = """
用法：
  lulubot status                    各 Bot 的运行状态
  lulubot tasks [Bot 名] [-n 条数]   最近的任务与回复
  lulubot send <Bot 名> <消息>       给 Bot 发一条消息
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func preview(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    return line.count > previewLength ? String(line.prefix(previewLength)) + "…" : line
}

func findBot(_ name: String, in bots: [Bot]) -> Bot {
    guard let bot = bots.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        fail("找不到 Bot「\(name)」，可用：\(bots.map(\.name).joined(separator: "、"))")
    }
    return bot
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first, ["status", "tasks", "send"].contains(command) else {
    print(usage)
    exit(arguments.isEmpty || arguments.first == "help" ? 0 : 1)
}
arguments.removeFirst()

let client = EngineClient(serverURL: nil, kind: .tool)
client.start()
guard await client.waitUntilReady(timeout: connectTimeout) else {
    fail("无法连接 lulubot-server，请先打开 Lulu Bot")
}
guard case .snapshot(let snapshot, _) = try await client.request(.snapshot) else {
    fail("lulubot-server 没有返回状态")
}

let timeFormatter = DateFormatter()
timeFormatter.dateFormat = "MM-dd HH:mm"

switch command {
case "status":
    for bot in snapshot.bots {
        let state = snapshot.botStatuses[bot.id]?.state ?? .offline
        let pending = snapshot.tasks.filter { $0.botId == bot.id && $0.status.isPending }.count
        var line = "\(bot.isLead ? "★" : " ") \(bot.name)  [\(bot.agentId)]  \(state.rawValue)"
        if pending > 0 { line += "  进行中 \(pending)" }
        if let activity = snapshot.botActivities[bot.id] { line += "  \(activity.displayed().localizedMessage)" }
        print(line)
    }

case "tasks":
    var limit = defaultTaskLimit
    if let index = arguments.firstIndex(of: "-n") {
        guard index + 1 < arguments.count, let value = Int(arguments[index + 1]), value > 0 else { fail(usage) }
        limit = value
        arguments.removeSubrange(index...(index + 1))
    }
    let botId = arguments.first.map { findBot($0, in: snapshot.bots).id }
    let tasks = snapshot.tasks
        .filter { botId == nil || $0.botId == botId }
        .sorted { $0.createdAt < $1.createdAt }
        .suffix(limit)
    for task in tasks {
        print("\(timeFormatter.string(from: task.createdAt))  \(task.botName)  \(task.status.rawValue)  \(preview(task.userFacingPrompt))")
        if let reply = task.reply { print("    ↳ \(preview(reply.text))") }
    }

default:
    guard arguments.count >= 2 else { fail(usage) }
    let bot = findBot(arguments[0], in: snapshot.bots)
    let message = arguments.dropFirst().joined(separator: " ")
    do {
        try await client.request(.dispatchUserMessage(bot, prompt: message, displayPrompt: message, segments: nil, context: ContextEnvelope()))
    } catch {
        fail("发送失败：\(error.localizedDescription)")
    }
    print("已发送给 \(bot.name)")
}
exit(0)
