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
            ("UserPromptSubmit", false), ("PreToolUse", true), ("PostToolUse", true), ("Stop", false)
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

    /// 识别由鹿鹿写入的钩子分组（按入口脚本路径特征）
    private static func isOurs(_ group: [String: Any]) -> Bool {
        let handlers = group["hooks"] as? [[String: Any]] ?? []
        return handlers.contains { ($0["command"] as? String)?.contains(scriptRelativePath) == true }
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
