package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"reflect"
	"sort"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// --- C-1 静默结单按任务族判定 ---

type c1Harness struct {
	t       *testing.T
	eng     *Engine
	lead    protocol.Bot
	workerA protocol.Bot
	workerB protocol.Bot
	now     time.Time
	step    int
}

func newC1Harness(t *testing.T) *c1Harness {
	t.Helper()
	eng, _ := newB1Engine(t, &b1Runner{}, nil)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	workerA, err := eng.createBotRecord("WorkerA", nil, lead.AgentID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	workerB, err := eng.createBotRecord("WorkerB", nil, lead.AgentID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	return &c1Harness{t: t, eng: eng, lead: lead, workerA: workerA, workerB: workerB, now: time.Date(2026, 12, 28, 10, 0, 0, 0, time.UTC)}
}

func c1StrPtr(s string) *string { return &s }

func (h *c1Harness) task(id string, bot protocol.Bot, threadID, status, rootID, parentID, senderBotID, fromBotID string) protocol.DispatchTask {
	h.step++
	created := h.now.Add(time.Duration(h.step) * time.Second)
	tk := protocol.DispatchTask{
		ID: id, BotID: bot.ID, BotName: bot.Name, Prompt: id, DisplayPrompt: c1StrPtr(id),
		ThreadID: threadID, CreatedAt: protocol.NewTimestamp(created), Status: status,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if rootID != "" {
		tk.RootTaskID = c1StrPtr(rootID)
	}
	if parentID != "" {
		tk.ParentTaskID = c1StrPtr(parentID)
	}
	if senderBotID != "" {
		tk.SenderBotID = c1StrPtr(senderBotID)
	}
	if fromBotID != "" {
		tk.FromBotID = c1StrPtr(fromBotID)
	}
	return tk
}

func (h *c1Harness) putAll(tasks ...protocol.DispatchTask) {
	h.t.Helper()
	var err error
	if !h.eng.doSync(func() {
		err = h.eng.commitLocked(func(s *txSession) error {
			for _, tk := range tasks {
				rec, putErr := s.PutTask(tk)
				if putErr != nil {
					return putErr
				}
				h.eng.applyTaskUpsertMemoryLocked(tk, rec.Seq)
			}
			return nil
		})
	}) {
		h.t.Fatal("引擎已停止")
	}
	if err != nil {
		h.t.Fatalf("写入任务失败: %v", err)
	}
}

func (h *c1Harness) put(tasks ...protocol.DispatchTask) { h.putAll(tasks...) }

func (h *c1Harness) check(tk protocol.DispatchTask) (bool, []string) {
	var silent bool
	var names []string
	if !h.eng.doSync(func() {
		silent = h.eng.canSilentlyCompleteOnTurnEndLocked(tk)
		if tk.FromBotID == nil {
			if boardKey := h.eng.boardKeyForTaskLocked(tk); boardKey != "" {
				names = h.eng.pendingBoardDownstreamNames(boardKey, tk, tk.BotID)
			}
		}
	}) {
		h.t.Fatal("引擎已停止")
	}
	return silent, names
}

func (h *c1Harness) addSubagent(boardKey string, watch store.SubagentWatch) {
	h.t.Helper()
	var err error
	if !h.eng.doSync(func() {
		err = h.eng.commitLocked(func(s *txSession) error {
			_, _, txErr := s.UpdateBoardState(boardKey, func(st *store.BoardState) bool {
				if st.Subagents == nil {
					st.Subagents = make(map[string]store.SubagentWatch)
				}
				st.Subagents[watch.SubagentID] = watch
				return true
			})
			return txErr
		})
	}) {
		h.t.Fatal("引擎已停止")
	}
	if err != nil {
		h.t.Fatalf("写入子代理状态失败: %v", err)
	}
}

func (h *c1Harness) addPendingBoardDelivery(boardKey, targetThreadID, eventTaskID, eventParentTaskID string) {
	h.t.Helper()
	var err error
	if !h.eng.doSync(func() {
		err = h.eng.commitLocked(func(s *txSession) error {
			entry, _, appendErr := s.AppendBoardEntry(boardKey, store.BoardEntry{
				Timestamp: protocol.NewTimestamp(h.now), Kind: store.BoardEntryKindDispatch,
				TaskID: eventTaskID, ParentTaskID: eventParentTaskID,
				FromBotID: h.workerA.ID, FromName: h.workerA.Name, Text: "c1",
				DedupKey: "c1-" + boardKey + "-" + eventTaskID + "-" + eventParentTaskID,
			})
			if appendErr != nil {
				return appendErr
			}
			_, insertErr := s.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: entry.Seq, TargetThreadID: targetThreadID,
				State: "pending", CreatedMs: 1, UpdatedMs: 1,
			})
			return insertErr
		})
	}) {
		h.t.Fatal("引擎已停止")
	}
	if err != nil {
		h.t.Fatalf("写入待处理看板投递失败: %v", err)
	}
}

func (h *c1Harness) createProject(member protocol.Bot) protocol.Project {
	project := protocol.Project{
		ID: "prj-c1", Name: "C1项目", LeadBotID: h.lead.ID,
		MemberBotIDs: []string{h.lead.ID, member.ID}, Status: protocol.ProjectStatusActive,
		CreatedAt: protocol.NewTimestamp(h.now),
	}
	if err := h.eng.store.UpsertProject(project); err != nil {
		h.t.Fatal(err)
	}
	h.eng.doSync(func() { h.eng.reloadProjectsLocked(false) })
	return project
}

func (h *c1Harness) projectThread(bot protocol.Bot, projectID string) protocol.Thread {
	h.t.Helper()
	pid := projectID
	var out protocol.Thread
	var err error
	if !h.eng.doSync(func() {
		out, err = h.eng.createThreadRecordLocked(bot, "proj-"+bot.Name, protocol.ThreadKindDispatch, nil, nil, &pid, nil)
	}) {
		h.t.Fatal("引擎已停止")
	}
	if err != nil {
		h.t.Fatalf("创建项目会话失败: %v", err)
	}
	return out
}

func c1AssertNames(t *testing.T, names []string, want []string) {
	t.Helper()
	got := append([]string(nil), names...)
	sort.Strings(got)
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("pending 名单=%v 期望=%v", got, want)
	}
}

