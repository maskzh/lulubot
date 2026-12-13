import Foundation

/// 会话开始时召回 Bot 记忆（本 Bot 的与所有 Bot 共享的）的钩子：Claude Code / Codex / agy 的 SessionStart 调用 `ai-memory boot --quiet`，
/// 输出作为上下文注入会话。boot 只读、毫秒级；数据库缺失、本 Bot 无记忆（boot 会回退到其他 Bot 的全局记忆）
/// 或 ai-memory 不存在时都静默空输出，绝不阻塞会话启动。
/// 只写入 Bot 自己的工作区，不改 Agent 的全局配置
public enum MemoryBootHook {
    /// 入口脚本在 Bot 工作区内的相对路径
    static let scriptRelativePath = ".lulubot/memory-boot.sh"
    /// 钩子超时（boot 本身毫秒级，这里只是兜底）
    static let timeoutSeconds = 5
    /// 召回的记忆条数上限（本 Bot 与共享记忆各自独立计数）
    static let recallLimit = 10
    /// 所有 Bot 共享的记忆 namespace，会话开始时在本 Bot 记忆之后一并召回
    public static let sharedNamespace = "shared"

    /// 内置记忆库位置（与 memory MCP 一致）
    public struct Location: Sendable {
        /// 所有 Bot 共用的记忆数据库
        public var database: URL
        /// ai-memory 使用的独立 HOME，不读取用户自己的 ai-memory 配置
        public var home: URL

        public init(database: URL, home: URL) {
            self.database = database
            self.home = home
        }
    }

    static func scriptURL(workspace: URL) -> URL {
        workspace.appendingPathComponent(scriptRelativePath)
    }

    /// agy 插件 hooks.json 中的 SessionStart 处理器
    static func agyHandler(workspace: URL) -> [String: Any] {
        ["type": "command", "command": "\(ProgressHookInstaller.shellQuoted(scriptURL(workspace: workspace).path)) agy", "timeout": timeoutSeconds]
    }

    /// 写入（或更新）入口脚本
    static func writeScript(namespace: String, memoryPath: String, location: Location, workspace: URL, fileManager: FileManager = .default) throws {
        let q = ProgressHookInstaller.shellQuoted
        // 参数 agy：输出 agy SessionStart 约定的 JSON（injectSteps 系统消息），agy 钩子失败即拒绝，任何情况都要输出合法 JSON；
        // 无参数：Claude Code / Codex 直接把纯文本 stdout 作为会话上下文
        // 原始字符串：脚本内容（含 awk 的 JSON 转义）原样写出，避免 Swift 再转义一层
        let script = #"""
        #!/bin/sh
        # Lulu Bot 自动生成：会话开始时召回本 Bot 的记忆。请勿手动修改，Lulu Bot 启动时会重新生成。
        # 任何异常（如 Lulu Bot 已移动或卸载、记忆库缺失）都静默空输出，不影响会话启动。
        mode="$1"
        emit() {
          if [ "$mode" = agy ]; then
            if [ -n "$1" ]; then
              escaped=$(printf '%s' "$1" | awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, ""); if (NR > 1) printf "%s", "\\n"; print }')
              printf '{"injectSteps":[{"systemMessage":{"systemMessage":"%s"}}]}\n' "$escaped"
            else
              printf '{}\n'
            fi
          elif [ -n "$1" ]; then
            printf '%s\n' "$1"
          fi
          exit 0
        }
        # 定时任务后台会话只做定时任务，不召回记忆
        case "$\#(Bot.sessionKeyEnvName)" in *\#(Bot.scheduleSessionMarker)*) emit "" ;; esac
        memory=\#(q(memoryPath))
        db=\#(q(location.database.path))
        [ -x "$memory" ] && [ -f "$db" ] || emit ""
        recall() {
          out=$(HOME=\#(q(location.home.path)) "$memory" boot --quiet --namespace "$1" --limit "$2" --db "$db" 2>/dev/null) || return 0
          # namespace 没有记忆时 boot 会回退加载全局记忆（所有 Bot 共用一个库，会串到别的 Bot），库不可用时也只有警告头：都丢弃
          case "$out" in
            *"(fallback:"*|*"db unavailable"*) ;;
            *) printf '%s' "$out" ;;
          esac
        }
        own=$(recall \#(q(namespace)) \#(recallLimit))
        shared=$(recall \#(q(sharedNamespace)) \#(recallLimit))
        if [ -n "$own" ] && [ -n "$shared" ]; then
          emit "$own
        $shared"
        fi
        emit "$own$shared"

        """#
        let url = scriptURL(workspace: workspace)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: location.home, withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try script.write(to: url, atomically: true, encoding: .utf8)
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// 合并 SessionStart 钩子（Claude Code / Codex 格式相同）：去掉旧的鹿鹿条目，enabled 时追加一条，保留用户自己的钩子
    static func merge(into existing: [String: Any], workspace: URL, enabled: Bool) -> [String: Any] {
        var settings = existing
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        var groups = (hooks["SessionStart"] as? [[String: Any]] ?? []).filter { !isOurs($0) }
        if enabled {
            groups.append(["hooks": [[
                "type": "command",
                "command": ProgressHookInstaller.shellQuoted(scriptURL(workspace: workspace).path),
                "timeout": timeoutSeconds
            ]]])
        }
        hooks["SessionStart"] = groups.isEmpty ? nil : groups
        settings["hooks"] = hooks
        return settings
    }

    private static func isOurs(_ group: [String: Any]) -> Bool {
        let handlers = group["hooks"] as? [[String: Any]] ?? []
        return handlers.contains { ($0["command"] as? String)?.contains(scriptRelativePath) == true }
    }
}
