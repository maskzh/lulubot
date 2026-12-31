package engine

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestP2FullQueueBoardWriteNoDeadlock(t *testing.T) {
	e, st := newAuditEngine(t)
	project := protocol.Project{ID: "prj-queue", Name: "queue", Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	e.doSync(func() { e.reloadProjectsLocked(false) })

	done := make(chan error, 1)
	go func() {
		e.doSync(func() {
			for len(e.cmdCh) < cap(e.cmdCh) {
				e.doAsync(func() {})
			}
			_, _, err := e.appendBoardEntryLocked(project.ID, store.BoardEntry{Kind: store.BoardEntryKindNote, Text: "full-queue"})
			done <- err
		})
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("满队列写板失败: %v", err)
		}
	case <-time.After(time.Second):
		<-e.cmdCh
		t.Fatalf("主循环满队列时写板自锁死")
	}
	rows, err := st.LoadBoardEntries(project.ID)
	if err != nil || len(rows) != 1 {
		t.Fatalf("看板写入条数异常: len=%d err=%v", len(rows), err)
	}
}

func TestP2SiblingSubagentReportsWakeIndependently(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-siblings", Name: "siblings", LeadBotID: lead.ID, Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	var reportErr error
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		_, _, _ = st.UpsertBoardState(project.ID, func(state *store.BoardState) bool {
			state.CoordinatorBotID = lead.ID
			return true
		})
		th, threadErr := e.createThreadRecordLocked(lead, "项目话题", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		if threadErr != nil {
			reportErr = threadErr
			return
		}
		e.tasks = append(e.tasks, protocol.DispatchTask{ID: "busy-task", BotID: lead.ID, ThreadID: th.ID, Status: protocol.TaskStatusRunning})
		reportErr = e.commitLocked(func(s *txSession) error {
			for _, child := range []string{"child-a", "child-b"} {
				entry := store.BoardEntry{
					Kind:         store.BoardEntryKindSubagent,
					TaskID:       child,
					ParentTaskID: "parent",
					FromName:     subagentBoardSenderPrefix + child,
					TargetBotID:  lead.ID,
					Text:         child + " 汇报",
					DedupKey:     "subagent-turn:" + child + ":2",
				}
				res, _, _, err := s.AppendSubagentBoardReport(project.ID, entry, func(*store.BoardState) bool { return true })
				if err != nil {
					return err
				}
				if _, err := e.enqueueBoardWakeTx(s, boardWakeSpec{
					BoardKey: project.ID, Target: lead, TargetThreadID: th.ID, SenderID: lead.ID,
					ParentTaskID: "parent", TurnID: "turn-x", Prompt: entry.Text,
					CountWake: true, Subagent: true, EventSeq: res.Seq, DedupKey: "wake:" + entry.DedupKey + ":" + lead.ID,
				}); err != nil {
					return err
				}
			}
			return nil
		})
	})
	if reportErr != nil {
		t.Fatalf("子代理汇报登记失败: %v", reportErr)
	}
	entries, err := st.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatal(err)
	}
	wakes := 0
	for _, row := range entries {
		if row.Kind == store.BoardEntryKindWake {
			wakes++
		}
	}
	if wakes != 2 {
		t.Fatalf("同父任务两个独立子代理应产生 2 条 wake 日志，实际 %d: %+v", wakes, entries)
	}
	state, err := st.LoadBoardState(project.ID)
	if err != nil || state.WakeCountByTurn["turn-x"] != 0 {
		t.Fatalf("子代理唤醒应独立计数，不消耗 Bot 间协作预算: state=%+v err=%v", state, err)
	}
}

func TestP2ResumeArchivingOnStartup(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-resume", Name: "resume", LeadBotID: lead.ID, Status: protocol.ProjectStatusArchiving}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	var threadID string
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		th, createErr := e.createThreadRecordLocked(lead, "残留项目话题", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		if createErr != nil {
			t.Errorf("创建项目话题失败: %v", createErr)
			return
		}
		threadID = th.ID
	})
	if threadID == "" {
		t.Fatal("未创建项目话题")
	}
	e.resumeArchivingProjects()
	stored := protocol.Project{}
	projects, err := st.LoadProjects()
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range projects {
		if p.ID == project.ID {
			stored = p
		}
	}
	if stored.Status != protocol.ProjectStatusArchived || stored.ArchivedAt == nil {
		t.Fatalf("archiving 项目启动对账后应归档: %+v", stored)
	}
	for _, th := range st.LoadThreads() {
		if th.ID != threadID {
			continue
		}
		if !th.IsOpen() {
			t.Fatalf("残留项目话题归档后应保留开放只读可查: %+v", th)
		}
		if err := e.threadServiceErrLocked(th); err == nil {
			t.Fatalf("已归档项目话题应冻结写入: %+v", th)
		}
	}
}

