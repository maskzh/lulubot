import Foundation

/// Bot 实时过程活动快照（由 agy 插件 hook 等轻量通道上报，用于补充未提供 OSC 7501 `msg` 的实时思考态提示）
public struct BotActivity: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case readingContext
        case readingFile
        case editingFile
        case writingFile
        case runningCommand
        case searchingWeb
        case searchingFiles
        case delegatingSubtask
        case preparingReply
        case accessingMemory
        case managingSubagent
        case accessingReminders
        case accessingCalendar
        case accessingNotes
        case runningShortcut
        case accessingClipboard
        case openingTarget
        case askingUser
        case coordinatingBots
        case callingTool
        /// 两次工具调用之间的模型推理（附带上一步动作）
        case thinking
    }

    public var botId: String
    public var kind: Kind
    public var detail: String?
    /// 本轮已开始的工具步骤数（每次 PreToolUse 自增，回合结束时随活动一起清除）
    public var step: Int?
    /// 推理阶段展示的上一步动作
    public var previousKind: Kind?
    public var previousDetail: String?
    public var updatedAt: Date

    public init(
        botId: String,
        kind: Kind,
        detail: String? = nil,
        step: Int? = nil,
        previousKind: Kind? = nil,
        previousDetail: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.botId = botId
        self.kind = kind
        self.detail = detail
        self.step = step
        self.previousKind = previousKind
        self.previousDetail = previousDetail
        self.updatedAt = updatedAt
    }

    /// 用于界面展示的活动：刚结束的工具在最短展示时长内仍显示该工具动作，之后回到「思考中」
    public func displayed(at now: Date = Date()) -> BotActivity {
        guard kind == .thinking, let previousKind,
              now.timeIntervalSince(updatedAt) < BotActivityBridge.minimumToolDisplaySeconds else { return self }
        return BotActivity(botId: botId, kind: previousKind, detail: previousDetail, step: step, updatedAt: updatedAt)
    }

    /// 思考态的双语短文案：统一「动词 + 对象」、不加「正在」前缀（流光动效本身表达进行中），随 L10n 即时切换
    public var localizedMessage: String {
        let d = (detail?.isEmpty == false) ? detail : nil
        switch kind {
        case .thinking: return L("思考中", "Thinking")
        case .readingContext: return L("读取上下文", "Reading context")
        case .readingFile: return d.map { L("读取 \($0)", "Reading \($0)") } ?? L("读取文件", "Reading file")
        case .editingFile: return d.map { L("编辑 \($0)", "Editing \($0)") } ?? L("编辑文件", "Editing file")
        case .writingFile: return d.map { L("写入 \($0)", "Writing \($0)") } ?? L("写入文件", "Writing file")
        case .runningCommand: return d.map { L("运行 \($0)", "Running \($0)") } ?? L("运行命令", "Running command")
        case .searchingWeb: return L("搜索网页", "Searching the web")
        case .searchingFiles: return L("检索文件", "Searching files")
        case .delegatingSubtask: return L("委派子任务", "Delegating")
        case .preparingReply: return L("整理回复", "Writing reply")
        case .accessingMemory: return L("查阅记忆", "Checking memory")
        case .managingSubagent: return L("协调子 Agent", "Coordinating subagent")
        case .accessingReminders: return L("查看提醒事项", "Checking Reminders")
        case .accessingCalendar: return L("查看日历", "Checking Calendar")
        case .accessingNotes: return L("查看备忘录", "Checking Notes")
        case .runningShortcut: return L("运行快捷指令", "Running Shortcut")
        case .accessingClipboard: return L("读写剪贴板", "Using clipboard")
        case .openingTarget: return L("打开应用", "Opening app")
        case .askingUser: return L("准备提问", "Preparing a question")
        case .coordinatingBots: return L("协调 Bot", "Coordinating Bots")
        case .callingTool: return d.map { L("调用 \($0)", "Calling \($0)") } ?? L("调用工具", "Calling tool")
        }
    }
}

/// 跨进程实时过程活动通道：hook 进程原子写入 `~/.lulubot/activity/<botId>.json` 并发送分布式通知，App 零轮询即时刷新
public final class BotActivityBridge: @unchecked Sendable {
    public static let changedNotificationName = "com.maskzh.LuluBot.activityChanged"
    /// 工具动作的最短展示时长：读写文件等工具往往只有几十毫秒，工具结束后仍保留其文案这么久，避免一闪而过
    public static let minimumToolDisplaySeconds: TimeInterval = 1.2
    /// 超过该时长未更新的残留活动不再展示（防止异常退出遗留旧文案）
    public static let staleThresholdSeconds: TimeInterval = 300

