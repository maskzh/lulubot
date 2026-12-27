package store

import (
	"errors"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestTaskTransitionMatrixAndRollback(t *testing.T) {
	statuses := []string{
		protocol.TaskStatusQueued, protocol.TaskStatusRunning, protocol.TaskStatusCompleted,
		protocol.TaskStatusFailed, protocol.TaskStatusCancelled,
	}
	legal := map[[2]string]bool{
		{protocol.TaskStatusQueued, protocol.TaskStatusQueued}:       true,
		{protocol.TaskStatusQueued, protocol.TaskStatusRunning}:      true,
		{protocol.TaskStatusQueued, protocol.TaskStatusCompleted}:    true,
		{protocol.TaskStatusQueued, protocol.TaskStatusFailed}:       true,
		{protocol.TaskStatusQueued, protocol.TaskStatusCancelled}:    true,
		{protocol.TaskStatusRunning, protocol.TaskStatusRunning}:     true,
		{protocol.TaskStatusRunning, protocol.TaskStatusCompleted}:   true,
		{protocol.TaskStatusRunning, protocol.TaskStatusFailed}:      true,
		{protocol.TaskStatusRunning, protocol.TaskStatusCancelled}:   true,
		{protocol.TaskStatusCompleted, protocol.TaskStatusCompleted}: true,
		{protocol.TaskStatusFailed, protocol.TaskStatusFailed}:       true,
		{protocol.TaskStatusFailed, protocol.TaskStatusQueued}:       true,
		{protocol.TaskStatusCancelled, protocol.TaskStatusCancelled}: true,
		{protocol.TaskStatusCancelled, protocol.TaskStatusQueued}:    true,
	}
	st := openFreshSQLStoreForTest(t, t.TempDir())
	seedBotAndThread(t, st, "b1", "th1")
	base := time.Date(2026, 12, 28, 10, 0, 0, 0, time.UTC)
	for _, from := range statuses {
		for _, to := range statuses {
			id := "tx-" + from + "-" + to
			orig := protocol.DispatchTask{
				ID: id, BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p",
				Status: from, CreatedAt: protocol.NewTimestamp(base),
			}
			if from == protocol.TaskStatusRunning && to == protocol.TaskStatusRunning {
				orig.Reply = &protocol.TaskReply{Text: "历史中间态", CreatedAt: protocol.NewTimestamp(base)}
			}
			if _, err := st.CommitTasks(func(tx TaskTx) error {
				_, err := tx.PutTask(orig)
				return err
			}); err != nil {
				t.Fatalf("插入 %s 失败: %v", id, err)
			}
			next := orig
			next.Status = to
			_, err := st.CommitTasks(func(tx TaskTx) error {
				_, err := tx.PutTask(next)
				return err
			})
			if legal[[2]string{from, to}] {
				if err != nil {
					t.Fatalf("合法迁移 %s -> %s 被拒绝: %v", from, to, err)
				}
				got, ok := st.FindTaskByID("th1", id)
				if !ok || got.Status != to || (orig.Reply != nil && got.Reply == nil) {
					t.Fatalf("合法迁移 %s -> %s 后数据异常: %+v", from, to, got)
				}
				continue
			}
			if err == nil || !errors.Is(err, ErrIllegalTransition) || !errors.Is(err, ErrPreconditionFailed) {
				t.Fatalf("非法迁移 %s -> %s 应返回 ErrIllegalTransition 包装 ErrPreconditionFailed，实际: %v", from, to, err)
			}
			got, ok := st.FindTaskByID("th1", id)
			if !ok || got.Status != from {
				t.Fatalf("非法迁移 %s -> %s 不得改写磁盘状态: %+v", from, to, got)
			}
		}
	}

	// 事务内非法迁移必须整体回滚，保留同事务先前写入的数据与历史中间态数据。
	okTask := protocol.DispatchTask{ID: "roll-ok", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "ok",
		Status: protocol.TaskStatusFailed, CreatedAt: protocol.NewTimestamp(base.Add(time.Second))}
	badTask := protocol.DispatchTask{ID: "roll-bad", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "bad",
		Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NewTimestamp(base.Add(time.Second))}
	if _, err := st.CommitTasks(func(tx TaskTx) error {
		if _, err := tx.PutTask(okTask); err != nil {
			return err
		}
		_, err := tx.PutTask(badTask)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	_, err := st.CommitTasks(func(tx TaskTx) error {
		updated := okTask
		updated.Status = protocol.TaskStatusQueued
		if _, err := tx.PutTask(updated); err != nil {
			return err
		}
		broken := badTask
		broken.Status = protocol.TaskStatusQueued
		_, err := tx.PutTask(broken)
		return err
	})
	if !errors.Is(err, ErrIllegalTransition) {
		t.Fatalf("应返回非法迁移错误，实际: %v", err)
	}
	if got, ok := st.FindTaskByID("th1", "roll-ok"); !ok || got.Status != protocol.TaskStatusFailed {
		t.Fatalf("事务内非法迁移必须回滚先前合法写入: %+v", got)
	}
	// 历史 cancelled+Reply 插入后可原样读取
	hist := protocol.DispatchTask{ID: "hist-mid", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "h",
		Status: protocol.TaskStatusCancelled, Reply: &protocol.TaskReply{Text: "保留", CreatedAt: protocol.NewTimestamp(base)},
		CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Second))}
	if err := st.UpsertTask(hist); err != nil {
		t.Fatal(err)
	}
	if got, ok := st.FindTaskByID("th1", "hist-mid"); !ok || got.Reply == nil || got.Reply.Text != "保留" {
		t.Fatalf("历史异常数据必须原样可读: %+v", got)
	}
}