func TestP2BusySubagentWakePreservesTurnAndArchivedRejectsReport(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-sub", Name: "sub", LeadBotID: lead.ID, Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	var th protocol.Thread
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		th, err = e.createThreadRecordLocked(lead, "子代理父话题", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		e.tasks = append(e.tasks, protocol.DispatchTask{ID: "parent", Status: protocol.TaskStatusRunning, ThreadID: th.ID, BotID: lead.ID, TurnID: "original-turn"})
	})
	if err != nil {
		t.Fatal(err)
	}
	child := "sub-demo-001"
	if _, _, err := st.UpsertBoardState(project.ID, func(state *store.BoardState) bool {
		state.CoordinatorBotID = lead.ID
		state.Subagents[child] = store.SubagentWatch{OwnerBotID: lead.ID, ParentTaskID: "parent", ParentThreadID: th.ID, LaunchID: "launch1", SubagentID: child}
		return true
	}); err != nil {
		t.Fatal(err)
	}
	run := func(turn int) {
		e.reconcileWatchedSubagents(context.Background(), map[string][]protocol.SubagentTerminalInfo{
			lead.ID: {{Name: child, IsLive: true, Turn: &turn, Status: protocol.BotRuntimeStatus{State: protocol.BotStateIdle}}},
		})
	}
	run(1)
	state, err := st.LoadBoardState(project.ID)
	if err != nil || state.WakeCountByTurn["original-turn"] != 0 {
		t.Fatalf("子代理唤醒不应消耗 Bot 间回合预算: %+v err=%v", state, err)
	}
	found := false
	for _, tk := range st.LoadTasks() {
		if tk.BotID == lead.ID && tk.ThreadID == th.ID && tk.ParentTaskID != nil && *tk.ParentTaskID == "parent" {
			found = true
			if tk.TurnID != "original-turn" {
				t.Fatalf("忙时挂起唤醒应在原回合投递: got=%s", tk.TurnID)
			}
		}
	}
	if !found {
		t.Fatalf("子代理汇报应创建 queued 唤醒任务")
	}
	if res, err := e.archiveProject(archiveProjectParams{ProjectID: project.ID, Confirm: true}); err != nil || !res.Archived {
		t.Fatalf("归档失败: %+v err=%v", res, err)
	}
	before, _ := st.LoadBoardEntries(project.ID)
	run(2)
	after, _ := st.LoadBoardEntries(project.ID)
	if len(after) > len(before) {
		t.Fatalf("归档后子代理迟到汇报不得追加冻结看板: before=%d after=%d", len(before), len(after))
	}
}

func TestP2ThreadServiceRejectsRemovedProjectMember(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-member", Name: "member", LeadBotID: "other-lead", MemberBotIDs: []string{}, Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	th := protocol.Thread{ID: "th-removed", BotID: lead.ID, ProjectID: &project.ID, Status: protocol.ThreadStatusOpen}
	var svcErr error
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		svcErr = e.threadServiceErrLocked(th)
	})
	if svcErr == nil {
		t.Fatalf("已不在项目成员名单中的 Bot 话题应停服: %+v", th)
	}
}

