import AgentBotCore
import Darwin
import Foundation

/// 识别调用方是哪个 Bot：优先读 MCP 配置里的 AGENTBOT_BOT_ID，否则沿父进程链匹配工作目录
/// （agy 的插件是全局的，只能靠启动它的 Agent 所在目录识别）
enum BotIdentity {
    /// 沿父进程链向上查找的最大层数
    private static let maxAncestorDepth = 8

    static func resolve(in bots: [Bot], environment: [String: String] = ProcessInfo.processInfo.environment) -> Bot? {
        if let id = environment["AGENTBOT_BOT_ID"], let bot = bots.first(where: { $0.id == id }) {
            return bot
        }
        var pid = getppid()
        for _ in 0..<maxAncestorDepth where pid > 1 {
            if let cwd = workingDirectory(of: pid), let bot = match(cwd: cwd, in: bots) {
                return bot
            }
            pid = parentPid(of: pid)
        }
        return nil
    }

    static func match(cwd: String, in bots: [Bot]) -> Bot? {
        let normalized = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
        return bots.first { bot in
            let ws = URL(fileURLWithPath: bot.workspacePath).standardizedFileURL.resolvingSymlinksInPath().path
            return normalized == ws || normalized.hasPrefix(ws + "/")
        }
    }

    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    private static func parentPid(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }
}
