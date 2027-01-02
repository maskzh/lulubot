package engine

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
	"github.com/maskzh/lulubot/server/internal/store"
)

type projectScheduleFixture struct {
	eng        *Engine
	st         *store.SQLStore
	backend    *engineMCPBackend
	lead       protocol.Bot
	worker     protocol.Bot
	member2    protocol.Bot
	outsider   protocol.Bot
	project    protocol.Project
	leadCaller mcp.Caller
}

func newProjectScheduleFixture(t *testing.T) *projectScheduleFixture {
	t.Helper()
	eng, st := newAuditEngine(t)
	agent := protocol.BuiltinAgents()[0]
	lead, err := eng.createLead(agent)
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	worker, err := eng.createBotForUI(agent)
	if err != nil {
		t.Fatalf("创建成员 Bot 失败: %v", err)
	}
	member2, err := eng.createBotForUI(agent)
	if err != nil {
		t.Fatalf("创建第二成员 Bot 失败: %v", err)
	}
	outsider, err := eng.createBotForUI(agent)
	if err != nil {
		t.Fatalf("创建非成员 Bot 失败: %v", err)
	}
	dir := t.TempDir()
	project, err := eng.createProject(createProjectParams{Name: "项目定时测试", Dir: &dir, LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	for _, botID := range []string{worker.ID, member2.ID} {
		if _, err := eng.inviteProjectMember(projectMemberParams{ProjectID: project.Project.ID, BotID: botID}); err != nil {
			t.Fatalf("邀请成员失败: %v", err)
		}
	}
	leadCaller := projectThreadCaller(t, eng, lead.ID, project.Project.ID)
	return &projectScheduleFixture{
		eng: eng, st: st, backend: &engineMCPBackend{eng: eng},
		lead: lead, worker: worker, member2: member2, outsider: outsider,
		project: project.Project, leadCaller: leadCaller,
	}
}

func projectThreadCaller(t *testing.T, eng *Engine, botID, projectID string) mcp.Caller {
	t.Helper()
	th, err := eng.createThread(botID, "项目会话-"+botID, nil, &projectID)
	if err != nil {
		t.Fatalf("创建项目会话失败: %v", err)
	}
	return installCallerForThread(t, eng, botID, th.ID)
}

func createProjectScheduleViaMCP(t *testing.T, f *projectScheduleFixture, caller mcp.Caller, params mcp.ScheduleCreateParams) protocol.BotSchedule {
	t.Helper()
	if params.Cron == nil && params.DelaySeconds == nil && params.FireAt == nil {
		cron := "0 9 * * *"
		params.Cron = &cron
	}
	if _, err := f.backend.ScheduleCreate(context.Background(), caller, params); err != nil {
		t.Fatalf("schedule_create 失败: %v", err)
	}
	for _, sc := range f.st.LoadSchedules() {
		if sc.Name == params.Name {
			return sc
		}
	}
	t.Fatalf("未找到新建定时任务: %s", params.Name)
	return protocol.BotSchedule{}
}

func findScheduleByName(t *testing.T, st store.Store, name string) protocol.BotSchedule {
	t.Helper()
	for _, sc := range st.LoadSchedules() {
		if sc.Name == name {
			return sc
		}
	}
	t.Fatalf("未找到定时任务: %s", name)
	return protocol.BotSchedule{}
}

func insertOpenScheduleDeliveries(t *testing.T, eng *Engine, sched protocol.BotSchedule, threadID string) (string, string) {
	t.Helper()
	pendingID := "dlv-pending-" + sched.ID
	sendingID := "dlv-sending-" + sched.ID
	pendingPayload := deliveryPayload{
		ThreadID: threadID, BotID: sched.BotID, ScheduleID: sched.ID, BatchID: "pending-batch", PauseVersion: 0,
		Message: "<lulubot schedule=\"" + sched.ID + "\">pending</lulubot>",
	}
	sendingPayload := deliveryPayload{
		ThreadID: threadID, BotID: sched.BotID, ScheduleID: sched.ID, BatchID: "sending-batch", PauseVersion: 0,
		Message: "<lulubot schedule=\"" + sched.ID + "\">sending</lulubot>",
	}
	eng.doSync(func() {
		if err := eng.commitLocked(func(s *txSession) error {
			if _, err := s.InsertDelivery(store.Delivery{
				ID: pendingID, ThreadID: threadID, Kind: deliveryKindSchedule, Priority: deliveryPriorityNormal,
				RefID: "pending-batch", DedupKey: pendingID, SendToken: "tok-" + pendingID,
				State: deliveryStatePending, Payload: marshalDeliveryPayload(pendingPayload),
			}); err != nil {
				return err
			}
			_, err := s.InsertDelivery(store.Delivery{
				ID: sendingID, ThreadID: threadID, Kind: deliveryKindSchedule, Priority: deliveryPriorityNormal,
				RefID: "sending-batch", DedupKey: sendingID, SendToken: "tok-" + sendingID,
				State: deliveryStateSending, Payload: marshalDeliveryPayload(sendingPayload),
			})
			return err
		}); err != nil {
			t.Errorf("写入未决定时任务投递失败: %v", err)
		}
	})
	return pendingID, sendingID
}

func notifyKindsAfter(t *testing.T, eng *Engine, after protocol.EventCursor) []string {
	t.Helper()
	var events [][]byte
	var ok bool
	eng.doSync(func() {
		events, ok = eng.eventLog.EventsAfter(after)
	})
	if !ok {
		t.Fatalf("读取事件日志失败")
	}
	var kinds []string
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil || env.Event != protocol.EventNotify {
			continue
		}
		var data protocol.NotifyEventData
		if json.Unmarshal(env.Data, &data) != nil {
			continue
		}
		kinds = append(kinds, data.Notification.Kind)
	}
	return kinds
}

func hasScheduleFailedNotify(kinds []string) bool {
	for _, kind := range kinds {
		if kind == protocol.NotifyKindScheduleFailed {
			return true
		}
	}
	return false
}

func waitDeliveriesTerminal(t *testing.T, eng *Engine, threadID string) {
	t.Helper()
	waitForCondition(t, 5*time.Second, func() bool {
		open, err := eng.store.ListOpenDeliveries(threadID)
		return err == nil && len(open) == 0
	}, "等待会话投递队列清空")
}

func assertProjectSchedulePaused(t *testing.T, eng *Engine, schedID, reasonWant, pendingID, sendingID string) {
	t.Helper()
	var got protocol.BotSchedule
	for _, sc := range eng.store.LoadSchedules() {
		if sc.ID == schedID {
			got = sc
		}
	}
	if got.ID == "" {
		t.Fatalf("定时任务不存在: %s", schedID)
	}
	if got.Enabled || got.NextFireAt != nil {
		t.Fatalf("定时任务应已暂停: %+v", got)
	}
	if reasonWant != "" {
		if got.LastStatus == nil || got.LastStatus.Message == nil || !strings.Contains(*got.LastStatus.Message, reasonWant) {
			t.Fatalf("暂停原因应包含「%s」，实际: %+v", reasonWant, got.LastStatus)
		}
	}
	if ver := eng.store.LoadSchedulePauseVersion(schedID); ver < 1 {
		t.Fatalf("暂停版本号应递增，实际 %d", ver)
	}
	for _, id := range []string{pendingID, sendingID} {
		d, ok, err := eng.store.GetDelivery(id)
		if err != nil || !ok {
			t.Fatalf("读取投递 %s 失败: ok=%v err=%v", id, ok, err)
		}
		if d.State != deliveryStateSuperseded {
			t.Fatalf("未决 schedule 投递 %s 应被作废 superseded，实际 %s", id, d.State)
		}
	}
}

func TestProjectSchedulePostFallsBackToOwnThreadAndNoPostNoTask(t *testing.T) {
	f := newProjectScheduleFixture(t)
	sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
		Name: "项目汇报", Prompt: "汇总项目进展", Bot: &f.worker.ID,
	})
	if sched.ProjectIDValue() != f.project.ID {
		t.Fatalf("项目定时任务应写入 projectId=%s，实际 %+v", f.project.ID, sched.ProjectID)
	}
	if sched.BotID != f.worker.ID || sched.SessionMode != protocol.ScheduleSessionIsolated {
		t.Fatalf("执行人与会话模式不符: %+v", sched)
	}
	th, _, ok := f.eng.findThreadLocked(sched.ThreadID)
	if !ok {
		t.Fatalf("未创建定时任务会话 %s", sched.ThreadID)
	}
	if ptrValue(th.ProjectID) != f.project.ID || th.IsSystemBackground() {
		t.Fatalf("项目定时会话应归属项目且不是后台会话: %+v", th)
	}

	if ptrValue(th.TargetDir) != ptrValue(f.project.Dir) {
		t.Fatalf("项目定时会话应固定项目目录: %+v", th)
	}

	// 无 post 的触发轮次不产生 task
	if err := f.eng.enqueueScheduleDelivery(schedule.DeliveryRequest{
		Schedule: sched, Bot: f.worker, ThreadID: sched.ThreadID, Message: "<lulubot schedule=\"" + sched.ID + "\">汇总项目进展</lulubot>",
	}); err != nil {
		t.Fatalf("模拟定时投递失败: %v", err)
	}
	waitDeliveriesTerminal(t, f.eng, sched.ThreadID)
	for _, tk := range f.st.LoadTasks() {
		if tk.ThreadID == sched.ThreadID {
			t.Fatalf("无 post 轮次不应产生 task: %+v", tk)
		}
	}

	// 不带 task_id 的 post 落回自身会话、可见、非后台、计入未读
	caller := installCallerForThread(t, f.eng, f.worker.ID, sched.ThreadID)
	cursor := eventCursor(t, f.eng)
	if _, err := f.backend.Post(context.Background(), caller, "", "项目巡检完成", "定时任务"); err != nil {
		t.Fatalf("主动 post 失败: %v", err)
	}
	postTask := lastProactiveTask(t, f.st, "项目巡检完成")
	if postTask.ThreadID != sched.ThreadID {
		t.Fatalf("项目定时 post 应落回自身会话 %s，实际 %s", sched.ThreadID, postTask.ThreadID)
	}
	th, _, _ = f.eng.findThreadLocked(sched.ThreadID)
	if th.IsSystemBackground() || ptrValue(th.ProjectID) != f.project.ID {
		t.Fatalf("项目定时会话应可见且非后台: %+v", th)
	}
	ids := notifyConversationIDs(t, f.eng, cursor)
	if len(ids) != 1 || ids[0] == nil || *ids[0] != sched.ThreadID {
		t.Fatalf("主动 post 通知应指向定时会话自身: %v", ids)
	}
	var readCursor time.Time
	var hasCursor bool
	f.eng.doSync(func() { readCursor, hasCursor = f.eng.readCursors[sched.ThreadID] })
	if !hasCursor {
		t.Fatalf("项目定时会话缺少已读游标")
	}
	events := CountableUnreadEvents(sched.ThreadID, f.st.LoadTasks(), f.st.LoadSurfaces())
	foundEvent := false
	for _, ev := range events {
		if ev.EntryID == "r-"+postTask.ID {
			foundEvent = true
			if !ev.Date.After(readCursor) {
				t.Fatalf("主动 post 时间 %v 应晚于已读游标 %v，计入未读", ev.Date, readCursor)
			}
		}
	}
	if !foundEvent {
		t.Fatalf("项目定时会话主动 post 应计入未读事件: %+v", events)
	}
}

