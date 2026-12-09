import Foundation

/// 统一的「实时过程」钩子安装器：所有支持生命周期钩子的 Agent（agy、Claude Code）共用
/// 同一个 POSIX sh 入口脚本 + 同一个解析器（`lulubot-mcp hook`），差异只在「钩子配置写在哪里」。
///
/// 可靠性约束（agy 的钩子是 fail-closed：命令缺失、超时、空输出都会拒绝工具执行）：
/// - 入口脚本只依赖 `/bin/sh` 与 `cat`，**立即**输出放行结果并退出，状态上报放到后台异步执行，不阻塞 Agent
/// - `lulubot-mcp` 不存在（鹿鹿被移动 / 卸载）或执行失败时静默跳过，绝不影响工具执行
/// - 只写入 Bot 自己的工作区，不改 Agent 的全局配置，也不进入编码子 Agent 的目标仓库
enum ProgressHookInstaller {
    /// 入口脚本在 Bot 工作区内的相对路径
    static let scriptRelativePath = ".lulubot/progress-hook.sh"
    /// Claude Code statusLine 用量上报脚本在 Bot 工作区内的相对路径
    static let statusLineRelativePath = ".lulubot/statusline.sh"
    /// agy 钩子在 hooks.json 中的名字
    static let agyHookName = "lulubot-progress"
    /// 单个钩子的超时（入口脚本本身毫秒级返回，这里只是兜底）
    static let timeoutSeconds = 5

    /// 入口脚本向 Agent 回写的内容
    enum Reply: String {
        /// agy PreToolUse 必须显式放行（不改变 Agent 自身的权限判断）
        case allow
        /// agy 其余事件约定输出空对象
        case empty
        /// Claude Code：退出码 0 且无输出即放行
        case none
    }

    static func scriptURL(workspace: URL) -> URL {
        workspace.appendingPathComponent(scriptRelativePath)
    }

    static func command(workspace: URL, reply: Reply) -> String {
        "\(shellQuoted(scriptURL(workspace: workspace).path)) \(reply.rawValue)"
    }

