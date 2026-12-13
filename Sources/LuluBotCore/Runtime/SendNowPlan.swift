import Foundation

/// 「立即发送」的补键策略：followup 送进插话队列后，按 Agent 补键催它立刻处理。
/// 纯数据定义，不依赖 herdr，便于单测；执行在 `HerdrCoreRuntime.sendNow`。
public struct SendNowPlan: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// 等 TUI 把消息收进插话队列（send 之后立刻补键可能落在队列建立之前）
        case waitForQueue
        /// 键入一组 herdr keys 参数（如 `["ctrl+enter"]`）
        case press([String])
        /// 等终端退出 working 状态（Pi 中止当前运行后回到空闲）
        case waitUntilIdle
    }

    public let steps: [Step]

    private init(steps: [Step]) {
        self.steps = steps
    }

    /// 各 Agent 的「立即发送」补键序列（实测结论）
    public static func plan(for integration: AgentIntegration) -> SendNowPlan {
        switch integration {
        case .claudeCode:
            // 补 ⌃↩（Claude Code 的 chat:sendNow）：当前工具转后台，不打断本轮
            return SendNowPlan(steps: [.waitForQueue, .press(["ctrl+enter"])])
        case .codex:
            // 补 esc：打断当前轮并立刻提交插话（界面提示 press esc to interrupt and send immediately）
            return SendNowPlan(steps: [.waitForQueue, .press(["esc"])])
        case .pi:
            // 先 esc 中止当前运行，排队消息退回输入框；等回到空闲后再用 ↩ 提交
            return SendNowPlan(steps: [.waitForQueue, .press(["esc"]), .waitUntilIdle, .press(["enter"])])
        case .agy:
            // 工具最多 10s 就自动转后台，插话会在下个工具边界送达，不需要补键
            return SendNowPlan(steps: [])
        }
    }
}

/// 立即发送的执行参数
public enum SendNow {
    /// send 之后等 TUI 建立插话队列的时长（毫秒）：实测几秒内补键均可，取一个不拖慢投递的短值
    public static let queueSettleMilliseconds: Int = 500
    /// 等 Pi 中止后进入空闲的轮询间隔（毫秒）
    public static let idlePollMilliseconds: Int = 200
    /// 等 Pi 进入空闲的最长等待（秒）；超时后照常补 ↩，避免消息滞留在输入框
    public static let idleTimeoutSeconds: Double = 10
}
