package legacyjson

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestBoardLegacyCardHistoryColdReplay(t *testing.T) {
	dir := t.TempDir()
	st := NewFileStore(dir)
	if err := st.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-e3096196a0", Name: "历史项目", Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	fixture, err := os.ReadFile(filepath.Join("testdata", "legacy_card_board.jsonl"))
	if err != nil {
		t.Fatalf("读取 fixture 失败: %v", err)
	}
	if err := os.WriteFile(st.BoardFilePath(project.ID), fixture, 0o644); err != nil {
		t.Fatal(err)
	}
	statePath := filepath.Join(st.ProjectDir(project.ID), BoardStateFileName)
	if err := os.Remove(statePath); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}

	// 删掉 board-state.json 后冷启动重放
	replayed, err := NewFileStore(dir).LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("冷启动重放历史日志失败: %v", err)
	}
	if replayed.LastSeq != 20 {
		t.Fatalf("lastSeq 应为 20，实际 %d", replayed.LastSeq)
	}
	wantRead := map[string]int{"th-1": 14, "th-2": 7, "th-3": 17}
	if !reflect.DeepEqual(replayed.ReadSeqByThread, wantRead) {
		t.Fatalf("已读水位不符: got=%v want=%v", replayed.ReadSeqByThread, wantRead)
	}
	wantWake := map[string]int{"turn-b": 2, "turn-d": 1}
	if !reflect.DeepEqual(replayed.WakeCountByTurn, wantWake) {
		t.Fatalf("turnId 唤醒预算不符: got=%v want=%v", replayed.WakeCountByTurn, wantWake)
	}
	if !replayed.CircuitBrokenByTurn["turn-d"] || len(replayed.CircuitBrokenByTurn) != 1 {
		t.Fatalf("熔断状态不符: %+v", replayed.CircuitBrokenByTurn)
	}
	if replayed.CoordinatorBotID != "lead" {
		t.Fatalf("协调者识别失败: %q", replayed.CoordinatorBotID)
	}

	// 去重索引保留历史 card 与其他条目的 DedupKey
	reopened := NewFileStore(dir)
	for key, wantSeq := range map[string]int{
		"root-task:task-a": 1,
		"card:c-1:1":       4,
		"card:c-2:2":       11,
		"wake:turn-b:2":    10,
	} {
		entry, found, err := reopened.FindBoardEntryByDedupKey(project.ID, key)
		if err != nil || !found || entry.Seq != wantSeq {
			t.Fatalf("去重查找失败 key=%s: entry=%+v found=%v err=%v", key, entry, found, err)
		}
	}

	// 历史 card 条目反序列化不报错且保留标题供未读回退
	entries, err := reopened.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取历史条目失败: %v", err)
	}
	if len(entries) != 20 {
		t.Fatalf("应读出 20 条历史记录，实际 %d", len(entries))
	}
	cardTitles := map[int]string{}
	for _, entry := range entries {
		if entry.Kind == BoardEntryKindCard && entry.Card != nil {
			cardTitles[entry.Seq] = entry.Card.Title
		}
	}
	wantCards := map[int]string{4: "历史事项一", 6: "历史事项一", 9: "历史事项二", 11: "历史事项二", 19: "历史事项三"}
	if !reflect.DeepEqual(cardTitles, wantCards) {
		t.Fatalf("历史 card 标题不符: got=%v want=%v", cardTitles, wantCards)
	}

	// 清理前缓存里带 cards 字段，读入时应忽略，且与冷启动重放结果一致
	legacyState := `{"rootTaskId":"prj-e3096196a0","lastSeq":20,"wakeCountByTurn":{"turn-b":2,"turn-d":1},"readSeqByThread":{"th-1":14,"th-2":7,"th-3":17},"cards":{"c-1":{"id":"c-1","title":"历史事项一"}}}`
	if err := os.WriteFile(statePath, []byte(legacyState), 0o644); err != nil {
		t.Fatal(err)
	}
	withCached, err := NewFileStore(dir).LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("读取带 cards 的旧缓存失败: %v", err)
	}
	if !reflect.DeepEqual(withCached, replayed) {
		t.Fatalf("旧缓存与冷启动重放结果不一致:\ncached=%+v\nreplay=%+v", withCached, replayed)
	}

	// 新写入推进水位并丢弃旧缓存 cards 字段
	appended, inserted, err := NewFileStore(dir).AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindNote, Text: "新备注", DedupKey: "note:21"})
	if err != nil || !inserted || appended.Seq != 21 {
		t.Fatalf("追加新条目失败: %+v inserted=%v err=%v", appended, inserted, err)
	}
	written, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(written), `"cards"`) {
		t.Fatalf("写回缓存不应保留 cards 字段: %s", written)
	}
	afterWrite, err := NewFileStore(dir).LoadBoardState(project.ID)
	if err != nil {
		t.Fatal(err)
	}
	if afterWrite.LastSeq != 21 || afterWrite.WakeCountByTurn["turn-b"] != 2 || afterWrite.ReadSeqByThread["th-1"] != 14 {
		t.Fatalf("追加后状态丢失预算或已读: %+v", afterWrite)
	}

	// 新写入仍拒绝 kind=card
	if _, _, err := NewFileStore(dir).AppendBoardEntry(project.ID, BoardEntry{Kind: BoardEntryKindCard, Text: "新卡片"}); err == nil {
		t.Fatalf("新写入 kind=card 应被拒绝")
	}
	// 历史日志文件不被改写
	afterFixture, err := os.ReadFile(st.BoardFilePath(project.ID))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(string(afterFixture), string(fixture)) {
		t.Fatalf("历史日志内容被改写")
	}
}