func TestScheduleRotationClearsContextInPlace(t *testing.T) {
	for _, tc := range []struct {
		name   string
		isProj bool
	}{
		{"bot级", false},
		{"项目级", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newProjectScheduleFixture(t)
			var sched protocol.BotSchedule
			if tc.isProj {
				sched = createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
					Name: "轮换项目任务", Prompt: "轮换完整指令", Bot: &f.worker.ID, SessionRotateRuns: ptrInt(1),
				})
			} else {
				mainCaller := installTestThreadCaller(t, f.eng, f.lead.ID)
				sched = createProjectScheduleViaMCP(t, f, mainCaller, mcp.ScheduleCreateParams{
					Name: "轮换Bot任务", Prompt: "轮换完整指令", SessionRotateRuns: ptrInt(1),
				})
			}
			oldThreadID := sched.ThreadID
			oldExternal := "old-session-" + sched.ID
			f.eng.doSync(func() {
				_, _, err := f.eng.mutateThreadLocked(oldThreadID, func(cur *protocol.Thread) bool {
					cur.Generation = 1
					cur.Session = protocol.ThreadSession{Integration: "claude-code", ExternalID: oldExternal, State: protocol.ThreadSessionBound}
					cur.Run = &protocol.ThreadRun{Generation: 1, TerminalName: protocol.ThreadTerminalName(oldThreadID, 1), State: protocol.ThreadRunRunning}
					return true
				})
				if err != nil {
					t.Errorf("写入旧会话绑定失败: %v", err)
				}
			})
			if _, _, err := f.eng.scheduler.UpdateWithoutNotify(sched.ID, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
				cur.SessionRuns = 1
				return cur, nil
			}); err != nil {
				t.Fatalf("设置 SessionRuns 失败: %v", err)
			}
			if err := f.eng.scheduler.RunNow(context.Background(), sched.ID); err != nil {
				t.Fatalf("手动触发轮换失败: %v", err)
			}
			f.eng.scheduler.Wait()
			waitDeliveriesTerminal(t, f.eng, oldThreadID)

			th, _, ok := f.eng.findThreadLocked(oldThreadID)
			if !ok {
				t.Fatalf("轮换后定时会话不应消失")
			}
			if th.ID != oldThreadID || th.Status != protocol.ThreadStatusOpen || th.Kind != protocol.ThreadKindSchedule {
				t.Fatalf("轮换应保持会话 ID 不变且不关闭旧会话: %+v", th)
			}
			if th.Session.ExternalID == oldExternal {
				t.Fatalf("轮换后底层 Agent 会话应更换，实际仍为 %+v", th.Session)
			}
			// 不得新建第二个定时会话
			count := 0
			for _, item := range f.st.LoadThreads() {
				if item.Kind == protocol.ThreadKindSchedule && item.ScheduleID != nil && *item.ScheduleID == sched.ID {
					count++
					if item.ID != oldThreadID {
						t.Fatalf("轮换不应新建会话，出现 %s", item.ID)
					}
				}
			}
			if count != 1 {
				t.Fatalf("轮换后同类会话应仅 1 条，实际 %d", count)
			}
			got := findScheduleByName(t, f.st, sched.Name)
			if got.ThreadID != oldThreadID || got.SessionEpoch != 1 {
				t.Fatalf("轮换后应保留 ThreadID 并递增代次: %+v", got)
			}
			rows, err := b1DeliveriesForThread(f.st, oldThreadID)
			if err != nil {
				t.Fatalf("读取投递行失败: %v", err)
			}
			var hasStop bool
			var scheduleMessage string
			for _, row := range rows {
				switch row.Kind {
				case deliveryKindStop:
					hasStop = true
				case deliveryKindSchedule:
					p := unmarshalDeliveryPayload(row.Payload)
					if strings.Contains(p.Message, "轮换完整指令") {
						scheduleMessage = p.Message
					}
				}
			}
			if !hasStop {
				t.Fatalf("轮换应停止旧终端并入队 stop 投递")
			}
			if scheduleMessage == "" {
				t.Fatalf("轮换首轮应重发完整 prompt，实际投递行: %+v", rows)
			}
		})
	}
}