func c1ScenarioT1(t *testing.T) (*c1Harness, protocol.DispatchTask) {
	h := newC1Harness(t)
	u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "", "", "")
	b := h.task("c1-b", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
	h.put(u, b)
	return h, u
}

func c1ScenarioT2(t *testing.T) (*c1Harness, protocol.DispatchTask) {
	h := newC1Harness(t)
	project := h.createProject(h.workerB)
	leadThread := h.projectThread(h.lead, project.ID)
	workerThread := h.projectThread(h.workerB, project.ID)
	u1 := h.task("c1-u1", h.lead, leadThread.ID, protocol.TaskStatusCompleted, "", "", "", "")
	b := h.task("c1-b", h.workerB, workerThread.ID, protocol.TaskStatusRunning, "", "c1-u1", "", "")
	u2 := h.task("c1-u2", h.lead, leadThread.ID, protocol.TaskStatusRunning, "", "", "", "")
	h.put(u1, b, u2)
	h.addPendingBoardDelivery(project.ID, leadThread.ID, "c1-u1", "c1-u1")
	return h, u2
}

func c1ScenarioT4(t *testing.T) (*c1Harness, protocol.DispatchTask) {
	h := newC1Harness(t)
	u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "", "", "")
	a := h.task("c1-a", h.workerA, h.workerA.ID, protocol.TaskStatusCompleted, "c1-u", "c1-u", "", "")
	w := h.task("c1-w", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "c1-a", h.workerA.ID, "")
	b := h.task("c1-b", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
	h.put(u, a, w, b)
	return h, w
}

