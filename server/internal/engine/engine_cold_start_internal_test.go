package engine

import (
	"fmt"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestRecentHistoryQATextBudget(t *testing.T) {
	st := mustOpenTestStore(t, t.TempDir())
	for _, id := range []string{"b1", "b2"} {
		if err := st.UpsertBot(protocol.Bot{ID: id, Name: id}); err != nil {
			t.Fatalf("写入 Bot %s 失败: %v", id, err)
		}
	}
	e := &Engine{store: st}
	add := func(botID string, i int, prompt, reply string) {
		t.Helper()
		ts := protocol.NewTimestamp(time.Date(2026, 1, 1, 0, 0, i, 0, time.UTC))
		if err := st.UpsertTask(protocol.DispatchTask{
			ID:            fmt.Sprintf("%s-t%d", botID, i),
			BotID:         botID,
			Prompt:        prompt,
			DisplayPrompt: &prompt,
			Reply:         &protocol.TaskReply{Text: reply, CreatedAt: ts},
			CreatedAt:     ts,
			Status:        protocol.TaskStatusCompleted,
		}); err != nil {
			t.Fatalf("写入任务失败: %v", err)
		}
	}

	// 超过最大轮数时只保留最近 6 轮
	for i := 1; i <= 8; i++ {
		add("b1", i, fmt.Sprintf("问题%d", i), fmt.Sprintf("回答%d", i))
	}
	got := e.recentHistoryQAText("b1")
	if strings.Contains(got, "问题1") || strings.Contains(got, "问题2") {
		t.Fatalf("超过轮数上限应丢弃较早问答:\n%s", got)
	}
	for i := 3; i <= 8; i++ {
		if !strings.Contains(got, fmt.Sprintf("问题%d", i)) || !strings.Contains(got, fmt.Sprintf("回答%d", i)) {
			t.Fatalf("应保留最近问答 第%d轮:\n%s", i, got)
		}
	}

	// 最新一轮超长时按总字数预算截断并丢弃更早轮次
	for i := 1; i <= 3; i++ {
		reply := fmt.Sprintf("回答%d", i)
		if i == 3 {
			reply = strings.Repeat("长回答", 3000)
		}
		add("b2", i, fmt.Sprintf("问题%d", i), reply)
	}
	got = e.recentHistoryQAText("b2")
	if utf8.RuneCountInString(got) > coldStartHistoryMaxRunes {
		t.Fatalf("补注文本超过字数预算: %d > %d", utf8.RuneCountInString(got), coldStartHistoryMaxRunes)
	}
	if !strings.Contains(got, "问题3") || !strings.Contains(got, "长回答") {
		t.Fatalf("预算截断后应保留最新一轮开头:\n%s", got)
	}
	if strings.Contains(got, "问题1") || strings.Contains(got, "问题2") {
		t.Fatalf("最新一轮耗尽预算后不应再附带更早轮次:\n%s", got)
	}
}
