import Testing
@testable import LuluBotCore

@Suite("外部 Agent 版本号解析")
struct AgentVersionTests {
    @Test("Claude 样式：去掉括号与命令说明")
    func claudeStyle() {
        #expect(ExternalAgent.versionNumber(from: "2.1.332 (Claude Code)") == "2.1.332")
    }

    @Test("Codex 样式：去掉命令名前缀")
    func codexStyle() {
        #expect(ExternalAgent.versionNumber(from: "codex-cli 0.172.0") == "0.172.0")
    }

    @Test("纯版本号原样返回")
    func plainVersion() {
        #expect(ExternalAgent.versionNumber(from: "1.5.20") == "1.5.20")
    }

    @Test("没有版本号时返回 nil")
    func noVersion() {
        #expect(ExternalAgent.versionNumber(from: "no version here") == nil)
    }
}
