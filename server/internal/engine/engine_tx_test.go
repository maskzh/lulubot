package engine

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

// txTestStore 注入提交与重载故障的测试存储包装。
type txTestStore struct {
	*store.SQLStore
	commitFails  atomic.Int32
	loadSeqFails atomic.Int32
}

func (s *txTestStore) CommitTasks(fn func(store.TaskTx) error) (store.TaskCommitResult, error) {
	if s.commitFails.Add(-1) >= 0 {
		return store.TaskCommitResult{}, errors.New("injected commit failure")
	}
	return s.SQLStore.CommitTasks(fn)
}

func (s *txTestStore) LoadTasksWithSeq() ([]store.TaskRecord, uint64, error) {
	if s.loadSeqFails.Add(-1) >= 0 {
		return nil, 0, errors.New("injected load failure")
	}
	return s.SQLStore.LoadTasksWithSeq()
}

func newTxTestEnv(t *testing.T) (*Engine, *txTestStore) {
	t.Helper()
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	wrapped := &txTestStore{SQLStore: st}
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	eng := New(wrapped, Options{
		HomeDirectory:        root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: auditRunner{}, BundledHCPath: fakeHC, SessionName: "tx-test"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng, wrapped
}

func TestCommitLockedPanicsOutsideRunLoop(t *testing.T) {
	eng, _ := newTxTestEnv(t)
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("非 runLoop 协程调用 commitLocked 必须 panic")
		}
	}()
	_ = eng.commitLocked(func(s *txSession) error { return nil })
}

func TestStrictReadGuardPanicsInsideTransaction(t *testing.T) {
	eng, st := newTxTestEnv(t)
	var recovered any
	st.SQLStore.CommitTasks(func(tx store.TaskTx) error {
		defer func() { recovered = recover() }()
		_ = st.SQLStore.LoadTasks()
		return nil
	})
	if recovered == nil {
		t.Fatal("写事务内同协程读只读池必须 panic")
	}
	// 经引擎 commitLocked 同样触发守卫
	caught := false
	eng.doSync(func() {
		func() {
			defer func() {
				if recover() != nil {
					caught = true
				}
			}()
			_ = eng.commitLocked(func(s *txSession) error {
				_ = eng.store.LoadTasks()
				return nil
			})
		}()
	})
	if !caught {
		t.Fatal("commitLocked 内调用只读池读方法必须触发严格读守卫 panic")
	}
}

