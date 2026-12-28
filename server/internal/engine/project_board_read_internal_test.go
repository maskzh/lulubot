package engine

import (
	"context"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestProjectBoardReadAdvancesWatermarkWithoutReadEvents(t *testing.T) {
	eng, _, lead, _, project, leadThread, _, _ := b2SetupProject(t)
	note, inserted, err := eng.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(time.Now().UTC()),
		Kind:      store.BoardEntryKindNote,
		FromBotID: lead.ID,
		FromName:  lead.Name,
		Text:      "项目看板实质事件",
		DedupKey:  "note:board-read-test",
	})
	if err != nil || !inserted || note.Seq == 0 {
		t.Fatalf("写入项目看板实质事件失败: inserted=%v err=%v entry=%+v", inserted, err, note)
	}
	// 连续多轮投递推进已读：每轮取当前看板最新 seq 作为投递水位，验证不会自激放大
	for i := 0; i < 3; i++ {
		entries, loadErr := eng.store.LoadBoardEntries(project.ID)
		if loadErr != nil || len(entries) == 0 {
			t.Fatalf("读取项目看板事件失败: len=%d err=%v", len(entries), loadErr)
		}
		maxSeq := entries[len(entries)-1].Seq
		eng.doSync(func() {
			eng.markBoardReadAfterDeliveryLocked(deliveryPayload{
				BoardKey: project.ID, ThreadID: leadThread.ID, BoardMaxSeq: maxSeq,
				IsProjectBoard: true, BotID: lead.ID,
			})
		})
	}
	// 多次 board_snapshot 也不得写入 read 事件
	caller := installCallerOnThread(t, eng, lead.ID, leadThread.ID)
	backend := &engineMCPBackend{eng: eng}
	for i := 0; i < 3; i++ {
		if _, err := backend.BoardSnapshot(context.Background(), caller); err != nil {
			t.Fatalf("第 %d 次 board_snapshot 失败: %v", i+1, err)
		}
	}
	entries, err := eng.store.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取项目看板事件失败: %v", err)
	}
	readCount := 0
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindRead {
			readCount++
		}
	}
	if readCount != 0 {
		t.Fatalf("项目板已读不得再写入 read 事件，实际新增 %d 条: %+v", readCount, entries)
	}
	state, err := eng.store.LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("读取看板状态失败: %v", err)
	}
	if got := state.ReadSeqByThread[leadThread.ID]; got != note.Seq {
		t.Fatalf("已读水位应推进到最新实质事件 seq=%d，实际=%d", note.Seq, got)
	}
	if state.LastSeq != note.Seq {
		t.Fatalf("LastSeq 不应被已读推高: want=%d got=%d", note.Seq, state.LastSeq)
	}
}