    public let activityDirURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(store: BotStore, fileManager: FileManager = .default) {
        self.activityDirURL = store.rootURL.appendingPathComponent("activity", isDirectory: true)
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public init(activityDirURL: URL, fileManager: FileManager = .default) {
        self.activityDirURL = activityDirURL
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func fileURL(for botId: String) -> URL {
        let safeId = botId.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let name = safeId.isEmpty ? "unknown" : safeId
        return activityDirURL.appendingPathComponent("\(name).json")
    }

    public func write(_ activity: BotActivity, postNotification: Bool = true) {
        let url = fileURL(for: activity.botId)
        try? fileManager.createDirectory(at: activityDirURL, withIntermediateDirectories: true)
        if let data = try? encoder.encode(activity) {
            try? data.write(to: url, options: .atomic)
        }
        if postNotification {
            Self.postChanged(botId: activity.botId)
        }
    }

    public func clear(botId: String, postNotification: Bool = true) {
        let url = fileURL(for: botId)
        let existed = fileManager.fileExists(atPath: url.path)
        if existed {
            try? fileManager.removeItem(at: url)
        }
        if postNotification && existed {
            Self.postChanged(botId: botId)
        }
    }

    public func load(botId: String) -> BotActivity? {
        let url = fileURL(for: botId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(BotActivity.self, from: data)
    }

    public func loadAll() -> [String: BotActivity] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: activityDirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var result: [String: BotActivity] = [:]
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let activity = try? decoder.decode(BotActivity.self, from: data) {
                result[activity.botId] = activity
            }
        }
        return result
    }

    public static func postChanged(botId: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(changedNotificationName),
            object: botId,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

/// 统一解析各 Agent 生命周期钩子 stdin 载荷（agy camelCase / Claude Code snake_case 自动识别），
/// 归一为同一套工具名与活动状态机，避免按 Agent 写多套展示逻辑。解析失败一律视为无事发生（fail-open）。
public enum AgentHookHandler {
    public struct Outcome: Equatable, Sendable {
        /// 仅供旧版直接调用 `agy-hook` 的配置使用；统一入口脚本自行回写放行结果
        public var stdoutJSON: String
        public var activity: BotActivity?
        public var shouldClear: Bool

        public init(stdoutJSON: String, activity: BotActivity? = nil, shouldClear: Bool = false) {
            self.stdoutJSON = stdoutJSON
            self.activity = activity
            self.shouldClear = shouldClear
        }
    }

    private static let allowJSON = #"{"decision":"allow"}"#
    /// 文案细节（文件名、命令）的最大长度
    static let detailMaxLength = 60
    /// 命令摘要保留的最多词数（如 `swift build -c release`）
    static let commandMaxTokens = 4

    /// 根据生命周期事件推进活动状态机（previous 为该 Bot 当前落盘的活动，过期或不存在视为新回合）：
    /// - 新回合（agy 首次 PreInvocation / Claude UserPromptSubmit）→「思考中」
    /// - PreToolUse → 具体动作，步骤数 +1
    /// - PostToolUse → 回到「思考中」（界面会让刚结束的动作保留最短展示时长）
    /// - Stop → 回合结束，清除
    public static func process(inputData: Data, botId: String, previous: BotActivity? = nil, now: Date = Date()) -> Outcome {
        guard let json = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any] else {
            return Outcome(stdoutJSON: allowJSON)
        }
        let current = previous.flatMap { now.timeIntervalSince($0.updatedAt) <= BotActivityBridge.staleThresholdSeconds ? $0 : nil }
        let step = current?.step ?? 0
        let event = normalizedEvent(json)
        switch event.name {
        case "PreToolUse":
            guard var activity = parseToolActivity(event.toolCall, botId: botId, now: now) else {
                return Outcome(stdoutJSON: allowJSON)
            }
            activity.step = step + 1
            return Outcome(stdoutJSON: allowJSON, activity: activity)
        case "PostToolUse":
            guard let finished = parseToolActivity(event.toolCall, botId: botId, now: now) else {
                return Outcome(stdoutJSON: "{}")
            }
            let thinking = BotActivity(
                botId: botId,
                kind: .thinking,
                step: max(step, 1),
                previousKind: finished.kind,
                previousDetail: finished.detail,
                updatedAt: now
            )
            return Outcome(stdoutJSON: "{}", activity: thinking)
        case "PreInvocation":
            guard current == nil else { return Outcome(stdoutJSON: "{}") }
            return Outcome(stdoutJSON: "{}", activity: BotActivity(botId: botId, kind: .thinking, step: 0, updatedAt: now))
        case "UserPromptSubmit":
            return Outcome(stdoutJSON: "{}", activity: BotActivity(botId: botId, kind: .thinking, step: 0, updatedAt: now))
        case "Stop":
            return Outcome(stdoutJSON: "{}", shouldClear: true)
        default:
            return Outcome(stdoutJSON: allowJSON)
        }
    }

    /// 载荷里 Agent 自己的会话 id（agy 为 `conversationId`，Claude Code / Codex 为 `session_id`）
    public static func conversationId(inputData: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any] else { return nil }
        let id = (json["conversationId"] as? String) ?? (json["session_id"] as? String)
        return id.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 把不同 Agent 的载荷归一为「事件名 + agy 风格工具调用（name / args）」
    private static func normalizedEvent(_ json: [String: Any]) -> (name: String, toolCall: [String: Any]?) {
        if let claudeEvent = json["hook_event_name"] as? String {
            guard let toolName = json["tool_name"] as? String else { return (claudeEvent, nil) }
            let input = json["tool_input"] as? [String: Any] ?? [:]
            return (claudeEvent, normalizeClaudeTool(name: toolName, input: input))
        }
        let toolCall = json["toolCall"] as? [String: Any]
        let name = (json["hookEventName"] as? String) ?? (toolCall != nil ? "PreToolUse" : "")
        return (name, toolCall)
    }

    /// Codex 的 apply_patch：从补丁头取出第一个文件，新增文件算写入，其余算编辑
    private static func normalizeCodexPatch(_ patch: String) -> [String: Any] {
        for line in patch.split(separator: "\n") {
            for (prefix, unified) in [("*** Add File: ", "write_file"), ("*** Update File: ", "edit_file"), ("*** Delete File: ", "edit_file")]
            where line.hasPrefix(prefix) {
                return ["name": unified, "args": ["file_path": String(line.dropFirst(prefix.count))]]
            }
        }
        return ["name": "edit_file", "args": [:]]
    }

    /// Claude Code 工具名 → 统一工具名
    private static func normalizeClaudeTool(name: String, input: [String: Any]) -> [String: Any] {
        func call(_ unified: String, _ args: [String: Any]) -> [String: Any] { ["name": unified, "args": args] }
        if name.hasPrefix("mcp__") {
            let tool = name.split(separator: "_", omittingEmptySubsequences: true).last.map(String.init) ?? name
            let parts = name.components(separatedBy: "__")
            return call("call_mcp_tool", ["ToolName": parts.count >= 3 ? parts[2...].joined(separator: "__") : tool])
        }
        switch name {
        case "Read": return call("read_file", input)
        case "Edit", "MultiEdit": return call("edit_file", input)
        case "Write": return call("write_file", input)
        case "NotebookEdit": return call("edit_file", ["file_path": input["notebook_path"] ?? ""])
        case "apply_patch": return normalizeCodexPatch(input["command"] as? String ?? "")
        case "Bash":
            var args: [String: Any] = [:]
            args["CommandLine"] = input["command"]
            args["toolSummary"] = input["description"]
            return call("run_command", args)
        case "Grep", "Glob", "LS": return call("grep_search", input)
        case "WebSearch", "WebFetch": return call("search_web", input)
        case "Task", "Agent": return call("invoke_subagent", input)
        case "TodoWrite": return call("update_steps", input)
        default: return call(name, input)
        }
    }

    private static func parseToolActivity(_ toolCall: [String: Any]?, botId: String, now: Date) -> BotActivity? {
        guard let rawName = (toolCall?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty else { return nil }
        let name = rawName.lowercased()
        let args = toolCall?["args"] as? [String: Any] ?? [:]

        // 内部任务清单/状态类工具不覆盖当前思考提示，避免无意义闪烁
        if name == "update_steps" || name == "manage_task" {
            return nil
        }

        switch name {
        case "read_file", "view_file":
            let path = firstString(in: args, keys: ["Path", "path", "AbsolutePath", "file_path"])
            if let path, path.lowercased().contains("inbox/") && path.lowercased().contains("context.json") {
                return BotActivity(botId: botId, kind: .readingContext, updatedAt: now)
            }
            return BotActivity(botId: botId, kind: .readingFile, detail: fileDisplayName(path), updatedAt: now)

        case "edit_file", "replace_file_content", "multi_replace_file_content":
            let path = firstString(in: args, keys: ["Path", "path", "TargetFile", "file_path"])
            return BotActivity(botId: botId, kind: .editingFile, detail: fileDisplayName(path), updatedAt: now)

        case "write_file", "write_to_file":
            let path = firstString(in: args, keys: ["Path", "path", "TargetFile", "file_path"])
            return BotActivity(botId: botId, kind: .writingFile, detail: fileDisplayName(path), updatedAt: now)

        case "run_command":
            let summary = summarizeCommandLine(firstString(in: args, keys: ["CommandLine", "command"]))
                ?? firstString(in: args, keys: ["toolSummary"])
            return BotActivity(botId: botId, kind: .runningCommand, detail: sanitizeDetail(summary), updatedAt: now)

        case "search_web", "web_search":
            return BotActivity(botId: botId, kind: .searchingWeb, updatedAt: now)

        case "grep_search", "find_by_name", "list_dir":
            return BotActivity(botId: botId, kind: .searchingFiles, updatedAt: now)

        case "invoke_subagent", "run_workflow":
            return BotActivity(botId: botId, kind: .delegatingSubtask, updatedAt: now)

        case "call_mcp_tool":
            let mcpTool = firstString(in: args, keys: ["ToolName", "tool_name", "name"]) ?? ""
            return mapMCPTool(mcpTool, botId: botId, now: now)

        default:
            // 直接命名的 MCP 工具（如 mcp_lulubot_reply 等）也一并友好映射
            if let mapped = mapMCPToolIfKnown(name, botId: botId, now: now) {
                return mapped
            }
            return BotActivity(botId: botId, kind: .callingTool, detail: sanitizeDetail(rawName), updatedAt: now)
        }
    }

    private static func mapMCPTool(_ toolName: String, botId: String, now: Date) -> BotActivity {
        let lower = toolName.lowercased()
        if let known = mapMCPToolIfKnown(lower, botId: botId, now: now) {
            return known
        }
        return BotActivity(botId: botId, kind: .callingTool, detail: sanitizeDetail(toolName), updatedAt: now)
    }

    private static func mapMCPToolIfKnown(_ lower: String, botId: String, now: Date) -> BotActivity? {
        if lower == "reply" || lower.hasSuffix("_reply") {
            return BotActivity(botId: botId, kind: .preparingReply, updatedAt: now)
        }
        if lower.hasPrefix("memory_") || lower.contains("_memory_") {
            return BotActivity(botId: botId, kind: .accessingMemory, updatedAt: now)
        }
        if lower.hasPrefix("subagent_") || lower.contains("_subagent_") {
            return BotActivity(botId: botId, kind: .managingSubagent, updatedAt: now)
        }
        if lower.hasPrefix("reminders_") || lower.contains("_reminders_") {
            return BotActivity(botId: botId, kind: .accessingReminders, updatedAt: now)
        }
        if lower.hasPrefix("calendar_") || lower.contains("_calendar_") {
            return BotActivity(botId: botId, kind: .accessingCalendar, updatedAt: now)
        }
        if lower.hasPrefix("notes_") || lower.contains("_notes_") {
            return BotActivity(botId: botId, kind: .accessingNotes, updatedAt: now)
        }
        if lower.hasPrefix("shortcuts_") || lower.contains("_shortcuts_") {
            return BotActivity(botId: botId, kind: .runningShortcut, updatedAt: now)
        }
        if lower.hasPrefix("clipboard_") || lower.contains("_clipboard_") {
            return BotActivity(botId: botId, kind: .accessingClipboard, updatedAt: now)
        }
        if lower == "system_open" || lower.hasSuffix("_system_open") {
            return BotActivity(botId: botId, kind: .openingTarget, updatedAt: now)
        }
        if lower == "render_card" || lower.hasSuffix("_render_card") {
            return BotActivity(botId: botId, kind: .askingUser, updatedAt: now)
        }
        if ["list_bots", "send_message", "create_bot", "update_bot", "delete_bot", "update_profile"].contains(lower) {
            return BotActivity(botId: botId, kind: .coordinatingBots, updatedAt: now)
        }
        return nil
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func fileDisplayName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return sanitizeDetail(name)
    }

    private static func summarizeCommandLine(_ line: String?) -> String? {
        guard let line, !line.isEmpty else { return nil }
        // 复合命令取第一个有意义的片段（跳过 cd / 环境变量赋值），如 `cd repo && swift test` → `swift test`
        let segments = line
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: "||", with: "\n")
            .split(whereSeparator: { $0 == "\n" || $0 == ";" || $0 == "|" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let chosen = segments.first { segment in
            let tokens = segment.split(whereSeparator: \.isWhitespace).drop { $0.contains("=") && !$0.hasPrefix("-") }
            guard let first = tokens.first else { return false }
            return first != "cd"
        } ?? segments.first ?? line
        let parts = chosen.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !parts.isEmpty else { return nil }
        let tokens = parts.drop(while: { $0.contains("=") && !$0.hasPrefix("-") })
        let meaningful = Array((tokens.isEmpty ? parts[...] : tokens).prefix(commandMaxTokens))
        guard let first = meaningful.first else { return nil }
        // 可执行文件与长路径参数只保留文件名，例如 `/usr/bin/swift test` → `swift test`
        let shortened = [URL(fileURLWithPath: first).lastPathComponent] + meaningful.dropFirst().map { arg in
            arg.contains("/") && arg.count > 24 ? URL(fileURLWithPath: arg).lastPathComponent : arg
        }
        return shortened.joined(separator: " ")
    }

    private static func sanitizeDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        return singleLine.count > Self.detailMaxLength ? String(singleLine.prefix(Self.detailMaxLength)) + "…" : singleLine
    }
}
