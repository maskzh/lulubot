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
            "/bin/zsh", "-ilc",
            #"unset CLAUDE_CONFIG_DIR; export GIT_EDITOR=true MCP_TOOL_TIMEOUT=1800000; claude2 --settings '{"a": "it'\''s"}'"#
        ])
        // 没有 env 前缀的命令直接交给 shell
        #expect(LoginShell.wrap(["~/bin/agy", "--mode", "auto"], shell: "/bin/zsh") == ["/bin/zsh", "-ilc", "~/bin/agy --mode auto"])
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
}
