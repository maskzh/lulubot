import Foundation
import Testing
@testable import LuluBotCore

@Suite("环境变量清理")
struct ProcessEnvironmentSanitizerTests {
    @Test("剥离宿主 Agent / Herdr / Bot 会话变量，保留隔离变量与普通变量")
    func sanitizedEnvironment() {
        let input = [
            "CLAUDECODE": "1",
            "HC_SESSION": "lulubot",
            "HC_SCOPE": "a",
            "HC_TERMINAL_ID": "t1",
            "HC_TERMINAL_SOCKET": "/tmp/sock",
            "HC_RUNTIME": "herdr",
            "_HC_RESPONSIBLE_PID": "123",
            "LULUBOT_BOT_ID": "bot-1",
            "LULUBOT_SESSION_KEY": "secret",
            "ANTIGRAVITY_FOO": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CODEX_SANDBOX": "1",
            // 开发者显式传入的隔离与调试变量必须保留
            "LULUBOT_HOME": "/tmp/lulubot-dev",
            "LULUBOT_DEBUG_UI": "1",
            "LULUBOT_SNAPSHOT_DIR": "/tmp/snap",
            "LULUBOT_SERVER_BIN": "/tmp/lulubot",
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/test"
        ]
        let result = ProcessEnvironmentSanitizer.sanitized(input)
        #expect(result == [
            "LULUBOT_HOME": "/tmp/lulubot-dev",
            "LULUBOT_DEBUG_UI": "1",
            "LULUBOT_SNAPSHOT_DIR": "/tmp/snap",
            "LULUBOT_SERVER_BIN": "/tmp/lulubot",
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/test"
        ])
    }

    @Test("shouldStrip 按精确名与前缀判断")
    func shouldStrip() {
        for key in ["CLAUDECODE", "HC_SESSION", "_HC_RESPONSIBLE_PID", "LULUBOT_BOT_ID", "LULUBOT_SESSION_KEY"] {
            #expect(ProcessEnvironmentSanitizer.shouldStrip(key))
        }
        for key in ["ANTIGRAVITY_X", "CLAUDE_CODE_", "CODEX_HOME"] {
            #expect(ProcessEnvironmentSanitizer.shouldStrip(key))
        }
        for key in ["LULUBOT_HOME", "LULUBOT_DEBUG_UI", "ANTHROPIC_API_KEY", "HC", "CODEX"] {
            #expect(!ProcessEnvironmentSanitizer.shouldStrip(key))
        }
    }

    #if canImport(Darwin) && !os(iOS)
    @Test("sanitizeCurrentProcess 清理当前进程环境中的污染变量并保留隔离变量")
    func sanitizeCurrentProcess() {
        let pollutedKey = "ANTIGRAVITY_SANITIZER_TEST"
        let claudeKey = "CLAUDECODE"
        let keepKey = "LULUBOT_HOME"
        let oldPolluted = ProcessInfo.processInfo.environment[pollutedKey]
        let oldClaude = ProcessInfo.processInfo.environment[claudeKey]
        let oldKeep = ProcessInfo.processInfo.environment[keepKey]
        defer {
            restoreEnv(pollutedKey, oldPolluted)
            restoreEnv(claudeKey, oldClaude)
            restoreEnv(keepKey, oldKeep)
        }
        setenv(pollutedKey, "1", 1)
        setenv(claudeKey, "1", 1)
        setenv(keepKey, "/tmp/lulubot-keep", 1)
        ProcessEnvironmentSanitizer.sanitizeCurrentProcess()
        #expect(ProcessInfo.processInfo.environment[pollutedKey] == nil)
        #expect(ProcessInfo.processInfo.environment[claudeKey] == nil)
        #expect(ProcessInfo.processInfo.environment[keepKey] == "/tmp/lulubot-keep")
    }
    #endif

    private func restoreEnv(_ key: String, _ value: String?) {
        if let value {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
    }
}
