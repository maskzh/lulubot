#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// 调用方识别线索：沿父进程链收集各祖先进程的工作目录，交给 server 匹配 Bot 工作区
/// （agy 的插件是全局的，只能靠启动它的 Agent 所在目录识别）
enum BotIdentity {
    /// 沿父进程链向上查找的最大层数
    private static let maxAncestorDepth = 8

    static func ancestorDirectories() -> [String] {
        var directories: [String] = []
        var pid = getppid()
        for _ in 0..<maxAncestorDepth where pid > 1 {
            if let cwd = workingDirectory(of: pid) { directories.append(cwd) }
            pid = parentPid(of: pid)
        }
        return directories
    }

    #if canImport(Darwin)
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
    #else
    private static func workingDirectory(of pid: pid_t) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd")
    }

    /// `/proc/<pid>/stat` 形如 `pid (comm) state ppid ...`，comm 里可能有空格，从最后一个右括号之后解析
    private static func parentPid(of pid: pid_t) -> pid_t {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return 0 }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        return fields.count > 1 ? pid_t(fields[1]) ?? 0 : 0
    }
    #endif
}
