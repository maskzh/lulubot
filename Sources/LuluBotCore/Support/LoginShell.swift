import Foundation

/// 用户登录 shell：Agent 命令统一交给它执行，.zshrc 里的 alias、函数与环境变量和终端里一致
public enum LoginShell {
    /// 登录 shell 路径：账户记录 > $SHELL > /bin/zsh
    public static let path: String = {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let value = String(cString: shell)
            if !value.isEmpty { return value }
        }
        return ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
    }()

    /// 探测命令时等待 shell 加载 .zshrc 的超时（秒）
    static let probeTimeout: TimeInterval = 10

    /// 无需引号的参数字符（~ 保留给 shell 展开为家目录）
    private static let safeCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./~-")

    /// 命令可用性缓存（按命令名）：探测要加载 .zshrc，不能每次界面刷新都跑一遍
    private static let cache = AvailabilityCache()

    /// `[/usr/bin/env [-u 名]… [名=值]…] 命令 参数…` → `[shell, -ilc, 脚本]`。
    /// /usr/bin/env 只能执行真实文件、调不到 shell 函数，所以环境设置改为脚本里的 unset / export，并在 .zshrc 之后生效；
    /// 命令名不加引号，alias 才能展开
    public static func wrap(_ command: [String], shell: String = path) -> [String] {
        var rest = command[...]
        var unsets: [String] = []
        var exports: [String] = []
        if rest.first == "/usr/bin/env" {
            rest = rest.dropFirst()
            while let token = rest.first {
                if token == "-u", rest.count > 1 {
                    unsets.append(rest[rest.index(after: rest.startIndex)])
                    rest = rest.dropFirst(2)
                } else if let eq = token.firstIndex(of: "="), eq != token.startIndex {
                    exports.append("\(token[..<eq])=\(quote(String(token[token.index(after: eq)...])))")
                    rest = rest.dropFirst()
                } else {
                    break
                }
            }
        }
        var parts: [String] = []
        if !unsets.isEmpty { parts.append("unset " + unsets.joined(separator: " ")) }
        if !exports.isEmpty { parts.append("export " + exports.joined(separator: " ")) }
        if let name = rest.first {
            let words = [name.contains("=") ? quote(name, force: true) : quote(name)] + rest.dropFirst().map { quote($0) }
            parts.append(words.joined(separator: " "))
        }
        return [shell, "-ilc", parts.joined(separator: "; ")]
    }

    /// 命令在登录 shell 中是否可用（可执行文件、alias 或函数），结果缓存
    public static func isAvailable(_ name: String, shell: String = path, environment: [String: String] = [:]) -> Bool {
        if let cached = cache.value(for: name) { return cached }
        return recheck(name, shell: shell, environment: environment)
    }

    /// 绕过缓存重新探测并更新缓存。探测偶发超时会把「不可用」缓存到进程退出，真正启动 Agent 前用它兜底
    @discardableResult
    public static func recheck(_ name: String, shell: String = path, environment: [String: String] = [:]) -> Bool {
        let exists = commandExists(name, shell: shell, environment: environment)
        cache.set(exists, for: name)
        return exists
    }

    /// 后台重新探测并刷新缓存（App 启动、Agent 配置变更时调用，界面读取时就不用等 shell）
    public static func refresh(_ names: [String]) {
        for name in Set(names) where !name.isEmpty {
            recheck(name)
        }
    }

    /// 启动者（如在 Claude Code 终端里 open 鹿鹿）带进来的 Agent 会话身份变量。
    /// 留着会被 herdr 与 Bot 终端继承：Bot 里的 Claude 会自认是子会话、不保存对话记录，重启后接不上
    public static func inheritedAgentSessionKeys(in environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        environment.keys.filter { $0 == "CLAUDECODE" || $0.hasPrefix("CLAUDE_CODE_") }
    }

    /// 在登录 shell 中执行命令并返回输出（如查询 --version）
    public static func run(_ command: [String], timeout: TimeInterval) throws -> String {
        let wrapped = wrap(command)
        return try ProcessRunner.run(executable: wrapped[0], arguments: probeArguments(wrapped[2]), timeout: timeout)
    }

    /// 探测与一次性查询用的 shell 参数：关闭作业控制（+m）。
    /// MCP 进程继承了 Bot 终端作为控制终端，Process 又把子进程放进新进程组；开着作业控制的交互 zsh
    /// 发现自己不在前台进程组会去读终端、被 SIGTTIN 挂起直到超时，命令就被误判为未安装
    static func probeArguments(_ script: String) -> [String] {
        ["+m", "-ilc", script]
    }

    /// 不走缓存的探测；environment 供测试指定 ZDOTDIR
    static func commandExists(_ name: String, shell: String, environment: [String: String]) -> Bool {
        guard !name.isEmpty else { return false }
        let script = "command -v \(quote(name, force: true)) >/dev/null 2>&1 && echo found"
        let output = try? ProcessRunner.run(executable: shell, arguments: probeArguments(script), timeout: probeTimeout, extraEnvironment: environment)
        return output?.split(whereSeparator: \.isNewline).contains("found") ?? false
    }

    static func quote(_ value: String, force: Bool = false) -> String {
        if !force, !value.isEmpty, value.unicodeScalars.allSatisfy(safeCharacters.contains) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private final class AvailabilityCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Bool] = [:]

        func value(for name: String) -> Bool? {
            lock.withLock { values[name] }
        }

        func set(_ value: Bool, for name: String) {
            lock.withLock { values[name] = value }
        }
    }
}