    /// 写入（或更新）入口脚本
    static func writeScript(
        botId: String,
        helpers: LuluBotHelpers,
        workspace: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws {
        var reportArgs = "hook --bot-id \(shellQuoted(botId))"
        if let home = environment[BotStore.homeEnvName], !home.isEmpty {
            reportArgs += " --home \(shellQuoted(home))"
        }
        let script = """
        #!/bin/sh
        # Lulu Bot 自动生成：Agent 实时过程状态钩子。请勿手动修改，Lulu Bot 启动时会重新生成。
        # 始终立即放行并退出；状态上报在后台异步执行，任何异常（如 Lulu Bot 已移动或卸载）都不会影响 Agent。
        mcp=\(shellQuoted(helpers.mcpPath))
        payload=$(cat 2>/dev/null)
        if [ -x "$mcp" ]; then
          printf '%s' "$payload" | "$mcp" \(reportArgs) >/dev/null 2>&1 &
        fi
        case "$1" in
          allow) printf '%s\\n' '{"decision":"allow"}' ;;
          empty) printf '%s\\n' '{}' ;;
        esac
        exit 0

        """
        let url = scriptURL(workspace: workspace)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try script.write(to: url, atomically: true, encoding: .utf8)
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// agy：钩子随工作区插件加载（插件根目录 hooks.json）
    static func agyHooksConfig(workspace: URL) -> [String: Any] {
        func handler(_ reply: Reply) -> [String: Any] {
            ["type": "command", "command": command(workspace: workspace, reply: reply), "timeout": timeoutSeconds]
        }
        return [
            agyHookName: [
                "enabled": true,
                "SessionStart": [handler(.empty)],
                "PreInvocation": [handler(.empty)],
                "PreToolUse": [["matcher": "*", "hooks": [handler(.allow)]]],
                "PostToolUse": [["matcher": "*", "hooks": [handler(.empty)]]],
                "Stop": [handler(.empty)]
            ]
        ]
    }

    /// Claude Code（`.claude/settings.local.json`）与 Codex（`.codex/hooks.json`）格式相同：合并 hooks，保留用户自己的其他钩子
    static func mergeClaudeHooks(into existing: [String: Any], workspace: URL) -> [String: Any] {
        var settings = existing
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        let ours: [String: Any] = [
            "type": "command",
            "command": command(workspace: workspace, reply: .none),
            "timeout": timeoutSeconds
        ]
        let events: [(name: String, usesMatcher: Bool)] = [
            ("SessionStart", false), ("UserPromptSubmit", false), ("PreToolUse", true), ("PostToolUse", true), ("Stop", false)
        ]
        for event in events {
            let groups = (hooks[event.name] as? [[String: Any]] ?? []).filter { !isOurs($0) }
            var group: [String: Any] = ["hooks": [ours]]
            if event.usesMatcher { group["matcher"] = "*" }
            hooks[event.name] = groups + [group]
        }
        settings["hooks"] = hooks
        return settings
    }

    /// 写入（或更新）Claude Code statusLine 上报脚本，返回可直接写入配置的命令字符串
    @discardableResult
    static func writeStatusLineScript(
        in workspaceDir: URL,
        botId: String,
        mcpBinary: String,
        homePath: String?,
        fileManager: FileManager = .default
    ) throws -> String {
        var reportArgs = "statusline --bot-id \(shellQuoted(botId))"
        if let homePath, !homePath.isEmpty {
            reportArgs += " --home \(shellQuoted(homePath))"
        }
        let script = """
        #!/bin/sh
        # Lulu Bot 自动生成：Claude Code statusLine 用量上报脚本。请勿手动修改，Lulu Bot 启动时会重新生成。
        # 始终立即退出不阻塞 Claude TUI；用量上报在后台异步执行。
        mcp=\(shellQuoted(mcpBinary))
        payload=$(cat 2>/dev/null)
        if [ -x "$mcp" ]; then
          printf '%s' "$payload" | "$mcp" \(reportArgs) >/dev/null 2>&1 &
        fi
        exit 0

        """
        let url = workspaceDir.appendingPathComponent(statusLineRelativePath)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try script.write(to: url, atomically: true, encoding: .utf8)
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return shellQuoted(url.path)
    }

    /// 将 LuluBot 托管的 statusLine 合并进 Claude Code 本地设置：未配置或已是托管脚本时写入/更新，保留用户自定义配置
    static func mergeClaudeStatusLine(into settings: inout [String: Any], command: String) {
        if let existing = settings["statusLine"] {
            guard let dict = existing as? [String: Any],
                  let currentCommand = dict["command"] as? String,
                  currentCommand.contains(statusLineRelativePath) else {
                return
            }
        }
        settings["statusLine"] = [
            "type": "command",
            "command": command
        ]
    }

    /// Pi 过程扩展在 Bot 工作区内的相对路径（项目扩展，随 `--approve` 加载）
    static let piExtensionRelativePath = ".pi/extensions/lulubot-progress.ts"

    /// Pi 没有命令式钩子：写一个工作区扩展，把生命周期事件按 Claude Code 钩子格式（snake_case）转给同一个入口脚本。
    /// 工具名换成 Claude Code 的名字，复用同一套解析；上报异步、出错静默，不影响 Pi
    static func writePiExtension(workspace: URL, fileManager: FileManager = .default) throws {
        let source = """
        // Lulu Bot 自动生成：把 Pi 的生命周期事件转给过程钩子脚本。请勿手动修改，Lulu Bot 启动时会重新生成。
        import { spawn } from "node:child_process";

        const SCRIPT = \(jsonString(scriptURL(workspace: workspace).path));
        const TOOL_NAMES: Record<string, string> = { read: "Read", edit: "Edit", write: "Write", bash: "Bash", grep: "Grep", find: "Glob", ls: "LS" };

        export default function (pi: any) {
          const args = new Map<string, unknown>();
          const modelId = (model: any) => (typeof model?.id === "string" && model.id.trim() ? model.id.trim() : undefined);
          const report = (payload: Record<string, unknown>, ctx: any) => {
            try {
              const model = modelId(ctx?.model);
              const child = spawn(SCRIPT, [], { stdio: ["pipe", "ignore", "ignore"], detached: true });
              child.on("error", () => {});
              child.stdin.on("error", () => {});
              child.stdin.end(JSON.stringify({ session_id: ctx?.sessionManager?.getSessionId?.(), ...(model ? { model } : {}), ...payload }));
              child.unref();
            } catch {}
          };
          const tool = (name: string) => TOOL_NAMES[name] ?? name;
          pi.on("session_start", (_event: any, ctx: any) => { report({ hook_event_name: "SessionStart" }, ctx); });
          pi.on("model_select", (event: any, ctx: any) => {
            const selected = modelId(event?.model);
            report({ hook_event_name: "ModelSelect", ...(selected ? { model: selected } : {}) }, ctx);
          });
          pi.on("before_agent_start", (_event: any, ctx: any) => { report({ hook_event_name: "UserPromptSubmit" }, ctx); });
          pi.on("tool_execution_start", (event: any, ctx: any) => {
            args.set(event.toolCallId, event.args ?? {});
            report({ hook_event_name: "PreToolUse", tool_name: tool(event.toolName), tool_input: event.args ?? {} }, ctx);
          });
          pi.on("tool_execution_end", (event: any, ctx: any) => {
            const input = args.get(event.toolCallId) ?? {};
            args.delete(event.toolCallId);
            report({ hook_event_name: "PostToolUse", tool_name: tool(event.toolName), tool_input: input }, ctx);
          });
          pi.on("agent_settled", (_event: any, ctx: any) => { report({ hook_event_name: "Stop" }, ctx); });
        }

        """
        let url = workspace.appendingPathComponent(piExtensionRelativePath)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != source {
            try source.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// 字符串的 JSON（亦即 TypeScript）字面量
    private static func jsonString(_ value: String) -> String {
        (try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { String($0.dropFirst().dropLast()) } ?? "\"\""
    }

    /// 识别由鹿鹿写入的钩子分组（按入口脚本路径特征）
    private static func isOurs(_ group: [String: Any]) -> Bool {
        let handlers = group["hooks"] as? [[String: Any]] ?? []
        return handlers.contains { ($0["command"] as? String)?.contains(scriptRelativePath) == true }
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
