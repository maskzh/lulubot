package legacyjson

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

func TestValidateBoardRootTaskID(t *testing.T) {
	valid := []string{"20261223-124920-6c819a", "task_01", "ABC-123"}
	for _, id := range valid {
		if err := ValidateBoardRootTaskID(id); err != nil {
			t.Fatalf("合法 ID %q 应通过校验: %v", id, err)
		}
	}

	invalid := []string{"", ".", "..", "../escape", "a/b", `a\b`, "has space", "bad:id"}
	for _, id := range invalid {
		err := ValidateBoardRootTaskID(id)
		if !errors.Is(err, ErrInvalidBoardRootTaskID) {
			t.Fatalf("非法 ID %q 应返回 ErrInvalidBoardRootTaskID，实际: %v", id, err)
		}
	}
}

func TestBoardLazyCreationAndReadMissing(t *testing.T) {
	st := NewFileStore(t.TempDir())
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}

	rootID := "20261223-120000-abcdef"
	entries, err := st.LoadBoardEntries(rootID)
	if err != nil || len(entries) != 0 {
		t.Fatalf("不存在的板应返回空切片与 nil: entries=%v err=%v", entries, err)
	}
	state, err := st.LoadBoardState(rootID)
	if err != nil || state.LastSeq != 0 || state.RootTaskID != rootID || state.ReadSeqByThread == nil {
		t.Fatalf("不存在的板状态应返回初始化空值: state=%+v err=%v", state, err)
	}
	if err := st.MarkBoardRead(rootID, "thread-1", 5); err != nil {
		t.Fatalf("对不存在的板调用 MarkBoardRead 不应报错: %v", err)
	}

	// 读取与标记不应主动创建板子目录
	if _, statErr := os.Stat(filepath.Join(st.RootDir(), "bots", BotsSharedDirName, rootID)); !os.IsNotExist(statErr) {
		t.Fatalf("仅读取或标记已读不应提前创建共享板目录: statErr=%v", statErr)
	}
}

func TestBoardAppendConcurrentDedupAndRecovery(t *testing.T) {
	st := NewFileStore(t.TempDir())
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	rootID := "20261223-120100-112233"

	// 1. 并发追加，验证锁内 seq 严格单调连续且无丢失
	const workers = 12
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{
				Kind:     BoardEntryKindDispatch,
				TaskID:   fmt.Sprintf("t-%d", idx),
				FromName: "Lead",
				Text:     fmt.Sprintf("msg-%d", idx),
				DedupKey: fmt.Sprintf("dispatch:t-%d", idx),
			})
			if err != nil {
				errs <- err
				return
			}
			if !inserted {
				errs <- fmt.Errorf("首次写入 idx=%d 应返回 inserted=true", idx)
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("并发追加失败: %v", err)
	}

	entries, err := st.LoadBoardEntries(rootID)
	if err != nil || len(entries) != workers {
		t.Fatalf("读取并发写入条目数不符: len=%d err=%v", len(entries), err)
	}
	for i, e := range entries {
		if e.Seq != i+1 {
			t.Fatalf("seq 应严格从 1 单调连续: idx=%d got=%d", i, e.Seq)
		}
	}

	// 2. 同 DedupKey 幂等去重
	dup, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{
		Kind:     BoardEntryKindDispatch,
		TaskID:   "t-0",
		FromName: "Lead",
		Text:     "msg-0-again",
		DedupKey: "dispatch:t-0",
	})
	if err != nil || inserted || dup.Seq != entries[0].Seq && dup.DedupKey != "dispatch:t-0" {
		t.Fatalf("重复 DedupKey 应幂等返回原条目: dup=%+v inserted=%v err=%v", dup, inserted, err)
	}

	// 3. 模拟 board.jsonl 尾部半行损坏且删除 board-state.json，验证 seq 恢复与继续写入正常
	boardPath := st.BoardFilePath(rootID)
	f, err := os.OpenFile(boardPath, os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		t.Fatalf("打开 board.jsonl 失败: %v", err)
	}
	_, _ = f.WriteString(`{"seq":999,"kind":"broken"`)
	_ = f.Close()
	_ = os.Remove(filepath.Join(filepath.Dir(boardPath), BoardStateFileName))

	recovered, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{
		Kind:     BoardEntryKindReply,
		TaskID:   "t-after-crash",
		FromName: "WorkerA",
		Text:     "recovered",
		DedupKey: "reply:t-after-crash",
	})
	if err != nil || !inserted || recovered.Seq != workers+1 {
		t.Fatalf("半行损坏恢复后 seq 不符: got=%+v inserted=%v err=%v", recovered, inserted, err)
	}

	// 4. MarkBoardRead 单调递增（不会回退）
	if err := st.MarkBoardRead(rootID, "thread-a", 10); err != nil {
		t.Fatalf("MarkBoardRead 失败: %v", err)
	}
	if err := st.MarkBoardRead(rootID, "thread-a", 4); err != nil {
		t.Fatalf("MarkBoardRead 回退测试失败: %v", err)
	}
	state, err := st.LoadBoardState(rootID)
	if err != nil || state.ReadSeqByThread["thread-a"] != 10 {
		t.Fatalf("ReadSeqByThread 不应回退: state=%+v err=%v", state, err)
	}
}