func TestCommitLockedInnerErrorRollsBackAndPreservesSteps(t *testing.T) {
	eng, st := newTxTestEnv(t)
	now := protocol.NowTimestamp()
	task := protocol.DispatchTask{
		ID: "task-tx-1", BotID: "bot-x", BotName: "x", Prompt: "原始", ThreadID: "thread-x",
		CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
	}
	// 创建最小 Bot 与话题以满足外键约束
	if err := st.SQLStore.UpsertBot(protocol.Bot{ID: "bot-x", Name: "x", AgentID: "codex", CreatedAt: now}); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	if err := st.SQLStore.UpsertThread(protocol.Thread{ID: "thread-x", BotID: "bot-x", Title: "t", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now}); err != nil {
		t.Fatalf("写入话题失败: %v", err)
	}
	eng.doSync(func() { eng.reloadLocked(false) })
	if err := eng.doSyncErr(func() error { return eng.upsertTaskLocked(task) }); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}
	eng.doSync(func() {
		for i := range eng.tasks {
			if eng.tasks[i].ID == task.ID {
				eng.tasks[i].Steps = []protocol.TaskStep{{Text: "step-1", CreatedAt: now}}
			}
		}
	})
	seqBefore := uint64(0)
	eng.doSync(func() { seqBefore = eng.lastCommitSeq })
	innerErr := errors.New("inner boom")
	var gotErr error
	eng.doSync(func() {
		gotErr = eng.commitLocked(func(s *txSession) error {
			_, _, err := eng.mutateTaskCondTx(s, task.ID, func(tk *protocol.DispatchTask) bool {
				tk.Prompt = "被污染"
				return true
			})
			if err != nil {
				return err
			}
			return innerErr
		})
	})
	if !errors.Is(gotErr, innerErr) {
		t.Fatalf("应返回内层错误，实际 %v", gotErr)
	}
	for _, tk := range st.SQLStore.LoadTasks() {
		if tk.ID == task.ID && tk.Prompt != "原始" {
			t.Fatalf("事务回滚后库内任务不得被修改: %+v", tk)
		}
	}
	eng.doSync(func() {
		for _, tk := range eng.tasks {
			if tk.ID != task.ID {
				continue
			}
			if tk.Prompt != "原始" || len(tk.Steps) != 1 || tk.Steps[0].Text != "step-1" {
				t.Fatalf("事务回滚后内存任务须零污染且保留 Steps: %+v", tk)
			}
		}
		if eng.lastCommitSeq != seqBefore {
			t.Fatalf("回滚后 lastCommitSeq 不得变化: %d -> %d", seqBefore, eng.lastCommitSeq)
		}
	})

	// 内层写入失败但被吞掉时，外层仍必须回滚
	failed := errors.New("注入写盘失败")
	st.SQLStore.SetTxOpHook(func(op string) error {
		if op == "upsert_thread" {
			return failed
		}
		return nil
	})
	defer st.SQLStore.SetTxOpHook(nil)
	swallowedErr := eng.doSyncErr(func() error {
		return eng.commitLocked(func(s *txSession) error {
			_ = s.PutThread(protocol.Thread{ID: "thread-y", BotID: "bot-x", Title: "y", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now})
			return nil // 故意吞错
		})
	})
	if !errors.Is(swallowedErr, failed) {
		t.Fatalf("吞掉内层错误也必须导致外层回滚，实际 %v", swallowedErr)
	}
	for _, th := range st.SQLStore.LoadThreads() {
		if th.ID == "thread-y" {
			t.Fatal("内层失败后不得落库新话题")
		}
	}
}

func TestCommitFailureZeroPollutionPreservesSteps(t *testing.T) {
	eng, st := newTxTestEnv(t)
	now := protocol.NowTimestamp()
	if err := st.SQLStore.UpsertBot(protocol.Bot{ID: "bot-x", Name: "x", AgentID: "codex", CreatedAt: now}); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	if err := st.SQLStore.UpsertThread(protocol.Thread{ID: "thread-x", BotID: "bot-x", Title: "t", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now}); err != nil {
		t.Fatalf("写入话题失败: %v", err)
	}
	eng.doSync(func() { eng.reloadLocked(false) })
	task := protocol.DispatchTask{
		ID: "task-commit-fail", BotID: "bot-x", BotName: "x", Prompt: "原始", ThreadID: "thread-x",
		CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
	}
	if err := eng.doSyncErr(func() error { return eng.upsertTaskLocked(task) }); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}
	eng.doSync(func() {
		for i := range eng.tasks {
			if eng.tasks[i].ID == task.ID {
				eng.tasks[i].Steps = []protocol.TaskStep{{Text: "keep-me", CreatedAt: now}}
			}
		}
	})
	seqBefore := uint64(0)
	eng.doSync(func() { seqBefore = eng.lastCommitSeq })
	st.commitFails.Store(1)
	err := eng.doSyncErr(func() error {
		return eng.commitLocked(func(s *txSession) error {
			_, _, err := eng.mutateTaskCondTx(s, task.ID, func(tk *protocol.DispatchTask) bool {
				tk.Prompt = "提交失败不应污染"
				return true
			})
			return err
		})
	})
	if err == nil {
		t.Fatal("提交失败应返回错误")
	}
	for _, tk := range st.SQLStore.LoadTasks() {
		if tk.ID == task.ID && tk.Prompt != "原始" {
			t.Fatalf("提交失败库内任务不得变化: %+v", tk)
		}
	}
	eng.doSync(func() {
		for _, tk := range eng.tasks {
			if tk.ID != task.ID {
				continue
			}
			if tk.Prompt != "原始" || len(tk.Steps) != 1 || tk.Steps[0].Text != "keep-me" {
				t.Fatalf("提交失败内存镜像应零污染且保留 Steps: %+v", tk)
			}
		}
		if eng.lastCommitSeq != seqBefore {
			t.Fatalf("提交失败 lastCommitSeq 不得推进: %d -> %d", seqBefore, eng.lastCommitSeq)
		}
	})
}