func TestP2PendingWakeCircuitUsesOriginalTurn(t *testing.T) {
	for _, blocked := range []string{"original-turn", "other-turn"} {
		t.Run(blocked, func(t *testing.T) {
			e, st := newAuditEngine(t)
			lead, err := e.createLead(protocol.BuiltinAgents()[0])
			if err != nil {
				t.Fatal(err)
			}
			project := protocol.Project{ID: "prj-circuit", Name: "circuit", LeadBotID: lead.ID, Status: protocol.ProjectStatusActive}
			if err := st.EnsureProjectDirs(project); err != nil {
				t.Fatal(err)
			}
			if err := st.UpsertProject(project); err != nil {
				t.Fatal(err)
			}
			var th protocol.Thread
			e.doSync(func() {
				e.reloadProjectsLocked(false)
				th, err = e.createThreadRecordLocked(lead, "待唤醒话题", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
			})
			if err != nil {
				t.Fatal(err)
			}
			report, _, err := st.AppendBoardEntry(project.ID, store.BoardEntry{
				Kind: store.BoardEntryKindSubagent, TaskID: "sub-child", ParentTaskID: "parent",
				FromName: subagentBoardSenderPrefix + "sub-child", TargetBotID: lead.ID,
				TurnID: "original-turn", Text: "子代理汇报唤醒", DedupKey: "subagent-turn:child:1",
			})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := st.CommitTasks(func(tx store.TaskTx) error {
				_, err := tx.InsertBoardDelivery(store.BoardDelivery{BoardKey: project.ID, EventSeq: report.Seq, TargetThreadID: th.ID, State: "pending"})
				return err
			}); err != nil {
				t.Fatal(err)
			}
			if _, _, err := st.AppendBoardEntry(project.ID, store.BoardEntry{
				Kind: store.BoardEntryKindSystem, TurnID: blocked, FromBotID: protocol.BoardUserActorID,
				Text: "熔断", DedupKey: protocol.BoardCircuitBreakDedupPrefix + blocked,
			}); err != nil {
				t.Fatal(err)
			}
			e.doSync(func() {
				_ = e.commitLocked(func(s *txSession) error { return e.resumePendingBoardDeliveriesTx(s) })
			})
			found := false
			for _, tk := range st.LoadTasks() {
				if tk.BotID == lead.ID && tk.ThreadID == th.ID {
					found = true
					if tk.TurnID != "original-turn" {
						t.Fatalf("恢复唤醒应在原回合投递: got=%s", tk.TurnID)
					}
				}
			}
			if found != (blocked != "original-turn") {
				t.Fatalf("按原 wake 回合判熔断异常: blocked=%s delivered=%v", blocked, found)
			}
		})
	}
}

func TestP2ReclaimSkipsArchivedProjectReadOnlyThreads(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	active := protocol.Project{ID: "prj-reclaim-active", Name: "active", LeadBotID: lead.ID, Status: protocol.ProjectStatusActive}
	archived := protocol.Project{ID: "prj-reclaim-archived", Name: "archived", LeadBotID: lead.ID, Status: protocol.ProjectStatusArchived}
	for _, p := range []protocol.Project{active, archived} {
		if err := st.EnsureProjectDirs(p); err != nil {
			t.Fatal(err)
		}
		if err := st.UpsertProject(p); err != nil {
			t.Fatal(err)
		}
	}
	staleAt := protocol.NewTimestamp(time.Now().Add(-2 * time.Hour))
	var activeThreadID, archivedThreadID, privateThreadID string
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		thActive, err := e.createThreadRecordLocked(lead, "活跃派单", protocol.ThreadKindDispatch, nil, nil, &active.ID, nil)
		if err != nil {
			t.Errorf("创建活跃派单话题失败: %v", err)
			return
		}
		thArchived, err := e.createThreadRecordLocked(lead, "归档派单", protocol.ThreadKindDispatch, nil, nil, &archived.ID, nil)
		if err != nil {
			t.Errorf("创建归档派单话题失败: %v", err)
			return
		}
		thPrivate, err := e.createThreadRecordLocked(lead, "非项目派单", protocol.ThreadKindDispatch, nil, nil, nil, nil)
		if err != nil {
			t.Errorf("创建非项目派单话题失败: %v", err)
			return
		}
		activeThreadID, archivedThreadID = thActive.ID, thArchived.ID
		privateThreadID = thPrivate.ID
		for i := range e.threads {
			if e.threads[i].ID == activeThreadID || e.threads[i].ID == archivedThreadID || e.threads[i].ID == privateThreadID {
				e.threads[i].LastActiveAt = staleAt
			}
		}
		e.idleReclaimDuration = time.Second
		e.reclaimOrphanDispatchThreadsLocked(time.Now())
	})
	for _, th := range st.LoadThreads() {
		if (th.ID == activeThreadID || th.ID == archivedThreadID) && !th.IsOpen() {
			t.Fatalf("项目派单话题不应被空闲/孤儿回收自动关闭（应由 reply(close=true) 或用户关闭）: %+v", th)
		}
		if th.ID == privateThreadID && th.IsOpen() {
			t.Fatalf("非项目派单话题应保持空闲回收自动关闭: %+v", th)
		}
	}
}

