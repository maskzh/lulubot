package legacyjson

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestP2BoardReplayIgnoresStaleStateAndStrictLog(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-crash", Name: "crash", Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	wake := BoardEntry{Kind: BoardEntryKindWake, TurnID: "turn-a", TaskID: "task-a", DedupKey: "wake:turn-a:1"}
	if _, _, err := st.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindNote, TurnID: "turn-a", TaskID: "task-a", Text: "初始说明", DedupKey: "note:1"}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindRead, FromThreadID: "th-1", Text: "已读", ReadSeq: 2, DedupKey: "read:th-1:2"}); err != nil {
		t.Fatal(err)
	}
	appendedWake, _, err := st.AppendBoardEntry(project.ID, wake)
	if err != nil || appendedWake.Seq != 3 {
		t.Fatalf("追加 wake 异常: %+v err=%v", appendedWake, err)
	}
	// 模拟日志已提交但 board-state.json 停留在旧投影
	stale := `{"rootTaskId":"prj-crash","lastSeq":0,"readSeqByThread":{}}`
	if err := os.WriteFile(filepath.Join(st.ProjectDir(project.ID), BoardStateFileName), []byte(stale), 0o644); err != nil {
		t.Fatal(err)
	}
	reopened := NewFileStore(dir)
	state, err := reopened.LoadBoardState(project.ID)
	if err != nil {
		t.Fatal(err)
	}
	if state.LastSeq != 3 || state.WakeCountByTurn["turn-a"] != 1 || state.ReadSeqByThread["th-1"] != 2 {
		t.Fatalf("重放应以日志为准: %+v", state)
	}
	entries, err := reopened.LoadBoardEntries(project.ID)
	if err != nil || len(entries) != 3 {
		t.Fatalf("日志条目读取异常: len=%d err=%v", len(entries), err)
	}
	dup, inserted, err := reopened.AppendBoardEntry(project.ID, wake)
	if err != nil || inserted || dup.Seq != appendedWake.Seq {
		t.Fatalf("重复去重键应幂等复用原 seq=3: dup=%+v inserted=%v err=%v", dup, inserted, err)
	}
	after, _ := reopened.LoadBoardEntries(project.ID)
	if len(after) != 3 {
		t.Fatalf("重复提交不应新增日志: len=%d", len(after))
	}
}

func TestP2BoardCorruptAndPartialLogHandling(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-log", Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindNote, Text: "first", DedupKey: "n1"}); err != nil {
		t.Fatal(err)
	}
	path := st.BoardFilePath(project.ID)
	// 末尾无换行的半行容错，且下次追加前截断半行
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString(`{"seq":99,"kind":"wake"`)
	_ = f.Close()
	tailStore := NewFileStore(dir)
	if entries, err := tailStore.LoadBoardEntries(project.ID); err != nil || len(entries) != 1 {
		t.Fatalf("尾部半行应容错: len=%d err=%v", len(entries), err)
	}
	if next, inserted, err := tailStore.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindNote, Text: "second", DedupKey: "n2"}); err != nil || !inserted || next.Seq != 2 {
		t.Fatalf("半行恢复后追加异常: %+v inserted=%v err=%v", next, inserted, err)
	}
	// 中间行损坏必须报错并中止追加
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	corrupt := append(append([]byte{}, data...), []byte("not-json\n{\"seq\":50,\"kind\":\"note\",\"text\":\"x\"}\n")...)
	if err := os.WriteFile(path, corrupt, 0o644); err != nil {
		t.Fatal(err)
	}
	ro := NewFileStore(dir)
	if _, err := ro.LoadBoardEntries(project.ID); err == nil {
		t.Fatalf("中间坏行应报错")
	}
	if _, err := ro.LoadBoardState(project.ID); err == nil {
		t.Fatalf("中间坏行读取状态应报错")
	}
	before, _ := os.ReadFile(path)
	if _, _, err := ro.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindNote, Text: "should-fail"}); err == nil {
		t.Fatalf("日志损坏时追加必须中止")
	}
	after, _ := os.ReadFile(path)
	if string(before) != string(after) {
		t.Fatalf("损坏日志文件不应被改写")
	}
}

