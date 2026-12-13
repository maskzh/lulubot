import Foundation
import Testing
@testable import LuluBotCore

@Suite("立即发送：补键策略、菜单文案与旧数据兼容")
struct SendNowTests {
    @Test("各 Agent 的补键序列")
    func plansPerIntegration() {
        // Claude Code 补 ⌃↩：当前工具转后台，不打断本轮
        #expect(SendNowPlan.plan(for: .claudeCode).steps == [.waitForQueue, .press(["ctrl+enter"])])
        // Codex 补 esc：打断当前轮并立刻提交插话
        #expect(SendNowPlan.plan(for: .codex).steps == [.waitForQueue, .press(["esc"])])
        // Pi 先 esc 中止当前运行，等回到空闲后再用 ↩ 提交退回输入框的消息
        #expect(SendNowPlan.plan(for: .pi).steps == [.waitForQueue, .press(["esc"]), .waitUntilIdle, .press(["enter"])])
        // agy 的工具最多 10s 就转后台，插话会在下个工具边界自动送达，不用补键
        #expect(SendNowPlan.plan(for: .agy).steps.isEmpty)
    }

    @Test("菜单副标题按 Agent 区分")
    func menuHints() {
        let insert = L("插入当前任务，不打断", "Insert into the current task without interrupting")
        let interrupt = L("中断当前步骤后发送", "Interrupt the current step, then send")
        #expect(AgentIntegration.claudeCode.sendNowHint == insert)
        #expect(AgentIntegration.agy.sendNowHint == insert)
        #expect(AgentIntegration.codex.sendNowHint == interrupt)
        #expect(AgentIntegration.pi.sendNowHint == interrupt)
    }

    @Test("补充记录：旧 JSON 没有 sendNow 时解码为 false，新字段原样保留")
    func followUpDecodingIsBackwardCompatible() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let current = try encoder.encode(TaskFollowUp(prompt: "改用 Python", sendNow: true))
        #expect(String(decoding: current, as: UTF8.self).contains("\"sendNow\":true"))

        // 去掉新字段，模拟升级前的 tasks.json
        var object = try #require(try JSONSerialization.jsonObject(with: current) as? [String: Any])
        object.removeValue(forKey: "sendNow")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(TaskFollowUp.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.prompt == "改用 Python")
        #expect(!old.sendNow)

        let roundTrip = try decoder.decode(TaskFollowUp.self, from: current)
        #expect(roundTrip.sendNow)
    }
}