func ptrInt(v int) *int { return &v }

func TestProjectScheduleAutoPauseOnArchiveRemoveAndLeadHandoff(t *testing.T) {
	t.Run("归档暂停并预检提示", func(t *testing.T) {
		f := newProjectScheduleFixture(t)
		sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
			Name: "归档任务", Prompt: "执行", Bot: &f.worker.ID,
		})
		pendingID, sendingID := insertOpenScheduleDeliveries(t, f.eng, sched, sched.ThreadID)

		pre, err := f.eng.archiveProject(archiveProjectParams{ProjectID: f.project.ID})
		if err != nil {
			t.Fatalf("归档预检失败: %v", err)
		}
		if !pre.NeedsConfirm {
			t.Fatalf("归档预检应返回 NeedsConfirm")
		}
		foundBlocker := false
		for _, b := range pre.Blockers {
			if strings.Contains(b, "1 个启用中的项目定时任务将被暂停") {
				foundBlocker = true
			}
		}
		if !foundBlocker {
			t.Fatalf("归档预检应提示暂停项目定时任务: %+v", pre.Blockers)
		}
		res, err := f.eng.archiveProject(archiveProjectParams{ProjectID: f.project.ID, Confirm: true})
		if err != nil || !res.Archived {
			t.Fatalf("归档失败: res=%+v err=%v", res, err)
		}
		assertProjectSchedulePaused(t, f.eng, sched.ID, "项目已归档", pendingID, sendingID)

		if err := f.eng.toggleScheduleEnabled(sched); err == nil {
			t.Fatalf("归档项目定时任务不应允许启用")
		}
		if err := f.eng.runScheduleNow(sched); err == nil {
			t.Fatalf("归档项目定时任务不应允许立即执行")
		}
		cursor := eventCursor(t, f.eng)
		f.eng.scheduler.CheckDue(context.Background())
		if kinds := notifyKindsAfter(t, f.eng, cursor); hasScheduleFailedNotify(kinds) {
			t.Fatalf("后续 CheckDue 不应发失败告警: %+v", kinds)
		}
	})

	t.Run("移除成员暂停", func(t *testing.T) {
		f := newProjectScheduleFixture(t)
		sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
			Name: "移成员任务", Prompt: "执行", Bot: &f.worker.ID,
		})
		pendingID, sendingID := insertOpenScheduleDeliveries(t, f.eng, sched, sched.ThreadID)
		if _, err := f.eng.removeProjectMember(projectMemberParams{ProjectID: f.project.ID, BotID: f.worker.ID}); err != nil {
			t.Fatalf("移除成员失败: %v", err)
		}
		assertProjectSchedulePaused(t, f.eng, sched.ID, "成员已移出项目", pendingID, sendingID)
		cursor := eventCursor(t, f.eng)
		f.eng.scheduler.CheckDue(context.Background())
		if kinds := notifyKindsAfter(t, f.eng, cursor); hasScheduleFailedNotify(kinds) {
			t.Fatalf("后续 CheckDue 不应发失败告警: %+v", kinds)
		}
	})

	t.Run("换Lead旧Lead脱离成员暂停", func(t *testing.T) {
		f := newProjectScheduleFixture(t)
		sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
			Name: "换Lead任务", Prompt: "执行",
		})
		if sched.BotID != f.lead.ID {
			t.Fatalf("默认执行人应为调用方 Lead: %+v", sched)
		}
		pendingID, sendingID := insertOpenScheduleDeliveries(t, f.eng, sched, sched.ThreadID)
		newLeadID := f.member2.ID
		if _, err := f.eng.updateProject(updateProjectParams{ProjectID: f.project.ID, LeadBotID: &newLeadID}); err != nil {
			t.Fatalf("更换 Lead 失败: %v", err)
		}
		var updated protocol.Project
		var oldStillMember bool
		f.eng.doSync(func() {
			updated, _ = f.eng.findProjectLocked(f.project.ID)
			oldLead, exists := f.eng.findBotLocked(f.lead.ID)
			oldStillMember = exists && isBotProjectMember(updated, oldLead)
		})
		if updated.LeadBotID != f.member2.ID || oldStillMember {
			t.Fatalf("前置失败：旧 Lead 应脱离成员: lead=%s stillMember=%v", updated.LeadBotID, oldStillMember)
		}
		assertProjectSchedulePaused(t, f.eng, sched.ID, "已不再是项目成员", pendingID, sendingID)
		cursor := eventCursor(t, f.eng)
		f.eng.scheduler.CheckDue(context.Background())
		if kinds := notifyKindsAfter(t, f.eng, cursor); hasScheduleFailedNotify(kinds) {
			t.Fatalf("后续 CheckDue 不应发失败告警: %+v", kinds)
		}
	})

	t.Run("CheckDue前置条件兜底自动暂停不发告警", func(t *testing.T) {
		f := newProjectScheduleFixture(t)
		sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
			Name: "兜底任务", Prompt: "执行", Bot: &f.worker.ID,
		})
		// 绕过归档流程直接把项目置为归档且任务保持启用到期，模拟脏状态
		project, ok := f.eng.loadStoredProject(f.project.ID)
		if !ok {
			t.Fatalf("项目不存在")
		}
		now := protocol.NowTimestamp()
		project.Status, project.ArchivedAt = protocol.ProjectStatusArchived, &now
		if err := f.st.UpsertProject(project); err != nil {
			t.Fatalf("写入归档项目失败: %v", err)
		}
		f.eng.doSync(func() { f.eng.reloadProjectsLocked(true) })
		past := protocol.NewTimestamp(time.Now().Add(-time.Minute))
		if _, _, err := f.eng.scheduler.UpdateWithoutNotify(sched.ID, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
			cur.Enabled = true
			cur.NextFireAt = &past
			return cur, nil
		}); err != nil {
			t.Fatalf("准备到期任务失败: %v", err)
		}
		pendingID, _ := insertOpenScheduleDeliveries(t, f.eng, sched, sched.ThreadID)
		cursor := eventCursor(t, f.eng)
		f.eng.scheduler.CheckDue(context.Background())
		got := findScheduleByName(t, f.st, sched.Name)
		if got.Enabled || got.NextFireAt != nil {
			t.Fatalf("CheckDue 应自动暂停不合规任务: %+v", got)
		}
		if got.LastStatus == nil || got.LastStatus.Message == nil || !strings.Contains(*got.LastStatus.Message, "已归档") {
			t.Fatalf("LastStatus 应写明原因，实际: %+v", got.LastStatus)
		}
		if ver := f.st.LoadSchedulePauseVersion(sched.ID); ver < 1 {
			t.Fatalf("CheckDue 自动暂停应递增暂停版本，实际 %d", ver)
		}
		d, ok, err := f.st.GetDelivery(pendingID)
		if err != nil || !ok || d.State != deliveryStateSuperseded {
			t.Fatalf("CheckDue 自动暂停应作废待发投递: %+v ok=%v err=%v", d, ok, err)
		}
		if kinds := notifyKindsAfter(t, f.eng, cursor); hasScheduleFailedNotify(kinds) {
			t.Fatalf("CheckDue 兜底自动暂停不应发失败告警: %+v", kinds)
		}
	})
}