func TestP2InactiveProjectThreadRejectsRenameAndClose(t *testing.T) {
	for _, status := range []string{protocol.ProjectStatusArchiving, protocol.ProjectStatusArchived} {
		t.Run(status, func(t *testing.T) {
			e, st := newAuditEngine(t)
			lead, err := e.createLead(protocol.BuiltinAgents()[0])
			if err != nil {
				t.Fatal(err)
			}
			created, err := e.createProject(createProjectParams{Name: "readonly-" + status, LeadBotID: &lead.ID})
			if err != nil {
				t.Fatal(err)
			}
			projectID := created.Project.ID
			var th protocol.Thread
			e.doSync(func() {
				th, err = e.createThreadRecordLocked(lead, "before", protocol.ThreadKindUser, nil, nil, &projectID, nil)
			})
			if err != nil {
				t.Fatal(err)
			}
			if err := e.projectSync(func() error {
				project, ok := e.findProjectLocked(projectID)
				if !ok {
					return fmt.Errorf("项目不存在：%s", projectID)
				}
				project.Status = status
				if status == protocol.ProjectStatusArchived {
					now := protocol.NowTimestamp()
					project.ArchivedAt = &now
				}
				return e.saveProjectLocked(project)
			}); err != nil {
				t.Fatal(err)
			}
			if _, err := e.renameThread(th.ID, "after"); err == nil {
				t.Fatalf("%s 项目话题不应允许重命名", status)
			}
			if _, err := e.closeThread(th.ID); err == nil {
				t.Fatalf("%s 项目话题不应允许关闭", status)
			}
			for _, stored := range st.LoadThreads() {
				if stored.ID != th.ID {
					continue
				}
				if stored.Title != "before" || !stored.IsOpen() {
					t.Fatalf("%s 项目话题被改写或关闭: %+v", status, stored)
				}
				return
			}
			t.Fatal("未找到项目话题")
		})
	}
}

func TestP2MemberDispatchDeniedMessage(t *testing.T) {
	e, _ := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	upstream, err := e.createBotRecord("UpstreamA", nil, protocol.BuiltinAgents()[0].ID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() { e.reloadLocked(false) })

	project := protocol.Project{ID: "prj-member-deny", Name: "成员转派", LeadBotID: lead.ID, Status: protocol.ProjectStatusActive}
	projectNoLead := project
	projectNoLead.LeadBotID = ""
	upstreamID := upstream.ID
	threadFromA := protocol.Thread{ID: "th-from-a", BotID: upstream.ID, DispatchedByBotID: &upstreamID}
	threadFromLead := protocol.Thread{ID: "th-from-lead", DispatchedByBotID: &lead.ID}
	threadNoUpstream := protocol.Thread{ID: "th-no-upstream"}
	parentFromA := &protocol.DispatchTask{ID: "t-parent-a", FromBotID: &upstreamID}
	parentFromLead := &protocol.DispatchTask{ID: "t-parent-lead", FromBotID: &lead.ID}
	wantUpstreamA := fmt.Sprintf("当前派单任务不能直接转派给其他成员，请回传给「%s」或联系项目负责人「%s」", upstream.Name, lead.Name)
	wantLead := fmt.Sprintf("当前派单任务不能直接转派给其他成员，请回传给项目负责人「%s」", lead.Name)
	wantNoUpstream := fmt.Sprintf("非用户直接发起的任务不能直接向其他成员派单，请联系项目负责人「%s」", lead.Name)

	cases := []struct {
		name    string
		project protocol.Project
		thread  protocol.Thread
		parent  *protocol.DispatchTask
		want    string
	}{
		{"父任务上游为成员", project, threadFromA, parentFromA, wantUpstreamA},
		{"派单会话回退上游为成员", project, threadFromA, nil, wantUpstreamA},
		{"父任务上游为负责人", project, threadNoUpstream, parentFromLead, wantLead},
		{"派单会话回退上游为负责人", project, threadFromLead, nil, wantLead},
		{"无上游上下文", project, threadNoUpstream, nil, wantNoUpstream},
		{"负责人名称缺失回退", projectNoLead, threadNoUpstream, nil, "非用户直接发起的任务不能直接向其他成员派单，请联系项目负责人「lead」"},
	}
	e.doSync(func() {
		for _, tc := range cases {
			if got := e.memberDispatchDeniedMessageLocked(tc.project, tc.thread, tc.parent); got != tc.want {
				t.Errorf("%s: 被拒提示不符，期望 %q，实际 %q", tc.name, tc.want, got)
			}
		}
	})
}