func TestCommitApplyDoubleFailureFailsClosed(t *testing.T) {
	t.Run("apply-hook", func(t *testing.T) {
		eng, st := newTxTestEnv(t)
		now := protocol.NowTimestamp()
		if err := st.SQLStore.UpsertBot(protocol.Bot{ID: "bot-x", Name: "x", AgentID: "codex", CreatedAt: now}); err != nil {
			t.Fatalf("写入 Bot 失败: %v", err)
		}
		if err := st.SQLStore.UpsertThread(protocol.Thread{ID: "thread-x", BotID: "bot-x", Title: "t", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now}); err != nil {
			t.Fatalf("写入话题失败: %v", err)
		}
		eng.doSync(func() { eng.reloadLocked(false) })
		eng.txApplyFailureHook = func() error { return errors.New("apply failed") }
		err := eng.doSyncErr(func() error {
			return eng.commitLocked(func(s *txSession) error {
				_, err := s.PutTask(protocol.DispatchTask{
					ID: "task-fatal", BotID: "bot-x", BotName: "x", Prompt: "p", ThreadID: "thread-x",
					CreatedAt: now, Status: protocol.TaskStatusQueued,
					FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
				})
				return err
			})
		})
		if err == nil {
			t.Fatal("本地恢复失败应返回错误")
		}
		if eng.FatalErr() == nil {
			t.Fatal("提交成功但本地恢复失败应 fail-closed 记录致命错误")
		}
		if eng.doSync(func() {}) {
			t.Fatal("fail-closed 后主循环应停止")
		}
	})
	t.Run("seq-gap-and-reload-failure", func(t *testing.T) {
		eng, st := newTxTestEnv(t)
		now := protocol.NowTimestamp()
		if err := st.SQLStore.UpsertBot(protocol.Bot{ID: "bot-x", Name: "x", AgentID: "codex", CreatedAt: now}); err != nil {
			t.Fatalf("写入 Bot 失败: %v", err)
		}
		if err := st.SQLStore.UpsertThread(protocol.Thread{ID: "thread-x", BotID: "bot-x", Title: "t", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now}); err != nil {
			t.Fatalf("写入话题失败: %v", err)
		}
		eng.doSync(func() { eng.reloadLocked(false) })
		// 引擎外提交推进 commit_seq，制造缺口
		if _, err := st.SQLStore.CommitTasks(func(tx store.TaskTx) error {
			_, err := tx.PutTask(protocol.DispatchTask{
				ID: "task-ext", BotID: "bot-x", BotName: "x", Prompt: "ext", ThreadID: "thread-x",
				CreatedAt: now, Status: protocol.TaskStatusQueued,
				FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
			})
			return err
		}); err != nil {
			t.Fatalf("外部提交失败: %v", err)
		}
		st.loadSeqFails.Store(1)
		err := eng.doSyncErr(func() error {
			return eng.commitLocked(func(s *txSession) error {
				_, err := s.PutTask(protocol.DispatchTask{
					ID: "task-gap", BotID: "bot-x", BotName: "x", Prompt: "gap", ThreadID: "thread-x",
					CreatedAt: now, Status: protocol.TaskStatusQueued,
					FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
				})
				return err
			})
		})
		if err == nil {
			t.Fatal("序号缺口且重载失败应返回错误")
		}
		if eng.FatalErr() == nil {
			t.Fatal("提交成功但恢复双失败应 fail-closed")
		}
		if eng.doSync(func() {}) {
			t.Fatal("fail-closed 后主循环应停止")
		}
	})
}

// doSyncErr 在主循环内执行 fn 并返回其错误。
func (e *Engine) doSyncErr(fn func() error) error {
	var err error
	if !e.doSync(func() { err = fn() }) {
		return context.Canceled
	}
	return err
}