func TestProjectScheduleMCPScopePermissionsAndValidation(t *testing.T) {
	f := newProjectScheduleFixture(t)
	leadMain := installTestThreadCaller(t, f.eng, f.lead.ID)
	workerCaller := projectThreadCaller(t, f.eng, f.worker.ID, f.project.ID)
	memberCaller := projectThreadCaller(t, f.eng, f.member2.ID, f.project.ID)

	botSched := createProjectScheduleViaMCP(t, f, leadMain, mcp.ScheduleCreateParams{Name: "Bot级任务", Prompt: "执行"})
	if botSched.ProjectIDValue() != "" {
		t.Fatalf("Bot 主会话创建的应为 Bot 级任务: %+v", botSched)
	}
	workerSched := createProjectScheduleViaMCP(t, f, workerCaller, mcp.ScheduleCreateParams{Name: "成员自建", Prompt: "执行"})
	if workerSched.ProjectIDValue() != f.project.ID || workerSched.BotID != f.worker.ID {
		t.Fatalf("项目会话默认执行人应为调用方自己: %+v", workerSched)
	}
	delay := 600
	onceSched := createProjectScheduleViaMCP(t, f, workerCaller, mcp.ScheduleCreateParams{
		Name: "项目一次性", Prompt: "执行", DelaySeconds: &delay,
	})
	if onceSched.SessionMode != protocol.ScheduleSessionIsolated {
		t.Fatalf("项目定时任务即使一次性也应强制 isolated，实际 %s", onceSched.SessionMode)
	}
	assigned := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
		Name: "Lead指派", Prompt: "执行", Bot: &f.worker.Name,
	})
	if assigned.BotID != f.worker.ID || assigned.ProjectIDValue() != f.project.ID {
		t.Fatalf("Lead 应可指派本项目活跃成员: %+v", assigned)
	}
	leadOwned := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{Name: "Lead自建", Prompt: "执行"})
	if leadOwned.BotID != f.lead.ID {
		t.Fatalf("Lead 自建执行人应为 Lead: %+v", leadOwned)
	}

	// 创建校验
	if _, err := f.backend.ScheduleCreate(context.Background(), workerCaller, mcp.ScheduleCreateParams{
		Name: "越权指派", Prompt: "执行", Cron: ptrStr("0 9 * * *"), Bot: &f.member2.ID,
	}); err == nil || !strings.Contains(err.Error(), "项目 Lead") {
		t.Fatalf("普通成员指派他人应被拒绝: %v", err)
	}
	if _, err := f.backend.ScheduleCreate(context.Background(), f.leadCaller, mcp.ScheduleCreateParams{
		Name: "指派非成员", Prompt: "执行", Cron: ptrStr("0 9 * * *"), Bot: &f.outsider.ID,
	}); err == nil || !strings.Contains(err.Error(), "不是项目") {
		t.Fatalf("Lead 指派非成员应被拒绝: %v", err)
	}
	if _, err := f.backend.ScheduleCreate(context.Background(), workerCaller, mcp.ScheduleCreateParams{
		Name: "非法模式", Prompt: "执行", Cron: ptrStr("0 9 * * *"), SessionMode: ptrStr(protocol.ScheduleSessionMain),
	}); err == nil || !strings.Contains(err.Error(), "isolated") {
		t.Fatalf("项目定时任务应拒绝 main 模式: %v", err)
	}
	if _, err := f.backend.ScheduleCreate(context.Background(), workerCaller, mcp.ScheduleCreateParams{
		Name: "非法投递", Prompt: "执行", Cron: ptrStr("0 9 * * *"), DeliveryThreadID: botSched.ThreadID,
	}); err == nil || !strings.Contains(err.Error(), "投递会话") {
		t.Fatalf("项目定时任务创建应拒绝 delivery_thread: %v", err)
	}
	if _, err := f.backend.ScheduleUpdate(context.Background(), workerCaller, mcp.ScheduleUpdateParams{
		ID: workerSched.ID, DeliveryThreadID: ptrStr(botSched.ThreadID),
	}); err == nil || !strings.Contains(err.Error(), "投递会话") {
		t.Fatalf("项目定时任务更新应拒绝 delivery_thread: %v", err)
	}

	// 作用域隔离
	botList, err := f.backend.ScheduleList(context.Background(), leadMain, mcp.ScheduleListParams{IncludeDisabled: true})
	if err != nil {
		t.Fatalf("Bot 主会话 schedule_list 失败: %v", err)
	}
	if !strings.Contains(botList, botSched.ID) {
		t.Fatalf("Bot 主会话应看到 Bot 级任务: %s", botList)
	}
	for _, hidden := range []string{workerSched.ID, assigned.ID, leadOwned.ID} {
		if strings.Contains(botList, hidden) {
			t.Fatalf("Bot 主会话不应看到项目任务 %s: %s", hidden, botList)
		}
	}
	if _, err := f.backend.ScheduleList(context.Background(), leadMain, mcp.ScheduleListParams{ID: &workerSched.ID}); err == nil || !strings.Contains(err.Error(), "不属于当前 Bot") {
		t.Fatalf("Bot 主会话按 ID 查看项目任务应被拒绝: %v", err)
	}
	projectList, err := f.backend.ScheduleList(context.Background(), memberCaller, mcp.ScheduleListParams{IncludeDisabled: true})
	if err != nil {
		t.Fatalf("项目会话 schedule_list 失败: %v", err)
	}
	for _, want := range []string{workerSched.ID, onceSched.ID, assigned.ID, leadOwned.ID, f.worker.Name} {
		if !strings.Contains(projectList, want) {
			t.Fatalf("项目会话应看到全部项目任务及执行人 %q:\n%s", want, projectList)
		}
	}
	if strings.Contains(projectList, botSched.ID) {
		t.Fatalf("项目会话不应看到 Bot 级任务: %s", projectList)
	}
	if _, err := f.backend.ScheduleList(context.Background(), memberCaller, mcp.ScheduleListParams{ID: &botSched.ID}); err == nil || !strings.Contains(err.Error(), "不属于当前项目") {
		t.Fatalf("项目会话按 ID 查看 Bot 级任务应被拒绝: %v", err)
	}

	// 修改/删除权限
	if _, err := f.backend.ScheduleUpdate(context.Background(), memberCaller, mcp.ScheduleUpdateParams{ID: workerSched.ID, Name: ptrStr("越权改名")}); err == nil || !strings.Contains(err.Error(), "执行人本人或项目 Lead") {
		t.Fatalf("普通成员不应修改他人任务: %v", err)
	}
	if _, err := f.backend.ScheduleDelete(context.Background(), memberCaller, workerSched.ID); err == nil || !strings.Contains(err.Error(), "执行人本人或项目 Lead") {
		t.Fatalf("普通成员不应删除他人任务: %v", err)
	}
	if _, err := f.backend.ScheduleUpdate(context.Background(), workerCaller, mcp.ScheduleUpdateParams{ID: leadOwned.ID, Name: ptrStr("越权改名")}); err == nil || !strings.Contains(err.Error(), "执行人本人或项目 Lead") {
		t.Fatalf("普通成员不应修改 Lead 任务: %v", err)
	}
	if out, err := f.backend.ScheduleUpdate(context.Background(), f.leadCaller, mcp.ScheduleUpdateParams{ID: workerSched.ID, Name: ptrStr("Lead改名")}); err != nil || !strings.Contains(out, "Lead改名") {
		t.Fatalf("项目 Lead 应可修改成员任务: out=%s err=%v", out, err)
	}
	got := findScheduleByName(t, f.st, "Lead改名")
	if got.BotID != f.worker.ID || got.ProjectIDValue() != f.project.ID {
		t.Fatalf("更新不应修改执行人与项目: %+v", got)
	}
	if _, err := f.backend.ScheduleUpdate(context.Background(), workerCaller, mcp.ScheduleUpdateParams{ID: workerSched.ID, Prompt: ptrStr("新的执行指令")}); err != nil {
		t.Fatalf("执行人本人应可修改任务: %v", err)
	}
	if got := findScheduleByName(t, f.st, "Lead改名"); got.Prompt != "新的执行指令" {
		t.Fatalf("执行人修改 prompt 未生效: %+v", got)
	}
	extra := createProjectScheduleViaMCP(t, f, workerCaller, mcp.ScheduleCreateParams{Name: "待Lead删除", Prompt: "执行"})
	if _, err := f.backend.ScheduleDelete(context.Background(), f.leadCaller, extra.ID); err != nil {
		t.Fatalf("项目 Lead 应可删除成员任务: %v", err)
	}
	if _, err := f.backend.ScheduleDelete(context.Background(), workerCaller, leadOwned.ID); err == nil || !strings.Contains(err.Error(), "执行人本人或项目 Lead") {
		t.Fatalf("普通成员不应删除其他成员任务: %v", err)
	}

	// Bot 级任务禁止把项目定时会话设为 delivery_thread
	if _, err := f.backend.ScheduleUpdate(context.Background(), leadMain, mcp.ScheduleUpdateParams{
		ID: botSched.ID, DeliveryThreadID: ptrStr(leadOwned.ThreadID),
	}); err == nil || !strings.Contains(err.Error(), "定时任务会话") {
		t.Fatalf("Bot 级任务应拒绝项目定时会话作为 delivery_thread: %v", err)
	}
}

