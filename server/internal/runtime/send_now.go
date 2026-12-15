package runtime

import (
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 「立即发送」补键步骤类型与等待时间常量。
const (
	// SendNowStepWaitForQueue 等待 TUI 将插话消息收入队列的步骤类型。
	SendNowStepWaitForQueue = "waitForQueue"
	// SendNowStepPress 向终端发送一组 herdr keys 按键的步骤类型。
	SendNowStepPress = "press"
	// SendNowStepWaitUntilIdle 等待终端退出 working 状态的步骤类型。
	SendNowStepWaitUntilIdle = "waitUntilIdle"
	// SendNowQueueSettleDelay send 之后等待 TUI 建立插话队列的时长。
	SendNowQueueSettleDelay = 500 * time.Millisecond
	// SendNowIdlePollInterval 等待 Pi 中止后回到空闲的轮询间隔。
	SendNowIdlePollInterval = 200 * time.Millisecond
	// SendNowIdleTimeout 等待 Pi 回到空闲的最长时限（超时后照常补回车）。
	SendNowIdleTimeout = 10 * time.Second
)

// SendNowStep 表示「立即发送」补键序列中的单个执行步骤。
type SendNowStep struct {
	Kind string
	Keys []string
}

// SendNowPlan 描述特定 Agent 接入方式的「立即发送」补键策略（纯数据，便于单测）。
type SendNowPlan struct {
	Steps []SendNowStep
}

// PlanSendNow 返回指定外部 Agent 接入方式对应的「立即发送」补键计划（与 Swift SendNowPlan 对齐）。
func PlanSendNow(integration protocol.AgentIntegration) SendNowPlan {
	switch integration {
	case protocol.IntegrationClaudeCode:
		// 补 ctrl+enter（Claude Code 的 chat:sendNow）：当前工具转后台，不打断本轮
		return SendNowPlan{Steps: []SendNowStep{
			{Kind: SendNowStepWaitForQueue},
			{Kind: SendNowStepPress, Keys: []string{"ctrl+enter"}},
		}}
	case protocol.IntegrationCodex:
		// 补 esc：打断当前轮并立刻提交插话
		return SendNowPlan{Steps: []SendNowStep{
			{Kind: SendNowStepWaitForQueue},
			{Kind: SendNowStepPress, Keys: []string{"esc"}},
		}}
	case protocol.IntegrationPi:
		// 先 esc 中止当前运行，等回到空闲后再补 enter 提交
		return SendNowPlan{Steps: []SendNowStep{
			{Kind: SendNowStepWaitForQueue},
			{Kind: SendNowStepPress, Keys: []string{"esc"}},
			{Kind: SendNowStepWaitUntilIdle},
			{Kind: SendNowStepPress, Keys: []string{"enter"}},
		}}
	case protocol.IntegrationAgy:
		// agy 工具最多 10s 自动转后台，插话会在下个工具边界送达，无需补键
		return SendNowPlan{Steps: nil}
	default:
		return SendNowPlan{Steps: nil}
	}
}
