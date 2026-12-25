import Foundation

/// 清理宿主 CLI / Agent / Herdr / Bot 会话注入到 LuluBot 进程的环境变量
public enum ProcessEnvironmentSanitizer {
    /// 需要剥离的宿主 Agent / Herdr / Bot 会话变量精确名称
    public static let strippedExactKeys: Set<String> = [
        /// Claude Code 标记当前进程运行在 Claude Code 内
        "CLAUDECODE",
        /// Herdr 会话名
        "HC_SESSION",
        /// Herdr 作用域
        "HC_SCOPE",
        /// Herdr 终端标识
        "HC_TERMINAL_ID",
        /// Herdr 终端 socket 路径
        "HC_TERMINAL_SOCKET",
        /// Herdr 运行时类型
        "HC_RUNTIME",
        /// Herdr 责任进程 PID
        "_HC_RESPONSIBLE_PID",
        /// LuluBot Bot 会话 ID（只应传给 MCP / 钩子，不应透传给 App）
        "LULUBOT_BOT_ID",
        /// LuluBot Bot 会话密钥（只应传给 MCP / 钩子，不应透传给 App）
        "LULUBOT_SESSION_KEY"
    ]

    /// 需要剥离的宿主 Agent 变量名称前缀
    public static let strippedPrefixes: [String] = [
        /// Antigravity 宿主注入的变量前缀
        "ANTIGRAVITY_",
        /// Claude Code 宿主注入的变量前缀
        "CLAUDE_CODE_",
        /// Codex 宿主注入的变量前缀
        "CODEX_"
    ]

    /// 判断环境变量名是否属于需要剥离的污染变量
    public static func shouldStrip(_ key: String) -> Bool {
        strippedExactKeys.contains(key) || strippedPrefixes.contains { key.hasPrefix($0) }
    }

    /// 返回移除污染变量后的环境变量表；开发者显式传入的 LULUBOT_HOME 等隔离变量保持不变
    public static func sanitized(_ environment: [String: String]) -> [String: String] {
        environment.filter { !shouldStrip($0.key) }
    }

    /// 从当前进程环境中移除污染变量（仅 Darwin 非 iOS 平台生效）
    public static func sanitizeCurrentProcess() {
        #if canImport(Darwin) && !os(iOS)
        for key in ProcessInfo.processInfo.environment.keys where shouldStrip(key) {
            unsetenv(key)
        }
        #endif
    }
}