func TestProjectScheduleSessionToolsAllowBoardOnly(t *testing.T) {
	f := newProjectScheduleFixture(t)
	sched := createProjectScheduleViaMCP(t, f, f.leadCaller, mcp.ScheduleCreateParams{
		Name: "工具权限任务", Prompt: "巡检", Bot: &f.worker.ID,
	})
	caller := installCallerForThread(t, f.eng, f.worker.ID, sched.ThreadID)
	session := f.eng.handleMCPSession(f.worker.ID, nil, caller.TerminalName)
	if session == nil {
		t.Fatalf("构建项目定时会话 MCP 失败")
	}
	for _, want := range []string{`"board_post"`, `"board_snapshot"`} {
		if !strings.Contains(session.Tools, want) {
			t.Fatalf("项目定时会话应开放 %s: %s", want, session.Tools)
		}
	}
	for _, forbidden := range []string{`"bot_message_send"`, `"subagent_start"`, `"render"`, `"schedule_create"`, `"schedule_list"`, `"schedule_update"`, `"schedule_delete"`} {
		if strings.Contains(session.Tools, forbidden) {
			t.Fatalf("项目定时会话不应开放 %s: %s", forbidden, session.Tools)
		}
	}
	out, err := f.eng.handleMCPCall(context.Background(), f.worker.ID, caller.TerminalName, "board_post", `{"text":"定时巡检结果"}`)
	if err != nil || !strings.Contains(out, "已写入项目看板") {
		t.Fatalf("项目定时会话应可写项目看板: out=%q err=%v", out, err)
	}
	out, err = f.eng.handleMCPCall(context.Background(), f.worker.ID, caller.TerminalName, "board_snapshot", `{}`)
	if err != nil || !strings.Contains(out, f.project.Name) {
		t.Fatalf("项目定时会话应可读项目看板: out=%q err=%v", out, err)
	}
	for _, tc := range []struct {
		tool string
		args string
	}{
		{"bot_message_send", `{"bot":"x","message":"hi"}`},
		{"subagent_start", `{"cwd":"/tmp","task":"x"}`},
		{"render", `{"components":[]}`},
		{"schedule_create", `{"name":"x","prompt":"y","cron":"0 9 * * *"}`},
	} {
		if _, err := f.eng.handleMCPCall(context.Background(), f.worker.ID, caller.TerminalName, tc.tool, tc.args); err == nil {
			t.Fatalf("项目定时会话不应可调用 %s", tc.tool)
		}
	}

	// Bot 级定时会话仍不暴露项目看板工具
	mainCaller := installTestThreadCaller(t, f.eng, f.lead.ID)
	botSched := createProjectScheduleViaMCP(t, f, mainCaller, mcp.ScheduleCreateParams{Name: "Bot工具权限任务", Prompt: "巡检"})
	botCaller := installCallerForThread(t, f.eng, f.lead.ID, botSched.ThreadID)
	botSession := f.eng.handleMCPSession(f.lead.ID, nil, botCaller.TerminalName)
	if botSession == nil {
		t.Fatalf("构建 Bot 定时会话 MCP 失败")
	}
	if strings.Contains(botSession.Tools, `"board_post"`) || strings.Contains(botSession.Tools, `"board_snapshot"`) {
		t.Fatalf("Bot 级定时会话不应暴露项目看板工具: %s", botSession.Tools)
	}
}
