import Foundation
import Testing
@testable import LuluBotCore

@Suite("登录 shell 启动 Agent")
struct LoginShellTests {
    private func makeZDotDir(rc: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-shell-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try rc.write(to: dir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        return dir
    }

    @Test("env 前缀转成 shell 内的 unset / export，命令名不加引号以便展开 alias，参数安全引用")
    func wrapCommand() {
        let wrapped = LoginShell.wrap(
            ["/usr/bin/env", "-u", "CLAUDE_CONFIG_DIR", "GIT_EDITOR=true", "MCP_TOOL_TIMEOUT=1800000", "claude2", "--settings", #"{"a": "it's"}"#],
            shell: "/bin/zsh"
        )
        #expect(wrapped == [
            "/bin/zsh", "+m", "-ilc",
            #"unset CLAUDE_CONFIG_DIR; export GIT_EDITOR=true MCP_TOOL_TIMEOUT=1800000; claude2 --settings '{"a": "it'\''s"}'"#
        ])
        // 没有 env 前缀的命令直接交给 shell
        #expect(LoginShell.wrap(["~/bin/agy", "--mode", "auto"], shell: "/bin/zsh") == ["/bin/zsh", "+m", "-ilc", "~/bin/agy --mode auto"])
    }

    @Test("run 使用包装后的完整参数执行命令并返回标准输出")
    func runExecutesWrappedCommandAndReturnsOutput() throws {
        // 直接走 LoginShell.run：若 wrap 与 run 的参数下标错位，这里会执行失败或拿不到输出
        let output = try LoginShell.run(["/bin/echo", "login-shell-run-ok"], timeout: 10)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "login-shell-run-ok")
    }

    @Test(".zshrc 里的函数与 alias 可以作为 Agent 命令运行，并带上 LuluBot 设置的环境变量")
    func runsShellFunctionsAndAliases() throws {
        let zdotdir = try makeZDotDir(rc: """
        fakeagent() { echo "fn:$*:$GIT_EDITOR:${CLAUDE_CONFIG_DIR-unset}" }
        alias fakealias='echo alias'
        export CLAUDE_CONFIG_DIR=/from/zshrc
        """)
        defer { try? FileManager.default.removeItem(at: zdotdir) }
        let env = ["ZDOTDIR": zdotdir.path]

        let fn = LoginShell.wrap(["/usr/bin/env", "-u", "CLAUDE_CONFIG_DIR", "GIT_EDITOR=true", "fakeagent", "a b"], shell: "/bin/zsh")
        let fnOutput = try ProcessRunner.run(executable: fn[0], arguments: Array(fn.dropFirst()), timeout: 10, extraEnvironment: env)
        // LuluBot 的环境设置在 .zshrc 之后生效，不会被 .zshrc 覆盖
        #expect(fnOutput.contains("fn:a b:true:unset"))

        let alias = LoginShell.wrap(["fakealias", "x"], shell: "/bin/zsh")
        let aliasOutput = try ProcessRunner.run(executable: alias[0], arguments: Array(alias.dropFirst()), timeout: 10, extraEnvironment: env)
        #expect(aliasOutput.contains("alias x"))

        #expect(LoginShell.commandExists("fakeagent", shell: "/bin/zsh", environment: env))
        #expect(LoginShell.commandExists("fakealias", shell: "/bin/zsh", environment: env))
        #expect(!LoginShell.commandExists("lulubot-no-such-agent", shell: "/bin/zsh", environment: env))
    }

    @Test("探测用的登录 shell 关闭作业控制（+m）：MCP 进程带控制终端，Process 会把子进程放进新进程组，开着作业控制的交互 zsh 会被 SIGTTIN 挂起到超时")
    func probeDisablesJobControl() {
        let args = LoginShell.probeArguments("command -v x")
        #expect(args == ["+m", "-ilc", "command -v x"])
    }

    @Test("缓存为不可用后命令变得可用（如探测偶发超时）：isAvailable 仍读缓存，recheck 绕过缓存重新探测并更新缓存")
    func recheckBypassesNegativeCache() throws {
        let name = "lulubot-recheck-\(UUID().uuidString.prefix(8).lowercased())"
        let empty = try makeZDotDir(rc: "")
        let defined = try makeZDotDir(rc: "\(name)() { : }")
        defer {
            try? FileManager.default.removeItem(at: empty)
            try? FileManager.default.removeItem(at: defined)
        }
        #expect(!LoginShell.isAvailable(name, shell: "/bin/zsh", environment: ["ZDOTDIR": empty.path]))
        #expect(!LoginShell.isAvailable(name, shell: "/bin/zsh", environment: ["ZDOTDIR": defined.path]))
        #expect(LoginShell.recheck(name, shell: "/bin/zsh", environment: ["ZDOTDIR": defined.path]))
        #expect(LoginShell.isAvailable(name, shell: "/bin/zsh", environment: ["ZDOTDIR": empty.path]))
    }
}