func c1ScenarioT7a(t *testing.T) (*c1Harness, protocol.DispatchTask) {
	h := newC1Harness(t)
	u1 := h.task("c1-u1", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u1", "", "", "")
	u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u2", "", "", "")
	h.put(u1, u2)
	h.addSubagent(u2.ID, store.SubagentWatch{SubagentID: "sub-1", ParentTaskID: u1.ID, ParentThreadID: h.lead.ID})
	return h, u2
}

func c1ScenarioT7b(t *testing.T) (*c1Harness, protocol.DispatchTask) {
	h := newC1Harness(t)
	u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u2", "", "", "")
	h.put(u2)
	h.addSubagent(u2.ID, store.SubagentWatch{SubagentID: "sub-2", ParentTaskID: u2.ID, ParentThreadID: "elsewhere"})
	return h, u2
}

func TestStageCTaskFamilySilentCompletion(t *testing.T) {
	t.Run("T1 用户任务派出运行中下游时静默结单", func(t *testing.T) {
		h, u := c1ScenarioT1(t)
		silent, names := h.check(u)
		if !silent {
			t.Fatal("T1 应静默结单")
		}
		c1AssertNames(t, names, []string{"WorkerB"})
	})

	t.Run("T2 同项目会话旧树下游与旧投递不泄漏", func(t *testing.T) {
		h, u2 := c1ScenarioT2(t)
		silent, names := h.check(u2)
		if silent {
			t.Fatal("T2 旧树下游与旧看板投递不得让新用户任务静默")
		}
		c1AssertNames(t, names, nil)
	})

	t.Run("T3 引用旧树消息的新任务不继承旧树静默", func(t *testing.T) {
		h := newC1Harness(t)
		u1 := h.task("c1-u1", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u1", "", "", "")
		b := h.task("c1-b", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u1", "c1-u1", "", "")
		u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u1", "c1-b", "", "")
		h.put(u1, b, u2)
		silent, names := h.check(u2)
		if silent {
			t.Fatal("T3 引用旧树消息的用户任务不应静默")
		}
		c1AssertNames(t, names, nil)
	})

	t.Run("T4 唤醒任务锚点回到用户任务且兄弟忙时静默", func(t *testing.T) {
		h, w := c1ScenarioT4(t)
		silent, names := h.check(w)
		if !silent {
			t.Fatal("T4 唤醒任务在兄弟任务仍忙时应静默")
		}
		c1AssertNames(t, names, []string{"WorkerB"})
	})

	t.Run("T5 多轮派单锚点跳过中间唤醒任务", func(t *testing.T) {
		h := newC1Harness(t)
		u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "", "", "")
		ta := h.task("c1-ta", h.workerA, h.workerA.ID, protocol.TaskStatusCompleted, "c1-u", "c1-u", "", "")
		w1 := h.task("c1-w1", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u", "c1-ta", h.workerA.ID, "")
		ta2 := h.task("c1-ta2", h.workerA, h.workerA.ID, protocol.TaskStatusCompleted, "c1-u", "c1-w1", "", "")
		w2 := h.task("c1-w2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "c1-ta2", h.workerA.ID, "")
		d := h.task("c1-d", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
		h.put(u, ta, w1, ta2, w2, d)
		silent, names := h.check(w2)
		if !silent {
			t.Fatal("T5 多轮派单锚点应回到最初用户任务并识别其下游")
		}
		c1AssertNames(t, names, []string{"WorkerB"})
	})

	t.Run("T6 接力下游忙时静默", func(t *testing.T) {
		h := newC1Harness(t)
		u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u", "", "", "")
		ta := h.task("c1-ta", h.workerA, h.workerA.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
		tb := h.task("c1-tb", h.workerB, h.workerB.ID, protocol.TaskStatusCompleted, "c1-u", "c1-ta", "", "")
		tc := h.task("c1-tc", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-tb", "", "")
		h.put(u, ta, tb, tc)
		silent, names := h.check(ta)
		if !silent {
			t.Fatal("T6 接力链下游仍在忙时应静默")
		}
		c1AssertNames(t, names, []string{"WorkerB"})
	})

	t.Run("T7 子代理按任务族而非会话归属", func(t *testing.T) {
		h, u2 := c1ScenarioT7a(t)
		silent, names := h.check(u2)
		if silent {
			t.Fatal("T7a 同会话但隶属于旧任务的未完成子代理不得静默")
		}
		c1AssertNames(t, names, nil)

		hb, u2b := c1ScenarioT7b(t)
		silent, names = hb.check(u2b)
		if !silent {
			t.Fatal("T7b 归属于当前任务的未完成子代理应静默")
		}
		c1AssertNames(t, names, []string{subagentBoardSenderPrefix + "sub-2"})
	})

	t.Run("T8 看板投递按任务族判定", func(t *testing.T) {
		t.Run("旧树事件", func(t *testing.T) {
			h := newC1Harness(t)
			u1 := h.task("c1-u1", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u1", "", "", "")
			u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u2", "", "", "")
			h.put(u1, u2)
			h.addPendingBoardDelivery(u1.ID, h.lead.ID, u1.ID, "")
			silent, _ := h.check(u2)
			if silent {
				t.Fatal("T8 旧树事件的待处理看板投递不得让新任务静默")
			}
		})
		t.Run("本族任务事件", func(t *testing.T) {
			h := newC1Harness(t)
			u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u2", "", "", "")
			h.put(u2)
			h.addPendingBoardDelivery(u2.ID, h.lead.ID, u2.ID, "")
			silent, _ := h.check(u2)
			if !silent {
				t.Fatal("T8 本族 task_id 的待处理看板投递应静默")
			}
		})
		t.Run("本族 parent_task_id 事件", func(t *testing.T) {
			h := newC1Harness(t)
			u2 := h.task("c1-u2", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u2", "", "", "")
			h.put(u2)
			h.addPendingBoardDelivery(u2.ID, h.lead.ID, "", u2.ID)
			silent, _ := h.check(u2)
			if !silent {
				t.Fatal("T8 本族 parent_task_id 的待处理看板投递应静默")
			}
		})
	})

	t.Run("T9 FromBotID 协作请求永不静默", func(t *testing.T) {
		h := newC1Harness(t)
		u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "", "", "")
		b := h.task("c1-b", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
		collab := h.task("c1-collab", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", h.workerA.ID)
		h.put(u, b, collab)
		silent, _ := h.check(collab)
		if silent {
			t.Fatal("T9 FromBotID 协作请求不得静默结单")
		}
	})

	t.Run("T10 合并唤醒的排队下一批属于本族", func(t *testing.T) {
		h := newC1Harness(t)
		u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u", "", "", "")
		a := h.task("c1-a", h.workerA, h.workerA.ID, protocol.TaskStatusCompleted, "c1-u", "c1-u", "", "")
		w := h.task("c1-w", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "c1-a", h.workerA.ID, "")
		next := h.task("c1-w-next", h.lead, h.lead.ID, protocol.TaskStatusQueued, "c1-u", "c1-a", h.workerA.ID, "")
		h.put(u, a, w, next)
		silent, _ := h.check(w)
		if !silent {
			t.Fatal("T10 本族内 queued 的合并唤醒下一批应允许静默等待")
		}
	})

	t.Run("T11 锚点已归档仍能解析任务族", func(t *testing.T) {
		h := newC1Harness(t)
		u := h.task("c1-u", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-u", "", "", "")
		seeds := []protocol.DispatchTask{u}
		for i := 0; i < 200; i++ {
			seeds = append(seeds, h.task(fmt.Sprintf("c1-fill-%03d", i), h.lead, h.lead.ID, protocol.TaskStatusCompleted, "", "", "", ""))
		}
		w := h.task("c1-w", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", h.workerA.ID, "")
		b := h.task("c1-b", h.workerB, h.workerB.ID, protocol.TaskStatusRunning, "c1-u", "c1-u", "", "")
		seeds = append(seeds, w, b)
		h.putAll(seeds...)
		archived, _, err := h.eng.store.LoadArchivedTasksForThread(h.lead.ID)
		if err != nil {
			t.Fatal(err)
		}
		hasArchivedU := false
		for _, tk := range archived {
			if tk.ID == u.ID {
				hasArchivedU = true
			}
		}
		if !hasArchivedU {
			t.Fatal("T11 前置条件失败：锚点任务未被归档")
		}
		silent, names := h.check(w)
		if !silent {
			t.Fatal("T11 锚点已归档时仍应解析任务族并静默")
		}
		c1AssertNames(t, names, []string{"WorkerB"})
	})

	t.Run("T12 ParentTaskID 成环不 panic 并按找不到锚点处理", func(t *testing.T) {
		h := newC1Harness(t)
		a := h.task("c1-a", h.lead, h.lead.ID, protocol.TaskStatusRunning, "c1-a", "c1-b", h.workerA.ID, "")
		b := h.task("c1-b", h.lead, h.lead.ID, protocol.TaskStatusCompleted, "c1-a", "c1-a", h.workerA.ID, "")
		h.put(a, b)
		var lineageLen int
		h.eng.doSync(func() { lineageLen = len(h.eng.store.TaskLineage(a.ID)) })
		if lineageLen == 0 || lineageLen > 2 {
			t.Fatalf("T12 成环血缘查询应受环保护，实际 %d 条", lineageLen)
		}
		silent, _ := h.check(a)
		if silent {
			t.Fatal("T12 找不到锚点时回退自身，无同族待处理任务不得静默")
		}
	})

	t.Run("T13 board pending 名单与静默判定口径一致", func(t *testing.T) {
		scenarios := []struct {
			name  string
			build func(*testing.T) (*c1Harness, protocol.DispatchTask)
		}{
			{"T1", c1ScenarioT1}, {"T2", c1ScenarioT2}, {"T4", c1ScenarioT4},
			{"T7a", c1ScenarioT7a}, {"T7b", c1ScenarioT7b},
		}
		for _, sc := range scenarios {
			h, tk := sc.build(t)
			silent, names := h.check(tk)
			if (len(names) > 0) != silent {
				t.Fatalf("T13 %s pending 名单非空=%v 与静默判定=%v 不一致", sc.name, len(names) > 0, silent)
			}
		}
	})
}

// --- C-2 提交热路径按会话增量 ---

func c2TaskWindow(eng *Engine, convID string) []protocol.DispatchTask {
	var out []protocol.DispatchTask
	eng.doSync(func() {
		out = eng.taskWindowForConversationLocked(convID, protocol.HistoryLimitPerConversation)
	})
	return out
}

func c2ApplyClientDelta(old []protocol.DispatchTask, delta protocol.TaskDelta, convID string) []protocol.DispatchTask {
	removed := make(map[string]struct{}, len(delta.RemovedIDs))
	for _, id := range delta.RemovedIDs {
		removed[id] = struct{}{}
	}
	oldSet := make(map[string]struct{}, len(old))
	for _, tk := range old {
		oldSet[tk.ID] = struct{}{}
	}
	upsertsByID := make(map[string]protocol.DispatchTask)
	newUpserts := make([]protocol.DispatchTask, 0)
	for _, tk := range delta.Upserted {
		if tk.ConversationID() != convID {
			continue
		}
		upsertsByID[tk.ID] = tk
		if _, exists := oldSet[tk.ID]; !exists {
			newUpserts = append(newUpserts, tk)
		}
	}
	out := make([]protocol.DispatchTask, 0, len(old)+len(newUpserts))
	out = append(out, newUpserts...)
	for _, tk := range old {
		if _, isRemoved := removed[tk.ID]; isRemoved {
			continue
		}
		if upd, ok := upsertsByID[tk.ID]; ok {
			out = append(out, upd)
			continue
		}
		out = append(out, tk)
	}
	return out
}

func c2ParseTaskEvents(t *testing.T, eng *Engine, cursor protocol.EventCursor) (deltas []protocol.TaskDelta, fulls [][]protocol.DispatchTask) {
	t.Helper()
	var events [][]byte
	eng.doSync(func() {
		var ok bool
		events, ok = eng.eventLog.EventsAfter(cursor)
		if !ok {
			t.Fatal("无法读取事件日志")
		}
	})
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil {
			continue
		}
		switch env.Event {
		case protocol.EventTasksChanged:
			var delta protocol.TaskDelta
			if err := json.Unmarshal(env.Data, &delta); err != nil {
				t.Fatalf("解析 tasksChanged 失败: %v", err)
			}
			deltas = append(deltas, delta)
		case protocol.EventTasks:
			var data protocol.TasksEventData
			if err := json.Unmarshal(env.Data, &data); err != nil {
				t.Fatalf("解析 tasks 失败: %v", err)
			}
			fulls = append(fulls, data.Tasks)
		}
	}
	return deltas, fulls
}

func TestStageCTaskDeltaMultiConversationMatchesServer(t *testing.T) {
	eng, _ := newB1Engine(t, &b1Runner{}, nil)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	var extraThreads []protocol.Thread
	var threadErr error
	eng.doSync(func() {
		for _, name := range []string{"conv-b", "conv-c"} {
			th, thErr := eng.createThreadRecordLocked(lead, name, protocol.ThreadKindDispatch, nil, nil, nil, nil)
			if thErr != nil {
				threadErr = thErr
				return
			}
			extraThreads = append(extraThreads, th)
		}
	})
	if threadErr != nil {
		t.Fatal(threadErr)
	}
	convA, convB, convC := lead.ID, extraThreads[0].ID, extraThreads[1].ID
	now := time.Date(2026, 12, 28, 11, 0, 0, 0, time.UTC)
	seed := func(id string, convID string, created time.Time) protocol.DispatchTask {
		dp := id
		return protocol.DispatchTask{
			ID: id, BotID: lead.ID, BotName: lead.Name, Prompt: dp, DisplayPrompt: &dp,
			ThreadID: convID, CreatedAt: protocol.NewTimestamp(created), Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
	}
	var seedErr error
	eng.doSync(func() {
		seedErr = eng.commitLocked(func(s *txSession) error {
			put := func(tk protocol.DispatchTask) error {
				rec, putErr := s.PutTask(tk)
				if putErr != nil {
					return putErr
				}
				eng.applyTaskUpsertMemoryLocked(tk, rec.Seq)
				return nil
			}
			for i := 0; i < 205; i++ {
				if err := put(seed(fmt.Sprintf("c2-a-%03d", i), convA, now.Add(time.Duration(i)*time.Second))); err != nil {
					return err
				}
			}
			for i := 0; i < 2; i++ {
				if err := put(seed(fmt.Sprintf("c2-b-%d", i), convB, now.Add(time.Duration(i)*time.Second))); err != nil {
					return err
				}
				if err := put(seed(fmt.Sprintf("c2-c-%d", i), convC, now.Add(time.Duration(i)*time.Second))); err != nil {
					return err
				}
			}
			return nil
		})
	})
	if seedErr != nil {
		t.Fatal(seedErr)
	}
	archivedBefore, _, err := eng.store.LoadArchivedTasksForThread(convA)
	if err != nil {
		t.Fatal(err)
	}
	oldA, oldB, oldC := c2TaskWindow(eng, convA), c2TaskWindow(eng, convB), c2TaskWindow(eng, convC)
	if len(oldA) != protocol.HistoryLimitPerConversation || len(oldB) != 2 || len(oldC) != 2 {
		t.Fatalf("旧窗口前置条件不符: A=%d B=%d C=%d", len(oldA), len(oldB), len(oldC))
	}
	var cursor protocol.EventCursor
	var taskC protocol.DispatchTask
	eng.doSync(func() {
		cursor = eng.eventLog.Cursor()
		for _, tk := range eng.tasks {
			if tk.ID == "c2-c-0" {
				taskC = tk
				break
			}
		}
	})
	var commitErr error
	eng.doSync(func() {
		commitErr = eng.commitLocked(func(s *txSession) error {
			newA := seed("c2-a-new", convA, now.Add(1000*time.Second))
			newB := seed("c2-b-new", convB, now.Add(1000*time.Second))
			for _, tk := range []protocol.DispatchTask{newA, newB} {
				rec, putErr := s.PutTask(tk)
				if putErr != nil {
					return putErr
				}
				eng.applyTaskUpsertMemoryLocked(tk, rec.Seq)
			}
			cand := taskC
			cand.Prompt = "C 会话并发更新"
			rec, putErr := s.PutTask(cand)
			if putErr != nil {
				return putErr
			}
			eng.applyTaskUpsertMemoryLocked(cand, rec.Seq)
			return nil
		})
	})
	if commitErr != nil {
		t.Fatal(commitErr)
	}
	archivedAfter, _, err := eng.store.LoadArchivedTasksForThread(convA)
	if err != nil {
		t.Fatal(err)
	}
	if len(archivedAfter) != len(archivedBefore)+1 {
		t.Fatalf("并发提交应归档 1 条任务: before=%d after=%d", len(archivedBefore), len(archivedAfter))
	}
	deltas, fulls := c2ParseTaskEvents(t, eng, cursor)
	if len(fulls) != 0 || len(deltas) != 1 {
		t.Fatalf("多会话并发提交应合并为单个 tasksChanged: deltas=%d fulls=%d", len(deltas), len(fulls))
	}
	clients := map[string][]protocol.DispatchTask{convA: oldA, convB: oldB, convC: oldC}
	for _, convID := range []string{convA, convB, convC} {
		applied := c2ApplyClientDelta(clients[convID], deltas[0], convID)
		server := c2TaskWindow(eng, convID)
		if !reflect.DeepEqual(applied, server) {
			t.Fatalf("会话 %s 客户端增量应用结果与服务端窗口不一致: client=%d server=%d", convID, len(applied), len(server))
		}
		for i := range server {
			if applied[i].ID != server[i].ID {
				t.Fatalf("会话 %s 第 %d 条顺序不一致: client=%s server=%s", convID, i, applied[i].ID, server[i].ID)
			}
		}
	}
	foundA, foundB, foundC := false, false, false
	for _, tk := range deltas[0].Upserted {
		switch tk.ID {
		case "c2-a-new":
			foundA = true
		case "c2-b-new":
			foundB = true
		case "c2-c-0":
			foundC = tk.Prompt == "C 会话并发更新"
		}
	}
	if !foundA || !foundB || !foundC {
		t.Fatalf("增量应包含三会话的新增与更新: A=%v B=%v C=%v", foundA, foundB, foundC)
	}
}

func TestStageCTaskDeltaOrderFailureFallsBackToFullTasks(t *testing.T) {
	eng, _ := newB1Engine(t, &b1Runner{}, nil)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 28, 12, 0, 0, 0, time.UTC)
	makeTask := func(id string, created time.Time) protocol.DispatchTask {
		dp := id
		return protocol.DispatchTask{
			ID: id, BotID: lead.ID, BotName: lead.Name, Prompt: dp, DisplayPrompt: &dp,
			ThreadID: lead.ID, CreatedAt: protocol.NewTimestamp(created), Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
	}
	oldTask := makeTask("c2-order-old", now)
	newTask := makeTask("c2-order-new", now.Add(time.Second))
	var errWrite error
	eng.doSync(func() {
		errWrite = eng.commitLocked(func(s *txSession) error {
			for _, tk := range []protocol.DispatchTask{oldTask, newTask} {
				rec, putErr := s.PutTask(tk)
				if putErr != nil {
					return putErr
				}
				eng.applyTaskUpsertMemoryLocked(tk, rec.Seq)
			}
			return nil
		})
	})
	if errWrite != nil {
		t.Fatal(errWrite)
	}
	oldWindow := c2TaskWindow(eng, lead.ID)
	if len(oldWindow) != 2 || oldWindow[0].ID != newTask.ID {
		t.Fatalf("旧窗口前置顺序不符: %+v", oldWindow)
	}
	var cursor protocol.EventCursor
	eng.doSync(func() { cursor = eng.eventLog.Cursor() })
	var commitErr error
	eng.doSync(func() {
		commitErr = eng.commitLocked(func(s *txSession) error {
			_, changed, txErr := eng.mutateTaskCondTx(s, oldTask.ID, func(tk *protocol.DispatchTask) bool {
				tk.Prompt = "更新时间触发重排"
				tk.CreatedAt = protocol.NewTimestamp(now.Add(10 * time.Second))
				return true
			})
			if txErr != nil {
				return txErr
			}
			if !changed {
				return fmt.Errorf("预期更新任务")
			}
			return nil
		})
	})
	if commitErr != nil {
		t.Fatal(commitErr)
	}
	deltas, fulls := c2ParseTaskEvents(t, eng, cursor)
	if len(deltas) != 0 || len(fulls) != 1 {
		t.Fatalf("顺序校验失败应退回完整 tasks 推送: deltas=%d fulls=%d", len(deltas), len(fulls))
	}
	server := c2TaskWindow(eng, lead.ID)
	if !reflect.DeepEqual(fulls[0], server) {
		t.Fatalf("完整推送应与服务端窗口一致: full=%d server=%d", len(fulls[0]), len(server))
	}
	if len(server) != 2 || server[0].ID != oldTask.ID || server[0].Prompt != "更新时间触发重排" {
		t.Fatalf("重排后窗口顺序或内容不符: %+v", server)
	}
}

// --- C-3 取消只打断本任务作废的 attempt ---

type c3DeliverRecorder struct {
	mu       sync.Mutex
	ctx      context.Context
	entered  chan struct{}
	released chan struct{}
	once     sync.Once
}

func (r *c3DeliverRecorder) signalEntered() {
	select {
	case r.entered <- struct{}{}:
	default:
	}
}

func waitC3Channel(t *testing.T, ch <-chan struct{}, desc string) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(5 * time.Second):
		t.Fatalf("等待超时：%s", desc)
	}
}

func TestC3CancelTaskDoesNotCancelUnrelatedStopAttempt(t *testing.T) {
	rec := &c3DeliverRecorder{entered: make(chan struct{}, 1), released: make(chan struct{})}
	var once sync.Once
	var stopCtx context.Context
	var ctxMu sync.Mutex
	runner := &b1Runner{
		onKill: func(ctx context.Context, _ string, _ int) error {
			ctxMu.Lock()
			stopCtx = ctx
			ctxMu.Unlock()
			rec.signalEntered()
			select {
			case <-rec.released:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		},
	}
	t.Cleanup(func() { once.Do(func() { close(rec.released) }) })
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	now := time.Now().UTC()
	task := b3Task("c3-running-task", bot, bot.ID, protocol.TaskStatusRunning, now)
	stageAUpsertTask(t, eng, task)
	var stopErr error
	eng.doSync(func() {
		stopErr = eng.commitLocked(func(s *txSession) error {
			return eng.enqueueStopTxLocked(s, bot.ID, th.Run.Generation, true, "c3-stop", timeNowMs(eng))
		})
	})
	if stopErr != nil {
		t.Fatal(stopErr)
	}
	waitC3Channel(t, rec.entered, "stop attempt 进入执行")
	if err := eng.cancelTask(task); err != nil {
		t.Fatal(err)
	}
	ctxMu.Lock()
	capturedCtx := stopCtx
	ctxMu.Unlock()
	if capturedCtx == nil || capturedCtx.Err() != nil {
		t.Fatalf("取消其他任务不得取消 stop attempt: err=%v", capturedCtx.Err())
	}
	var stopDeliveryID string
	eng.doSync(func() {
		if at := eng.activeAttempts[bot.ID]; at != nil {
			stopDeliveryID = at.deliveryID
		}
	})
	if stopDeliveryID == "" {
		t.Fatal("stop attempt 不应被取消或清理")
	}
	rows, _ := b1DeliveriesForThread(eng.store, bot.ID)
	interruptQueued := false
	for _, d := range rows {
		if d.Kind == deliveryKindStop && d.ID == stopDeliveryID && d.State != deliveryStateSending {
			t.Fatalf("stop 行应仍在执行中: %+v", d)
		}
		if d.Kind == deliveryKindInterrupt && d.TaskID == task.ID && d.State == deliveryStatePending {
			interruptQueued = true
		}
	}
	if !interruptQueued {
		t.Fatalf("取消任务应入队排队的 interrupt 行: %+v", rows)
	}
	got, ok := stageATaskByID(t, eng.store, task.ID)
	if !ok || got.Status != protocol.TaskStatusCancelled {
		t.Fatalf("任务应已取消: %+v", got)
	}
}

func TestC3CancelTaskCancelsOwnSendingDelivery(t *testing.T) {
	rec := &c3DeliverRecorder{entered: make(chan struct{}, 1), released: make(chan struct{})}
	var ctxMu sync.Mutex
	var sendCtx context.Context
	runner := &b1Runner{
		onSend: func(ctx context.Context, _, _ string) (string, error) {
			ctxMu.Lock()
			sendCtx = ctx
			ctxMu.Unlock()
			rec.signalEntered()
			select {
			case <-ctx.Done():
				return "", ctx.Err()
			case <-rec.released:
				return `{"turn":2,"status":"idle"}`, nil
			}
		},
	}
	t.Cleanup(func() { close(rec.released) })
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	now := time.Now().UTC()
	task := b3Task("c3-own-deliver", bot, bot.ID, protocol.TaskStatusRunning, now)
	stageAUpsertTask(t, eng, task)
	payload := deliveryPayload{
		TaskID: task.ID, ThreadID: bot.ID, Message: `<lulubot task="` + task.ID + `">投递</lulubot>`,
		SendToken: "c3-send-token", RetryEpoch: 1, BotID: bot.ID, BotName: bot.Name,
	}
	b1InsertPendingDelivery(t, eng, task, payload, "1")
	waitC3Channel(t, rec.entered, "deliver attempt 进入发送")
	if err := eng.cancelTask(task); err != nil {
		t.Fatal(err)
	}
	ctxMu.Lock()
	capturedCtx := sendCtx
	ctxMu.Unlock()
	if capturedCtx == nil || capturedCtx.Err() == nil {
		t.Fatal("本任务 sending deliver 的 attempt ctx 应被取消")
	}
	rows, _ := eng.store.ListDeliveriesForTask(task.ID)
	superseded := false
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver {
			if d.State != deliveryStateSuperseded {
				t.Fatalf("本任务 deliver 行应变为 superseded: %+v", d)
			}
			superseded = true
		}
	}
	if !superseded {
		t.Fatalf("未找到 deliver 行: %+v", rows)
	}
	got, ok := stageATaskByID(t, eng.store, task.ID)
	if !ok || got.Status != protocol.TaskStatusCancelled {
		t.Fatalf("任务应已取消: %+v", got)
	}
}

func TestC3CancelTaskCancelsOwnWaitingEnsureDelivery(t *testing.T) {
	rec := &c3DeliverRecorder{entered: make(chan struct{}, 1), released: make(chan struct{})}
	var ctxMu sync.Mutex
	var ensureCtx context.Context
	runner := &b1Runner{
		onRun: func(ctx context.Context, _ string) error {
			ctxMu.Lock()
			ensureCtx = ctx
			ctxMu.Unlock()
			rec.signalEntered()
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-rec.released:
				return nil
			}
		},
	}
	t.Cleanup(func() { close(rec.released) })
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	task := b3Task("c3-own-ensure", bot, bot.ID, protocol.TaskStatusRunning, now)
	stageAUpsertTask(t, eng, task)
	payload := deliveryPayload{
		TaskID: task.ID, ThreadID: bot.ID, Message: `<lulubot task="` + task.ID + `">冷启动</lulubot>`,
		SendToken: "c3-ensure-token", RetryEpoch: 1, BotID: bot.ID, BotName: bot.Name,
	}
	b1InsertPendingDelivery(t, eng, task, payload, "1")
	waitC3Channel(t, rec.entered, "deliver attempt 进入等待 ensure")
	if err := eng.cancelTask(task); err != nil {
		t.Fatal(err)
	}
	ctxMu.Lock()
	capturedCtx := ensureCtx
	ctxMu.Unlock()
	if capturedCtx == nil || capturedCtx.Err() == nil {
		t.Fatal("等待 ensure 的 deliver attempt ctx 应被取消")
	}
	rows, _ := eng.store.ListDeliveriesForTask(task.ID)
	superseded := false
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver {
			if d.State != deliveryStateSuperseded {
				t.Fatalf("等待 ensure 的 deliver 行应变为 superseded: %+v", d)
			}
			superseded = true
		}
	}
	if !superseded {
		t.Fatalf("未找到 deliver 行: %+v", rows)
	}
}

func TestC3SchedulePauseOnlyCancelsSupersededAttempt(t *testing.T) {
	eng, _ := newB1Engine(t, &b1Runner{}, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	var extra protocol.Thread
	var threadErr error
	eng.doSync(func() {
		extra, threadErr = eng.createThreadRecordLocked(bot, "c3-schedule-other", protocol.ThreadKindDispatch, nil, nil, nil, nil)
	})
	if threadErr != nil {
		t.Fatal(threadErr)
	}
	nowMs := timeNowMs(eng)
	makeScheduleDelivery := func(id, threadID string) store.Delivery {
		payload := deliveryPayload{ScheduleID: "sc-pause", ThreadID: threadID, BotID: bot.ID, BotName: bot.Name}
		return store.Delivery{
			ID: id, ThreadID: threadID, Kind: deliveryKindSchedule, Priority: deliveryPriorityNormal,
			DedupKey: threadID + ":schedule:" + id, State: deliveryStateSending, Attempt: 1,
			Payload: marshalDeliveryPayload(payload), CreatedMs: nowMs, UpdatedMs: nowMs,
		}
	}
	dlvMatch := makeScheduleDelivery("dlv-sched-match", bot.ID)
	dlvOther := makeScheduleDelivery("dlv-sched-other", extra.ID)
	var insertErr error
	eng.doSync(func() {
		insertErr = eng.commitLocked(func(s *txSession) error {
			for _, d := range []store.Delivery{dlvMatch, dlvOther} {
				if _, err := s.InsertDelivery(d); err != nil {
					return err
				}
			}
			return nil
		})
	})
	if insertErr != nil {
		t.Fatal(insertErr)
	}
	matchCtx, cancelMatch := context.WithCancel(context.Background())
	otherCtx, cancelOther := context.WithCancel(context.Background())
	t.Cleanup(func() { cancelMatch(); cancelOther() })
	eng.doSync(func() {
		eng.activeAttempts[bot.ID] = &deliveryAttemptState{workerID: 1, deliveryID: dlvMatch.ID, attempt: 1, generation: 1, cancel: cancelMatch}
		eng.activeAttempts[extra.ID] = &deliveryAttemptState{workerID: 2, deliveryID: "dlv-unrelated-stop", attempt: 1, generation: 1, cancel: cancelOther}
		eng.handleSchedulePauseTransitionsLocked(
			[]protocol.BotSchedule{{ID: "sc-pause", Enabled: true, FireCount: 1}},
			[]protocol.BotSchedule{{ID: "sc-pause", Enabled: false, FireCount: 1}},
		)
	})
	if matchCtx.Err() == nil {
		t.Fatal("被作废的 schedule 行对应 attempt 应被取消")
	}
	if otherCtx.Err() != nil {
		t.Fatal("未被作废的其他行 attempt 不得被取消")
	}
	rows, err := eng.store.ListDeliveriesForTask("")
	if err != nil {
		t.Fatal(err)
	}
	_ = rows
	for _, threadID := range []string{bot.ID, extra.ID} {
		threadRows, listErr := eng.store.ListOpenDeliveries(threadID)
		if listErr != nil {
			t.Fatal(listErr)
		}
		if len(threadRows) != 0 {
			t.Fatalf("被作废的 schedule 行不应保留在未决投递中: %+v", threadRows)
		}
	}
	d1, ok1, err1 := eng.store.GetDelivery(dlvMatch.ID)
	d2, ok2, err2 := eng.store.GetDelivery(dlvOther.ID)
	if err1 != nil || err2 != nil || !ok1 || !ok2 || d1.State != deliveryStateSuperseded || d2.State != deliveryStateSuperseded {
		t.Fatalf("暂停应作废两行 schedule 投递: d1=%+v d2=%+v err1=%v err2=%v", d1, d2, err1, err2)
	}
}