func TestP2ProjectsIndexCorruptionPreserved(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	indexPath := filepath.Join(dir, "state", "projects.json")
	if err := os.WriteFile(indexPath, []byte("[{"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := st.LoadProjects(); err == nil {
		t.Fatalf("损坏 projects.json 读取应报错")
	}
	if err := st.UpsertProject(protocol.Project{ID: "prj-new", Name: "new"}); err == nil {
		t.Fatalf("损坏 projects.json 不应被覆盖")
	}
	if err := st.SaveProjects([]protocol.Project{}); err == nil {
		t.Fatalf("损坏 projects.json 全量保存也应拒绝")
	}
	data, _ := os.ReadFile(indexPath)
	if string(data) != "[{" {
		t.Fatalf("损坏原件应保持不变: %q", string(data))
	}
}

func TestP2BoardCompleteTailWithoutNewlineKeepsBudget(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.AppendBoardEntry("prj-tail", BoardEntry{Kind: BoardEntryKindWake, TurnID: "turn", DedupKey: "wake-1"}); err != nil {
		t.Fatal(err)
	}
	path := st.BoardFilePath("prj-tail")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, bytes.TrimSuffix(data, []byte("\n")), 0o600); err != nil {
		t.Fatal(err)
	}
	reopened := NewFileStore(dir)
	before, err := reopened.LoadBoardState("prj-tail")
	if err != nil || before.WakeCountByTurn["turn"] != 1 {
		t.Fatalf("完整尾行缺换行应仍计入预算: %+v err=%v", before, err)
	}
	if _, _, err := reopened.AppendBoardEntry("prj-tail", BoardEntry{Kind: BoardEntryKindNote, Text: "new"}); err != nil {
		t.Fatal(err)
	}
	after, err := NewFileStore(dir).LoadBoardState("prj-tail")
	if err != nil || after.WakeCountByTurn["turn"] != 1 {
		t.Fatalf("追加后完整尾行预算不得丢失: %+v err=%v", after, err)
	}
}

func TestBoardReplayIgnoresHistoricalCardAndPreservesBudget(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-legacy-card", Name: "历史卡片", Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	// 模拟真实历史日志：含 kind=card、wake、read、note，且不写 board-state.json
	raw := `{"seq":1,"ts":"2026-12-26T09:30:00Z","kind":"card","turnId":"turn-a","taskId":"task-a","text":"历史说明","card":{"id":"c-1","rev":1,"title":"历史事项","status":"todo","ownerBotId":"b1"},"dedupKey":"card:c-1:1"}
{"seq":2,"ts":"2026-12-26T09:31:00Z","kind":"wake","turnId":"turn-a","taskId":"task-b","text":"唤醒","dedupKey":"wake:turn-a:1"}
{"seq":3,"ts":"2026-12-26T09:32:00Z","kind":"read","fromThreadId":"th-1","text":"已读","readSeq":3,"dedupKey":"read:th-1:3"}
{"seq":4,"ts":"2026-12-26T09:33:00Z","kind":"note","text":"备注","dedupKey":"note:4"}
`
	if err := os.WriteFile(st.BoardFilePath(project.ID), []byte(raw), 0o644); err != nil {
		t.Fatal(err)
	}
	state, err := NewFileStore(dir).LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("重放历史日志失败: %v", err)
	}
	if state.LastSeq != 4 || state.WakeCountByTurn["turn-a"] != 1 || state.ReadSeqByThread["th-1"] != 3 {
		t.Fatalf("历史 card 日志重放不得重置预算与已读: %+v", state)
	}
	// 删除缓存后再次重放结果一致
	if err := os.Remove(filepath.Join(st.ProjectDir(project.ID), BoardStateFileName)); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	replayed, err := NewFileStore(dir).LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("删缓存后重放失败: %v", err)
	}
	if replayed.LastSeq != 4 || replayed.WakeCountByTurn["turn-a"] != 1 || replayed.ReadSeqByThread["th-1"] != 3 {
		t.Fatalf("删缓存后重放不得重置预算与已读: %+v", replayed)
	}
	// 新写入不再接受 kind=card
	if _, _, err := st.AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindCard, Card: &legacyCardRecord{Title: "历史事项"}}); err == nil {
		t.Fatalf("新写入 kind=card 应被拒绝")
	}
}
