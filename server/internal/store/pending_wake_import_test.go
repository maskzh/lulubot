package store

import (
	"os"
	"path/filepath"
	"testing"
)

// TestImportDualBoardsSameTargetAndPendingTaskIDSurviveRestart 验证双看板同目标与无未读但有 pendingTaskID 的旧数据无损导入且重启一致。
func TestImportDualBoardsSameTargetAndPendingTaskIDSurviveRestart(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	ws := filepath.Join(root, "bots", "b1")
	runDir := filepath.Join(root, "threads", "t1")
	for _, dir := range []string{stateDir, ws, runDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeFileT(t, filepath.Join(stateDir, "bots.json"), `[{"id":"b1","name":"Lumi","agentId":"codex","workspacePath":"`+ws+`","memoryNamespace":"bot-lumi","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-01T10:00:00Z","isLead":true,"imChannels":[],"disabledToolGroups":[]}]`)
	writeFileT(t, filepath.Join(stateDir, "threads.json"), `[
		{"id":"b1","botId":"b1","title":"Lumi","kind":"default","status":"open","runDir":"`+ws+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z","lastActiveAt":"2026-12-01T10:00:00Z"},
		{"id":"t1","botId":"b1","title":"话题一","kind":"user","status":"open","runDir":"`+runDir+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:01Z","updatedAt":"2026-12-01T10:00:01Z","lastActiveAt":"2026-12-01T10:00:01Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "schema.json"), `{"version":2}`)

	// 两个独立看板挂同一目标话题：一个挂起旧键 PendingWake，一个无未读但保留 pendingTaskID
	board1 := filepath.Join(root, "bots", "shared", "board-alpha")
	writeFileT(t, filepath.Join(board1, BoardEntriesFileName), `{"seq":1,"ts":"2026-12-26T09:30:00Z","kind":"wake","taskId":"task-a","dedupKey":"wake:a"}`+"\n")
	writeFileT(t, filepath.Join(board1, BoardStateFileName), `{
		"rootTaskId":"board-alpha","lastSeq":1,
		"pendingWakeByBot":{"t1":true},
		"pendingWakeRequesterByBot":{"t1":"b1"},
		"pendingWakeTaskIdByThread":{"t1":"task-a"}
	}`)
	board2 := filepath.Join(root, "bots", "shared", "board-beta")
	writeFileT(t, filepath.Join(board2, BoardEntriesFileName), `{"seq":1,"ts":"2026-12-26T09:30:00Z","kind":"read","fromThreadId":"t1","readSeq":1,"dedupKey":"read:t1:1"}`+"\n")
	writeFileT(t, filepath.Join(board2, BoardStateFileName), `{
		"rootTaskId":"board-beta","lastSeq":1,
		"readSeqByThread":{"t1":1},
		"pendingWakeByThread":{"t1":false},
		"pendingWakeTaskIdByThread":{"t1":"task-b"}
	}`)

	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("Open 导入失败: %v", err)
	}
	check := func(stage string, s *SQLStore) {
		t.Helper()
		a, err := s.LoadBoardState("board-alpha")
		if err != nil {
			t.Fatalf("%s 读取 board-alpha 失败: %v", stage, err)
		}
		if !a.PendingWakeByThread["t1"] || a.PendingWakeRequesterByThread["t1"] != "b1" || a.PendingWakeTaskIDByThread["t1"] != "task-a" {
			t.Fatalf("%s board-alpha PendingWake 状态不符: %+v", stage, a)
		}
		b, err := s.LoadBoardState("board-beta")
		if err != nil {
			t.Fatalf("%s 读取 board-beta 失败: %v", stage, err)
		}
		if b.PendingWakeByThread["t1"] || b.PendingWakeTaskIDByThread["t1"] != "task-b" || b.ReadSeqByThread["t1"] != 1 {
			t.Fatalf("%s board-beta 无未读但有 pendingTaskID 状态不符: %+v", stage, b)
		}
		// 带旧键的看板按新键裁决后已读水位重算不应混入另一块看板
		if a.PendingWakeTaskIDByThread["t1"] == b.PendingWakeTaskIDByThread["t1"] {
			t.Fatalf("%s 双看板同目标状态被错误合并", stage)
		}
	}
	check("首次导入", st)
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st2, err := Open(root, OpenOptions{Mode: OpenModeCLI})
	if err != nil {
		t.Fatalf("重启打开失败: %v", err)
	}
	defer st2.Close()
	check("重启", st2)

	// 确认历史搜索仍覆盖归档任务（本用例无归档任务时为空，不报错）
	if msgs := st2.LoadSearchableMessages(); len(msgs) != 0 {
		t.Fatalf("无消息时搜索结果应为空: %+v", msgs)
	}
}