func TestBoardStateUpdateAndListPendingIgnoresNonBoardDirs(t *testing.T) {
	st := NewFileStore(t.TempDir())
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}

	// 模拟单 Bot 曾直接在 bots/shared/<id>/ 下放截图（无 board-state.json），不应干扰扫描
	plainAssetDir := filepath.Join(st.RootDir(), "bots", BotsSharedDirName, "20261219-214219-ecadfe")
	if err := os.MkdirAll(plainAssetDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(plainAssetDir, "ios-list.png"), []byte("png"), 0o644); err != nil {
		t.Fatal(err)
	}

	root1 := "20261223-130001-aaa111"
	root2 := "20261223-130002-bbb222"
	for _, r := range []string{root1, root2} {
		if _, _, err := st.AppendBoardEntry(r, BoardEntry{
			Kind:     BoardEntryKindDispatch,
			TaskID:   "t-" + r,
			FromName: "Lead",
			Text:     "hello",
		}); err != nil {
			t.Fatalf("AppendBoardEntry 失败: %v", err)
		}
	}

	updated, ok, err := st.UpdateBoardState(root1, func(s *BoardState) bool {
		s.CoordinatorBotID = "lead-1"
		s.WakeCount = 2
		s.PendingWakeByThread = map[string]bool{"bot-x": true}
		s.PendingWakeRequesterByThread = map[string]string{"bot-x": "bot-caller"}
		return true
	})
	if err != nil || !ok || updated.CoordinatorBotID != "lead-1" || updated.WakeCount != 2 || updated.PendingWakeRequesterByThread["bot-x"] != "bot-caller" {
		t.Fatalf("UpdateBoardState 失败: updated=%+v ok=%v err=%v", updated, ok, err)
	}
	_, _, _ = st.UpdateBoardState(root2, func(s *BoardState) bool {
		s.PendingWakeByThread = map[string]bool{"bot-x": true, "bot-y": true}
		return true
	})

	pendingX, err := st.ListPendingBoardsForThread("bot-x")
	if err != nil || len(pendingX) != 2 || pendingX[0] != root1 || pendingX[1] != root2 {
		t.Fatalf("bot-x 待唤醒板列表不符: got=%v err=%v", pendingX, err)
	}
	pendingY, err := st.ListPendingBoardsForThread("bot-y")
	if err != nil || len(pendingY) != 1 || pendingY[0] != root2 {
		t.Fatalf("bot-y 待唤醒板列表不符: got=%v err=%v", pendingY, err)
	}
	if !st.BoardExists(root1) || st.BoardExists("not-exist-root") || st.BoardExists("../bad") {
		t.Fatalf("BoardExists 判定不符合预期")
	}

	// 验证 ListWatchedSubagents 仅返回未完成的异步子代理
	_, _, _ = st.UpdateBoardState(root1, func(s *BoardState) bool {
		s.Subagents = map[string]SubagentWatch{
			"sub-active": {SubagentID: "sub-active", OwnerBotID: "lead-1", AwaitTurnAfter: 1},
			"sub-done":   {SubagentID: "sub-done", OwnerBotID: "lead-1", Completed: true},
		}
		return true
	})
	watched, err := st.ListWatchedSubagents()
	if err != nil || len(watched) != 1 || watched["sub-active"].RootTaskID != root1 {
		t.Fatalf("ListWatchedSubagents 结果异常: watched=%+v err=%v", watched, err)
	}
}

func TestSubagentDeliverablePath(t *testing.T) {
	st := NewFileStore(t.TempDir())
	rootID := "task_01"
	subID := "sub-abc123"
	want := filepath.Join(st.RootDir(), "bots", BotsSharedDirName, rootID, "subagent-"+subID+".md")
	if got := st.SubagentDeliverablePath(rootID, subID); got != want {
		t.Fatalf("交付文件路径不符: got=%q want=%q", got, want)
	}
	for _, bad := range []string{"../escape", "a/b", "", "..", "with space"} {
		if got := st.SubagentDeliverablePath(rootID, bad); got != "" {
			t.Fatalf("非法子代理 ID %q 应返回空路径，实际 %q", bad, got)
		}
		if got := st.SubagentDeliverablePath(bad, subID); got != "" {
			t.Fatalf("非法根任务 ID %q 应返回空路径，实际 %q", bad, got)
		}
	}
}
