package engine

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestAgyDeliverEnvelopeReplyHint 仅 AGY 的常规任务投递信封正文末尾附带实验性 reply 提醒。
func TestAgyDeliverEnvelopeReplyHint(t *testing.T) {
	task := protocol.DispatchTask{ID: "task-agy-1", BotID: "bot-1", ThreadID: "thread-1", Prompt: "修个问题"}
	origin := []envelope.Attr{envelope.AttrString("from", "user")}

	agyEnv := formatDispatchEnvelopeWithBoard(task, origin, "", "", 0, protocol.IntegrationAgy)
	if !strings.Contains(agyEnv, agyDeliverReplyHint) {
		t.Fatalf("AGY deliver 信封应包含 reply 提醒:\n%s", agyEnv)
	}
	if strings.Count(agyEnv, agyDeliverReplyHint) != 1 {
		t.Fatalf("reply 提醒应只出现一次:\n%s", agyEnv)
	}
	if strings.LastIndex(agyEnv, agyDeliverReplyHint) > strings.LastIndex(agyEnv, "</lulubot>") {
		t.Fatalf("reply 提醒必须位于 <lulubot> 信封内部:\n%s", agyEnv)
	}

	for _, integration := range []protocol.AgentIntegration{protocol.IntegrationClaudeCode, protocol.IntegrationCodex, ""} {
		env := formatDispatchEnvelopeWithBoard(task, origin, "", "", 0, integration)
		if strings.Contains(env, agyDeliverReplyHint) {
			t.Fatalf("%q deliver 信封不应包含 reply 提醒:\n%s", integration, env)
		}
	}

	senderID := "bot-downstream"
	replyWakeTask := protocol.DispatchTask{ID: "task-agy-wake", BotID: "bot-1", ThreadID: "thread-1", SenderBotID: &senderID, Prompt: "下游已完成"}
	if env := formatDispatchEnvelopeWithBoard(replyWakeTask, []envelope.Attr{envelope.AttrString("from", "bot"), envelope.AttrString("bot", "Claude")}, "", "", 0, protocol.IntegrationAgy); strings.Contains(env, agyDeliverReplyHint) {
		t.Fatalf("下游回传唤醒（kind=reply）不应包含 reply 提醒，避免与静默等待冲突:\n%s", env)
	}

	reminderEnv := formatReplyReminderEnvelope(task, origin, "", 0)
	if strings.Contains(reminderEnv, agyDeliverReplyHint) {
		t.Fatalf("reminder 信封不应包含 reply 提醒:\n%s", reminderEnv)
	}
	fu := protocol.TaskFollowUp{ID: "fu-1", Prompt: "补充说明"}
	if env := formatFollowUpEnvelope(fu, task, origin, "", 0); strings.Contains(env, agyDeliverReplyHint) {
		t.Fatalf("followup 信封不应包含 reply 提醒:\n%s", env)
	}
	var e Engine
	schedPayload := e.buildSchedulePayloadLocked(protocol.BotSchedule{ID: "sched-1"}, protocol.Bot{ID: "bot-1"}, "thread-1", "定时消息正文", "tok", "batch-1", 0, false)
	if strings.Contains(schedPayload.Message, agyDeliverReplyHint) {
		t.Fatalf("schedule 投递不应包含 reply 提醒:\n%s", schedPayload.Message)
	}
}
