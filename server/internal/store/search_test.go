package store

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestLoadSearchableMessagesCoversLiveHistoryAndTopics(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	botWorkspace := filepath.Join(root, "bots", "bot-1")
	if err := st.SaveBots([]protocol.Bot{
		{ID: "bot-1", Name: "Lumi", WorkspacePath: botWorkspace},
	}); err != nil {
		t.Fatalf("SaveBots 失败: %v", err)
	}
	if err := st.UpsertGroup(protocol.BotGroup{ID: "grp-1", Name: "测试群"}); err != nil {
		t.Fatalf("UpsertGroup 失败: %v", err)
	}

	// 活跃任务：单聊（含追问与过程说明）、群发言、群成员回复、系统事件
	liveReply := protocol.TaskReply{Text: "已覆盖历史归档", CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Minute))}
	livePost := protocol.TaskReply{Text: "过程说明也要可搜", CreatedAt: protocol.NewTimestamp(base.Add(time.Minute))}
	liveTask := protocol.DispatchTask{
		ID:        "t-live",
		BotID:     "bot-1",
		Prompt:    "帮我搜索历史话题",
		CreatedAt: protocol.NewTimestamp(base),
		Status:    protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{{
			ID:        "fu-1",
			Prompt:    "补充一个追问关键词",
			CreatedAt: protocol.NewTimestamp(base.Add(30 * time.Second)),
		}},
		PostReplies: []protocol.TaskReply{livePost},
		Reply:       &liveReply,
	}
	groupID := "grp-1"
	groupPost := protocol.DispatchTask{
		ID:        "t-gpost",
		BotID:     groupID,
		GroupID:   &groupID,
		Prompt:    "群里问一下归档",
		CreatedAt: protocol.NewTimestamp(base.Add(3 * time.Minute)),
		Status:    protocol.TaskStatusCompleted,
	}
	groupReply := protocol.TaskReply{Text: "群成员的归档回复", CreatedAt: protocol.NewTimestamp(base.Add(4 * time.Minute))}
	groupMember := protocol.DispatchTask{
		ID:        "t-greply",
		BotID:     "bot-1",
		GroupID:   &groupID,
		Prompt:    "群成员内部派发提示词",
		CreatedAt: protocol.NewTimestamp(base.Add(3*time.Minute + 30*time.Second)),
		Status:    protocol.TaskStatusCompleted,
		Reply:     &groupReply,
	}
	systemTask := protocol.DispatchTask{
		ID:            "t-system",
		BotID:         "bot-1",
		Prompt:        "系统事件不应被搜到",
		CreatedAt:     protocol.NewTimestamp(base.Add(5 * time.Minute)),
		Status:        protocol.TaskStatusCompleted,
		IsSystemEvent: true,
	}
	for _, task := range []protocol.DispatchTask{liveTask, groupPost, groupMember, systemTask} {
		if err := st.UpsertTask(task); err != nil {
			t.Fatalf("UpsertTask 失败: %v", err)
		}
	}

	// history.jsonl 归档：单聊旧任务 + 群聊旧任务
	histTask := protocol.DispatchTask{
		ID:        "t-hist",
		BotID:     "bot-1",
		Prompt:    "历史归档里的旧消息",
		CreatedAt: protocol.NewTimestamp(base.Add(-2 * time.Hour)),
		Status:    protocol.TaskStatusCompleted,
	}
	writeHistoryLine(t, filepath.Join(botWorkspace, HistoryFileName), histTask)
	groupHistTask := protocol.DispatchTask{
		ID:        "t-ghist",
		BotID:     groupID,
		GroupID:   &groupID,
		Prompt:    "群聊归档里的旧消息",
		CreatedAt: protocol.NewTimestamp(base.Add(-3 * time.Hour)),
		Status:    protocol.TaskStatusCompleted,
	}
	writeHistoryLine(t, filepath.Join(root, "groups", groupID, HistoryFileName), groupHistTask)

	// topics 归档：包含与活跃任务重复的消息，以及仅存于话题文件里的更早消息
	topicsDir := filepath.Join(botWorkspace, "topics")
	if err := os.MkdirAll(topicsDir, 0o755); err != nil {
		t.Fatalf("创建 topics 目录失败: %v", err)
	}
	topicLines := []string{
		mustJSON(t, map[string]any{
			"ts":     protocol.NewTimestamp(base).Time.Format(time.RFC3339),
			"role":   "user",
			"kind":   "prompt",
			"text":   "帮我搜索历史话题",
			"taskId": "t-live",
		}),
		mustJSON(t, map[string]any{
			"ts":     protocol.NewTimestamp(base.Add(-24 * time.Hour)).Time.Format(time.RFC3339),
			"role":   "user",
			"kind":   "prompt",
			"text":   "很久以前的归档话题关键词",
			"taskId": "t-topic-old",
		}),
		mustJSON(t, map[string]any{
			"ts":     protocol.NewTimestamp(base.Add(-24*time.Hour + time.Minute)).Time.Format(time.RFC3339),
			"role":   "bot",
			"kind":   "reply",
			"text":   "归档话题里的旧回复",
			"taskId": "t-topic-old",
		}),
	}
	if err := os.WriteFile(filepath.Join(topicsDir, "2026-12-19-1000-abc12345.jsonl"), []byte(strings.Join(topicLines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("写入话题归档失败: %v", err)
	}

	messages := st.LoadSearchableMessages()
	counts := make(map[string]int)
	followUpIDs := make(map[string]*string)
	postIndexes := make(map[string]*int)
	for _, msg := range messages {
		counts[msg.Text]++
		if msg.Kind == protocol.MessageKindFollowUp {
			followUpIDs[msg.Text] = msg.FollowUpID
		}
		if msg.Kind == protocol.MessageKindPost {
			postIndexes[msg.Text] = msg.PostIndex
		}
	}

	wantOnce := []string{
		"帮我搜索历史话题",
		"补充一个追问关键词",
		"过程说明也要可搜",
		"已覆盖历史归档",
		"历史归档里的旧消息",
		"很久以前的归档话题关键词",
		"归档话题里的旧回复",
		"群里问一下归档",
		"群成员的归档回复",
		"群聊归档里的旧消息",
	}
	for _, text := range wantOnce {
		if counts[text] != 1 {
			t.Errorf("消息 %q 应恰好出现 1 次，实际 %d 次", text, counts[text])
		}
	}
	if counts["群成员内部派发提示词"] != 0 {
		t.Errorf("群成员内部派发 prompt 不应进入搜索语料")
	}
	if counts["系统事件不应被搜到"] != 0 {
		t.Errorf("系统事件不应进入搜索语料")
	}
	if id := followUpIDs["补充一个追问关键词"]; id == nil || *id != "fu-1" {
		t.Errorf("追问消息应带 followUpId=fu-1，实际 %v", id)
	}
	if idx := postIndexes["过程说明也要可搜"]; idx == nil || *idx != 0 {
		t.Errorf("过程消息应带 postIndex=0，实际 %v", idx)
	}
}

func TestLoadSearchableMessagesSkipsSubagentWakePrompt(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	botWorkspace := filepath.Join(root, "bots", "bot-1")
	if err := st.SaveBots([]protocol.Bot{{ID: "bot-1", Name: "Lumi", WorkspacePath: botWorkspace}}); err != nil {
		t.Fatalf("SaveBots 失败: %v", err)
	}
	sender := "bot-1"
	wakeTask := protocol.DispatchTask{
		ID:          "t-wake-live",
		BotID:       "bot-1",
		BotName:     "Lumi",
		Prompt:      "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。",
		SenderBotID: &sender,
		CreatedAt:   protocol.NewTimestamp(base),
		Status:      protocol.TaskStatusCompleted,
		Reply:       &protocol.TaskReply{Text: "父 Bot 正式回复", CreatedAt: protocol.NewTimestamp(base.Add(time.Minute))},
	}
	if err := st.UpsertTask(wakeTask); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}
	// history.jsonl 中同样过滤内部唤醒提示，但保留父 Bot 正式回复
	histWake := wakeTask
	histWake.ID = "t-wake-hist"
	histWake.Prompt = "协作板有 2 条新进展，请结合上方 <board> 记录继续处理。"
	histWake.Reply = &protocol.TaskReply{Text: "历史里父 Bot 正式回复", CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Minute))}
	writeHistoryLine(t, filepath.Join(botWorkspace, HistoryFileName), histWake)

	messages := st.LoadSearchableMessages()
	texts := make(map[string]int)
	for _, msg := range messages {
		texts[msg.Text]++
	}
	if texts[wakeTask.Prompt] != 0 || texts[histWake.Prompt] != 0 {
		t.Errorf("内部子代理唤醒提示词不应进入搜索语料: %+v", texts)
	}
	if texts["父 Bot 正式回复"] != 1 || texts["历史里父 Bot 正式回复"] != 1 {
		t.Errorf("父 Bot 正式回复应保留在搜索语料: %+v", texts)
	}
}

func writeHistoryLine(t *testing.T, path string, task protocol.DispatchTask) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("创建历史目录失败: %v", err)
	}
	rec := protocol.TaskHistoryRecord{Task: task}
	line, err := protocol.MarshalDisk(rec, false)
	if err != nil {
		t.Fatalf("编码历史记录失败: %v", err)
	}
	if err := os.WriteFile(path, append(line, '\n'), 0o644); err != nil {
		t.Fatalf("写入 history.jsonl 失败: %v", err)
	}
}

func mustJSON(t *testing.T, value any) string {
	t.Helper()
	raw, err := protocol.MarshalDisk(value, false)
	if err != nil {
		t.Fatalf("编码 JSON 失败: %v", err)
	}
	return strings.TrimSpace(string(raw))
}
