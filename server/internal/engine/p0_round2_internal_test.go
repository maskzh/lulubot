package engine

import (
	"fmt"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func seedCompletedQA(t *testing.T, st *store.SQLStore, botID, id string, at time.Time, prompt, reply string) {
	t.Helper()
	ts := protocol.NewTimestamp(at)
	if err := st.UpsertBot(protocol.Bot{ID: botID, Name: botID}); err != nil {
		t.Fatalf("写入 Bot %s 失败: %v", botID, err)
	}
	if err := st.UpsertThread(protocol.Thread{ID: botID, BotID: botID, Title: botID, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen}); err != nil {
		t.Fatalf("写入默认话题 %s 失败: %v", botID, err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID:            id,
		BotID:         botID,
		ThreadID:      botID,
		Prompt:        prompt,
		DisplayPrompt: &prompt,
		Reply:         &protocol.TaskReply{Text: reply, CreatedAt: ts},
		CreatedAt:     ts,
		Status:        protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatalf("写入任务 %s 失败: %v", id, err)
	}
}

func TestRecentHistoryRespectsContextResetBoundary(t *testing.T) {
	st := mustOpenTestStore(t, t.TempDir())
	e := &Engine{store: st}
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	seedCompletedQA(t, st, "b-reset", "old-1", base.Add(1*time.Minute), "旧问题一", "旧回答一")
	seedCompletedQA(t, st, "b-reset", "old-2", base.Add(2*time.Minute), "旧问题二", "旧回答二")
	reset := newContextResetTask(protocol.Bot{ID: "b-reset", Name: "Lumi"}, base.Add(3*time.Minute))
	if err := st.UpsertTask(reset); err != nil {
		t.Fatalf("写入重置标记失败: %v", err)
	}
	seedCompletedQA(t, st, "b-reset", "new-1", base.Add(4*time.Minute), "新问题", "新回答")

	got := e.recentHistoryQAText("b-reset")
	if !strings.Contains(got, "新问题") || !strings.Contains(got, "新回答") {
		t.Fatalf("重置后的问答应保留:\n%s", got)
	}
	if strings.Contains(got, "旧问题") || strings.Contains(got, "旧回答") {
		t.Fatalf("重置标记前的旧问答不应串入:\n%s", got)
	}

	// 混合归档历史：重置后仅保留最后一次重置之后的轮次
	reset2 := newContextResetTask(protocol.Bot{ID: "b-reset", Name: "Lumi"}, base.Add(5*time.Minute))
	if err := st.UpsertTask(reset2); err != nil {
		t.Fatalf("写入第二次重置标记失败: %v", err)
	}
	seedCompletedQA(t, st, "b-reset", "new-2", base.Add(6*time.Minute), "最新问题", "最新回答")
	got = e.recentHistoryQAText("b-reset")
	if !strings.Contains(got, "最新问题") || !strings.Contains(got, "最新回答") || strings.Contains(got, "旧") || strings.Contains(got, "助手：新回答") {
		t.Fatalf("应仅保留最后一次重置后的问答:\n%s", got)
	}
}

func TestRecentHistorySeparatorBudgetStrictlyWithinLimit(t *testing.T) {
	st := mustOpenTestStore(t, t.TempDir())
	e := &Engine{store: st}
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	// 每轮格式化后恰好 666 rune：6 轮正文合计 3996（≤4000），但加上 5 个 "\n\n" 分隔符会达到 4006
	user := strings.Repeat("甲", 329)
	assistant := strings.Repeat("乙", 330)
	for i := 1; i <= coldStartHistoryMaxTurns; i++ {
		seedCompletedQA(t, st, "b-budget", fmt.Sprintf("t-%d", i), base.Add(time.Duration(i)*time.Minute), user, assistant)
	}
	got := e.recentHistoryQAText("b-budget")
	if count := utf8.RuneCountInString(got); count > coldStartHistoryMaxRunes {
		t.Fatalf("计入轮次分隔符后补注仍超出预算: %d > %d", count, coldStartHistoryMaxRunes)
	}
	if !strings.Contains(got, "乙") {
		t.Fatalf("预算截断后应保留最新轮次内容")
	}
}

func TestColdStartSpeakerLabelAndDerivedSessionBoundary(t *testing.T) {
	st := mustOpenTestStore(t, t.TempDir())
	now := protocol.NewTimestamp(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC))
	if err := st.UpsertBot(protocol.Bot{ID: "bot-from", Name: "Bob"}); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	if err := st.UpsertBot(protocol.Bot{ID: "bot-to", Name: "Alice"}); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	for _, id := range []string{"bot-from", "bot-to"} {
		if err := st.UpsertThread(protocol.Thread{ID: id, BotID: id, Title: id, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen}); err != nil {
			t.Fatalf("写入话题 %s 失败: %v", id, err)
		}
	}
	from := "bot-from"
	e := &Engine{store: st}
	// Bot 间派单的已完成问答不能标为「用户」
	prompt := "请审查模块"
	if err := st.UpsertTask(protocol.DispatchTask{
		ID:            "dispatch-task",
		BotID:         "bot-to",
		ThreadID:      "bot-to",
		Prompt:        prompt,
		DisplayPrompt: &prompt,
		FromBotID:     &from,
		Reply:         &protocol.TaskReply{Text: "审查完成", CreatedAt: now},
		CreatedAt:     now,
		Status:        protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatalf("写入派单任务失败: %v", err)
	}
	got := e.recentHistoryQAText("bot-to")
	if !strings.Contains(got, "Bot「Bob」：") || strings.Contains(got, "用户：") {
		t.Fatalf("Bot 间派单不应标为「用户」:\n%s", got)
	}

}

func TestColdStartPendingFollowUpKeepsOriginalPromptOnly(t *testing.T) {
	st := mustOpenTestStore(t, t.TempDir())
	e := &Engine{store: st}
	orig := "原始任务问题"
	task := protocol.DispatchTask{
		BotID:    "bot-fu",
		ThreadID: "bot-fu",
		Prompt:   orig,
		FollowUps: []protocol.TaskFollowUp{
			{ID: "fu-old", Prompt: "更早的追问"},
			{ID: "fu-now", Prompt: "本次追问"},
		},
	}
	input := e.coldStartHistoryInputForTask(task, "fu-now")
	if !input.Allowed || len(input.PendingPrompts) != 2 {
		t.Fatalf("追问触发冷启动应保留原问题与更早追问: %+v", input)
	}
	joined := strings.Join(input.PendingPrompts, "\n")
	if !strings.Contains(joined, orig) || !strings.Contains(joined, "更早的追问") {
		t.Fatalf("待答上下文应包含原问题与更早追问: %q", joined)
	}
	if strings.Contains(joined, "本次追问") {
		t.Fatalf("待答上下文不应包含本次追问本身: %q", joined)
	}
	// 任务首投信封已包含原问题，按发送类型不重复附加待答提示
	first := protocol.DispatchTask{BotID: "bot-fu", ThreadID: "bot-fu", Prompt: orig}
	if in := e.coldStartHistoryInputForSend(first, coldStartEnvelopeDispatch, ""); len(in.PendingPrompts) != 0 {
		t.Fatalf("任务首投不应把当前任务作为未答历史重复附加: %+v", in)
	}
	// 提醒信封不含原问题，需补注原问题
	if in := e.coldStartHistoryInputForSend(first, coldStartEnvelopeReminder, ""); len(in.PendingPrompts) != 1 || in.PendingPrompts[0] != orig {
		t.Fatalf("提醒投递应补注未答原问题: %+v", in)
	}
}
