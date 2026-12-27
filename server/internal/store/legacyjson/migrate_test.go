package legacyjson

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func writeLegacyFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), dirPerm); err != nil {
		t.Fatalf("创建目录失败: %v", err)
	}
	if err := os.WriteFile(path, []byte(content), filePerm); err != nil {
		t.Fatalf("写入旧数据文件 %s 失败: %v", path, err)
	}
}

func TestMigrateLegacyState(t *testing.T) {
	root := t.TempDir()
	s := NewFileStore(root)
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	if err := s.SaveAgents(protocol.BuiltinAgents()); err != nil {
		t.Fatalf("写入 agents 失败: %v", err)
	}
	botID := "11111111-1111-4111-8111-111111111111"
	writeLegacyFile(t, s.botsFile, `[{
		"id":"`+botID+`","name":"旧机器人","agentId":"claude-code",
		"workspacePath":"/tmp/legacy-ws","memoryNamespace":"legacy-mem",
		"enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-01-01T00:00:00Z",
		"isPinned":true,"imChannels":[],"disabledToolGroups":[],
		"herdrSessionName":"bot-legacy","sessionId":"sess-direct","hasConversation":true
	}]`)
	writeLegacyFile(t, s.tasksFile, `[
		{"id":"task-normal","botId":"`+botID+`","botName":"旧机器人","prompt":"历史问题","createdAt":"2026-01-01T00:00:01Z","status":"completed","followUps":[],"postReplies":[],"steps":[]},
		{"id":"task-group","botId":"`+botID+`","botName":"旧机器人","groupId":"grp-1","prompt":"群聊任务","createdAt":"2026-01-01T00:00:02Z","status":"completed","followUps":[],"postReplies":[],"steps":[]},
		{"id":"task-threaded","botId":"`+botID+`","botName":"旧机器人","threadId":"existing-thread","prompt":"已带话题","createdAt":"2026-01-01T00:00:03Z","status":"completed","followUps":[],"postReplies":[],"steps":[]}
	]`)
	writeLegacyFile(t, s.schedulesFile, `[
		{"id":"sched-main","botId":"`+botID+`","name":"主任务","kind":{"type":"once","fireAt":"2026-12-26T00:00:00Z"},"prompt":"主任务内容","sessionMode":"main","enabled":true,"createdAt":"2026-01-01T00:00:00Z","nextFireAt":"2026-12-26T00:00:00Z"},
		{"id":"sched-iso","botId":"`+botID+`","name":"独立任务","kind":{"type":"cron","expression":"0 * * * *"},"prompt":"独立任务内容","sessionMode":"isolated","enabled":true,"createdAt":"2026-01-01T00:00:00Z","nextFireAt":"2026-12-26T00:00:00Z"}
	]`)
	writeLegacyFile(t, s.surfacesFile, `[{"id":"sf-1","botId":"`+botID+`","mode":"interactive","status":"active","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]`)
	writeLegacyFile(t, s.readCursorsFile, `{"`+botID+`":1766707200.5}`)
	writeLegacyFile(t, filepath.Join(root, "state", "history.jsonl"), `{"id":"h1"}`+"\n")

	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}

	// schema 与一次性备份
	if got := s.schemaVersion(); got != SchemaVersionCurrent {
		t.Fatalf("schema 应为 %d，实际 %d", SchemaVersionCurrent, got)
	}
	backups, _ := filepath.Glob(filepath.Join(root, schemaBackupPrefix+"*"))
	if len(backups) != 1 {
		t.Fatalf("应生成 1 份 state 备份，实际 %v", backups)
	}
	backed, err := os.ReadFile(filepath.Join(backups[0], "bots.json"))
	if err != nil || !strings.Contains(string(backed), "herdrSessionName") {
		t.Fatalf("备份应保留迁移前 bots.json 原始内容: err=%v content=%s", err, backed)
	}

	// 默认话题承接历史、置顶、已读游标
	threads := s.LoadThreads()
	var defaultThread *protocol.Thread
	var scheduleThread *protocol.Thread
	for i := range threads {
		switch threads[i].ID {
		case botID:
			defaultThread = &threads[i]
		case protocol.ScheduleThreadIDPrefix + "sched-iso":
			scheduleThread = &threads[i]
		}
	}
	if defaultThread == nil {
		t.Fatalf("缺少 Bot 默认话题: %+v", threads)
	}
	if defaultThread.Kind != protocol.ThreadKindDefault || defaultThread.BotID != botID || defaultThread.RunDir != "/tmp/legacy-ws" {
		t.Fatalf("默认话题字段异常: %+v", defaultThread)
	}
	if defaultThread.Session.State != protocol.ThreadSessionBound || defaultThread.Session.ExternalID != "sess-direct" || defaultThread.Session.Integration != string(protocol.IntegrationClaudeCode) {
		t.Fatalf("默认话题会话绑定异常: %+v", defaultThread.Session)
	}
	if defaultThread.Generation != 1 || defaultThread.Run == nil || defaultThread.Run.TerminalName != "bot-legacy" {
		t.Fatalf("默认话题应保留旧终端运行态: %+v", defaultThread)
	}
	if scheduleThread == nil || scheduleThread.Kind != protocol.ThreadKindSchedule || scheduleThread.ScheduleID == nil || *scheduleThread.ScheduleID != "sched-iso" {
		t.Fatalf("独立定时话题异常: %+v", scheduleThread)
	}
	if scheduleThread.RunDir != filepath.Join(s.ThreadsDir(), scheduleThread.ID) || scheduleThread.Session.Integration != string(protocol.IntegrationClaudeCode) {
		t.Fatalf("独立定时话题目录或集成异常: %+v", scheduleThread)
	}
	bots := s.LoadBots()
	if len(bots) != 1 || !bots[0].IsPinned {
		t.Fatalf("迁移应保留置顶状态: %+v", bots)
	}
	cursors, ok := s.LoadReadCursors()
	if !ok {
		t.Fatalf("应保留已读游标")
	}
	if got := cursors[botID]; !got.Equal(protocol.UnixSecondsToTime(1766707200.5)) {
		t.Fatalf("默认话题已读游标异常: %v", got)
	}

	// 任务补 threadId、丢弃群聊任务；历史可查
	tasks := s.LoadTasks()
	if len(tasks) != 2 {
		t.Fatalf("迁移后应保留 2 条单聊任务（丢弃群聊任务），实际 %d: %+v", len(tasks), tasks)
	}
	for _, tk := range tasks {
		if tk.ID == "task-group" {
			t.Fatalf("群聊任务应被丢弃")
		}
		if tk.ID == "task-normal" && tk.ThreadID != botID {
			t.Fatalf("旧任务应补默认话题 ID: %+v", tk)
		}
		if tk.ID == "task-threaded" && tk.ThreadID != "existing-thread" {
			t.Fatalf("已有 threadId 不应被改写: %+v", tk)
		}
	}
	history := s.LoadTaskHistory(botID, nil, 10)
	if len(history.Tasks) != 1 || history.Tasks[0].ID != "task-normal" {
		t.Fatalf("默认话题历史对话异常: %+v", history.Tasks)
	}
	for _, sf := range s.LoadSurfaces() {
		if sf.ID == "sf-1" && sf.ThreadID != botID {
			t.Fatalf("旧卡片应补 threadId=%s，实际 %q", botID, sf.ThreadID)
		}
	}

	// 定时任务指向迁移后话题
	schedules := s.LoadSchedules()
	for _, sc := range schedules {
		switch sc.ID {
		case "sched-main":
			if sc.ThreadID != botID {
				t.Fatalf("主会话定时任务应指向默认话题: %q", sc.ThreadID)
			}
		case "sched-iso":
			if sc.ThreadID != scheduleThread.ID {
				t.Fatalf("独立定时任务应指向 schedule 话题: %q", sc.ThreadID)
			}
		}
	}

	// 重复迁移幂等：不再生成备份，不覆盖已有数据
	threadsBefore, _ := os.ReadFile(s.threadsFile)
	schedulesBefore, _ := os.ReadFile(s.schedulesFile)
	if err := s.Migrate(); err != nil {
		t.Fatalf("二次 Migrate 失败: %v", err)
	}
	backups2, _ := filepath.Glob(filepath.Join(root, schemaBackupPrefix+"*"))
	if len(backups2) != 1 {
		t.Fatalf("幂等迁移不应重复备份: %v", backups2)
	}
	threadsAfter, _ := os.ReadFile(s.threadsFile)
	schedulesAfter, _ := os.ReadFile(s.schedulesFile)
	if string(threadsBefore) != string(threadsAfter) || string(schedulesBefore) != string(schedulesAfter) {
		t.Fatalf("幂等迁移不应改写 threads/schedules")
	}
}

func TestMigrateLegacyIsolatedScheduleSession(t *testing.T) {
	root := t.TempDir()
	s := NewFileStore(root)
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	if err := s.SaveAgents(protocol.BuiltinAgents()); err != nil {
		t.Fatalf("写入 agents 失败: %v", err)
	}
	botID := "22222222-2222-4222-8222-222222222222"
	writeLegacyFile(t, s.botsFile, `[{"id":"`+botID+`","name":"旧机器人","agentId":"codex","workspacePath":"/tmp/legacy-ws","memoryNamespace":"m","createdAt":"2026-01-01T00:00:00Z","herdrSessionName":"bot-legacy"}]`)
	writeLegacyFile(t, s.schedulesFile, `[{"id":"sched-iso","botId":"`+botID+`","name":"独立任务","kind":{"type":"cron","expression":"0 * * * *"},"prompt":"独立任务内容","sessionMode":"isolated","enabled":true,"createdAt":"2026-01-01T00:00:00Z"}]`)
	oldTerm := legacyScheduleSessionName("bot-legacy", "sched-iso")
	writeLegacyFile(t, s.agentSessionsFile, `{"`+oldTerm+`":"sess-schedule"}`)

	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	for _, th := range s.LoadThreads() {
		if th.ID != protocol.ScheduleThreadIDPrefix+"sched-iso" {
			continue
		}
		if th.Session.State != protocol.ThreadSessionBound || th.Session.ExternalID != "sess-schedule" || th.Session.Integration != string(protocol.IntegrationCodex) {
			t.Fatalf("独立定时话题应恢复旧会话绑定: %+v", th.Session)
		}
		if th.Generation != 1 || th.Run == nil || th.Run.TerminalName != oldTerm {
			t.Fatalf("独立定时话题应保留旧终端运行态: %+v", th)
		}
		return
	}
	t.Fatalf("未找到迁移后的独立定时话题")
}
