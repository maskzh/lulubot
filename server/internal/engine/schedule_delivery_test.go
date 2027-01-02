package engine

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// installCallerForThread 为指定话题写入运行中执行意图，返回与之匹配的 MCP 调用方。
func installCallerForThread(t *testing.T, e *Engine, botID, threadID string) mcp.Caller {
	t.Helper()
	var (
		caller   mcp.Caller
		writeErr error
	)
	if !e.doSync(func() {
		bot, found := e.findBotLocked(botID)
		if !found {
			return
		}
		th, _, found := e.findThreadLocked(threadID)
		if !found {
			return
		}
		gen := th.Generation
		if gen <= 0 {
			gen = 1
		}
		name := protocol.ThreadTerminalName(th.ID, gen)
		_, _, writeErr = e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
			cur.Generation = gen
			cur.Run = &protocol.ThreadRun{Generation: gen, TerminalName: name, State: protocol.ThreadRunRunning}
			return true
		})
		caller = mcp.Caller{Bot: bot, ThreadID: th.ID, TerminalName: name, Generation: gen}
	}) {
		t.Fatalf("引擎正在停止")
	}
	if writeErr != nil {
		t.Fatalf("写入测试执行意图失败: %v", writeErr)
	}
	if caller.ThreadID == "" {
		t.Fatalf("安装测试调用方失败: thread=%s", threadID)
	}
	return caller
}

// lastProactiveTask 返回指定正文的最近一条主动推送任务。
func lastProactiveTask(t *testing.T, st interface {
	LoadTasks() []protocol.DispatchTask
}, text string) protocol.DispatchTask {
	t.Helper()
	var found *protocol.DispatchTask
	for _, tk := range st.LoadTasks() {
		if tk.Reply == nil || tk.Reply.Text != text {
			continue
		}
		cp := tk
		found = &cp
	}
	if found == nil {
		t.Fatalf("未找到主动推送任务: %s", text)
	}
	return *found
}

// eventCursor 在主循环内读取事件日志游标，避免与并发 Append 竞态。
func eventCursor(t *testing.T, e *Engine) protocol.EventCursor {
	t.Helper()
	var cursor protocol.EventCursor
	if !e.doSync(func() {
		cursor = e.eventLog.Cursor()
	}) {
		t.Fatalf("引擎正在停止")
	}
	return cursor
}

// notifyConversationIDs 读取游标之后的 proactivePost 通知会话 ID（nil 表示默认话题）。
func notifyConversationIDs(t *testing.T, e *Engine, after protocol.EventCursor) []*string {
	t.Helper()
	var (
		events [][]byte
		ok     bool
	)
	if !e.doSync(func() {
		events, ok = e.eventLog.EventsAfter(after)
	}) {
		t.Fatalf("引擎正在停止")
	}
	if !ok {
		t.Fatalf("读取事件日志失败")
	}
	var out []*string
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
		if data.Notification.Kind == protocol.NotifyKindProactivePost {
			out = append(out, data.ConversationID)
		}
	}
	return out
}

func closedThread(t *testing.T, e *Engine, threadID string) {
	t.Helper()
	var writeErr error
	if !e.doSync(func() {
		_, _, writeErr = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			cur.Status = protocol.ThreadStatusClosed
			return true
		})
	}) {
		t.Fatalf("引擎正在停止")
	}
	if writeErr != nil {
		t.Fatalf("关闭话题失败: %v", writeErr)
	}
}

func TestSchedulePostDeliveryRoutingAndFallback(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}

	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	dir := t.TempDir()
	project, err := eng.createProject(createProjectParams{Name: "演示项目", Dir: &dir, LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	projectThread, err := eng.createThread(lead.ID, "项目话题", nil, &project.Project.ID)
	if err != nil {
		t.Fatalf("创建项目话题失败: %v", err)
	}

	createSchedule := func(name, delivery string) protocol.BotSchedule {
		t.Helper()
		params := mcp.ScheduleCreateParams{
			Name:             name,
			Prompt:           "执行",
			SessionMode:      ptrStr(protocol.ScheduleSessionIsolated),
			DeliveryThreadID: delivery,
		}
		cron := "0 9 * * *"
		params.Cron = &cron
		if _, err := backend.ScheduleCreate(context.Background(), caller, params); err != nil {
			t.Fatalf("schedule_create 失败: %v", err)
		}
		scheds := eng.store.LoadSchedules()
		return scheds[len(scheds)-1]
	}

	// 1. 未指定 delivery_thread：定时任务主动 post 落到 Bot 默认话题且通知 convID 为空
	schedDefault := createSchedule("默认投递", "")
	callerDefault := installCallerForThread(t, eng, lead.ID, schedDefault.ThreadID)
	if _, err := backend.Post(context.Background(), callerDefault, "", "默认消息", "定时任务"); err != nil {
		t.Fatalf("默认投递 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "默认消息"); got.ThreadID != lead.ID {
		t.Fatalf("默认投递应落到 Bot 默认话题 %s，实际 %s", lead.ID, got.ThreadID)
	}

	// 2. 指定用户话题：精准投递并带 convID
	schedUser := createSchedule("用户话题投递", userThread.ID)
	cursor := eventCursor(t, eng)
	callerUser := installCallerForThread(t, eng, lead.ID, schedUser.ThreadID)
	if _, err := backend.Post(context.Background(), callerUser, "", "用户话题消息", "定时任务"); err != nil {
		t.Fatalf("用户话题 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "用户话题消息"); got.ThreadID != userThread.ID {
		t.Fatalf("应投递到用户话题 %s，实际 %s", userThread.ID, got.ThreadID)
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 1 || ids[0] == nil || *ids[0] != userThread.ID {
		t.Fatalf("通知 convID 不符: %v", ids)
	}

	// 3. 指定活跃项目话题：精准投递并带 convID
	schedProject := createSchedule("项目话题投递", projectThread.ID)
	cursor = eventCursor(t, eng)
	callerProject := installCallerForThread(t, eng, lead.ID, schedProject.ThreadID)
	if _, err := backend.Post(context.Background(), callerProject, "", "项目话题消息", "定时任务"); err != nil {
		t.Fatalf("项目话题 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "项目话题消息"); got.ThreadID != projectThread.ID {
		t.Fatalf("应投递到项目话题 %s，实际 %s", projectThread.ID, got.ThreadID)
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 1 || ids[0] == nil || *ids[0] != projectThread.ID {
		t.Fatalf("通知 convID 不符: %v", ids)
	}

	// 4. 目标话题关闭后优雅回退到 Bot 默认话题
	closedThread(t, eng, userThread.ID)
	cursor = eventCursor(t, eng)
	if _, err := backend.Post(context.Background(), callerUser, "", "关闭回退消息", "定时任务"); err != nil {
		t.Fatalf("关闭回退 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "关闭回退消息"); got.ThreadID != lead.ID {
		t.Fatalf("目标关闭应回退到默认话题 %s，实际 %s", lead.ID, got.ThreadID)
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 1 || ids[0] != nil {
		t.Fatalf("回退默认话题通知 convID 应为 nil: %v", ids)
	}

	// 5. 目标项目归档后优雅回退到 Bot 默认话题
	if _, err := eng.archiveProject(archiveProjectParams{ProjectID: project.Project.ID, Confirm: true}); err != nil {
		t.Fatalf("归档项目失败: %v", err)
	}
	cursor = eventCursor(t, eng)
	if _, err := backend.Post(context.Background(), callerProject, "", "归档回退消息", "定时任务"); err != nil {
		t.Fatalf("归档回退 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "归档回退消息"); got.ThreadID != lead.ID {
		t.Fatalf("项目归档应回退到默认话题 %s，实际 %s", lead.ID, got.ThreadID)
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 1 || ids[0] != nil {
		t.Fatalf("回退默认话题通知 convID 应为 nil: %v", ids)
	}

	// 6. 非项目 dispatch 后台话题同样回退到 Bot 默认话题
	dispatchThread, err := eng.createThread(lead.ID, "系统派单", nil, nil)
	if err != nil {
		t.Fatalf("创建派单话题失败: %v", err)
	}
	eng.doSync(func() {
		_, _, _ = eng.mutateThreadLocked(dispatchThread.ID, func(cur *protocol.Thread) bool {
			cur.Kind = protocol.ThreadKindDispatch
			return true
		})
	})
	callerDispatch := installCallerForThread(t, eng, lead.ID, dispatchThread.ID)
	if _, err := backend.Post(context.Background(), callerDispatch, "", "派单回退消息", "派单"); err != nil {
		t.Fatalf("派单 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "派单回退消息"); got.ThreadID != lead.ID {
		t.Fatalf("非项目 dispatch 应回退到默认话题 %s，实际 %s", lead.ID, got.ThreadID)
	}
}

func TestScheduleDeliveryThreadValidationAndClear(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	other, err := eng.createBotForUI(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建其他 Bot 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}

	userThread, err := eng.createThread(lead.ID, "可用话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	otherThread, err := eng.createThread(other.ID, "他 Bot 话题", nil, nil)
	if err != nil {
		t.Fatalf("创建其他 Bot 话题失败: %v", err)
	}
	closedID := ""
	if _, err := eng.createThread(lead.ID, "将被关闭", nil, nil); err != nil {
		t.Fatalf("创建关闭话题失败: %v", err)
	}
	for _, th := range eng.store.LoadThreads() {
		if th.BotID == lead.ID && th.Title == "将被关闭" {
			closedID = th.ID
		}
	}
	closedThread(t, eng, closedID)
	dir := t.TempDir()
	project, err := eng.createProject(createProjectParams{Name: "将归档项目", Dir: &dir, LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	projectThread, err := eng.createThread(lead.ID, "归档项目话题", nil, &project.Project.ID)
	if err != nil {
		t.Fatalf("创建项目话题失败: %v", err)
	}
	if _, err := eng.archiveProject(archiveProjectParams{ProjectID: project.Project.ID, Confirm: true}); err != nil {
		t.Fatalf("归档项目失败: %v", err)
	}

	cron := "0 9 * * *"
	createWith := func(delivery string) error {
		_, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
			Name: "校验任务", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionIsolated),
			DeliveryThreadID: delivery,
		})
		return err
	}
	if err := createWith(userThread.ID); err != nil {
		t.Fatalf("合法用户话题应允许: %v", err)
	}
	scheds := eng.store.LoadSchedules()
	if len(scheds) != 1 || scheds[0].DeliveryThreadID != userThread.ID {
		t.Fatalf("应写入 deliveryThreadId: %+v", scheds)
	}
	sched := scheds[0]
	out, err := backend.ScheduleList(context.Background(), caller, mcp.ScheduleListParams{IncludeDisabled: true})
	if err != nil || !strings.Contains(out, "投递到 "+userThread.ID) {
		t.Fatalf("schedule_list 应展示投递目标: err=%v out=%s", err, out)
	}

	for _, tc := range []struct {
		name   string
		target string
		want   string
	}{
		{"系统后台会话", sched.ThreadID, "系统后台会话"},
		{"他 Bot 话题", otherThread.ID, "不属于当前 Bot"},
		{"已关闭话题", closedID, "已关闭"},
		{"已归档项目话题", projectThread.ID, "已归档"},
		{"不存在话题", "thread-missing", "不存在"},
	} {
		if err := createWith(tc.target); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Fatalf("%s 应被拒绝并提示「%s」，实际 err=%v", tc.name, tc.want, err)
		}
	}

	// update 同样校验，且传空字符串清除并恢复默认
	if _, err := backend.ScheduleUpdate(context.Background(), caller, mcp.ScheduleUpdateParams{
		ID: sched.ID, DeliveryThreadID: ptrStr(closedID),
	}); err == nil || !strings.Contains(err.Error(), "已关闭") {
		t.Fatalf("schedule_update 应拒绝已关闭话题: %v", err)
	}
	if _, err := backend.ScheduleUpdate(context.Background(), caller, mcp.ScheduleUpdateParams{
		ID: sched.ID, DeliveryThreadID: ptrStr(""),
	}); err != nil {
		t.Fatalf("schedule_update 清空失败: %v", err)
	}
	if got := eng.store.LoadSchedules()[0]; got.DeliveryThreadID != "" {
		t.Fatalf("清空后 deliveryThreadId 应为空: %+v", got)
	}
	out, _ = backend.ScheduleList(context.Background(), caller, mcp.ScheduleListParams{ID: &sched.ID})
	if strings.Contains(out, "delivery_thread") {
		t.Fatalf("空投递目标不应展示: %s", out)
	}
}

func TestSearchExcludesSystemBackgroundThreads(t *testing.T) {
	eng, st := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	schedID := "sched-search"
	scheduleThreadID := protocol.ScheduleThreadIDPrefix + schedID
	dispatchThreadID := "thread-dispatch-private"
	var insertErr error
	eng.doSync(func() {
		for _, th := range []protocol.Thread{
			{ID: scheduleThreadID, BotID: lead.ID, Title: "定时任务", Kind: protocol.ThreadKindSchedule, ScheduleID: &schedID},
			{ID: dispatchThreadID, BotID: lead.ID, Title: "系统派单", Kind: protocol.ThreadKindDispatch},
		} {
			th.Status, th.LaunchMode = protocol.ThreadStatusOpen, protocol.ThreadLaunchModeHosted
			th.Session = protocol.ThreadSession{State: protocol.ThreadSessionNone}
			if err := eng.insertThreadLocked(&th); err != nil {
				insertErr = err
			}
		}
	})
	if insertErr != nil {
		t.Fatalf("写入测试话题失败: %v", insertErr)
	}
	base := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))
	for _, threadID := range []string{userThread.ID, scheduleThreadID, dispatchThreadID} {
		if err := st.UpsertTask(protocol.DispatchTask{
			ID:        "task-search-" + threadID,
			BotID:     lead.ID,
			BotName:   lead.Name,
			ThreadID:  threadID,
			Prompt:    "共享关键词",
			CreatedAt: base,
			Status:    protocol.TaskStatusCompleted,
			Reply:     &protocol.TaskReply{Text: "共享关键词", CreatedAt: base},
		}); err != nil {
			t.Fatalf("写入测试任务失败: %v", err)
		}
	}
	page := eng.handleSearchMessages(protocol.SearchMessagesParams{Query: "共享关键词"})
	if len(page.SearchMessages.Conversations) != 1 || page.SearchMessages.Conversations[0].ConversationID != userThread.ID {
		t.Fatalf("单聊搜索应仅命中用户话题，实际: %+v", page.SearchMessages.Conversations)
	}
	// 按具体话题检索仍可命中定时任务话题
	inThread := eng.handleSearchMessages(protocol.SearchMessagesParams{Query: "共享关键词", ThreadID: scheduleThreadID})
	if len(inThread.SearchMessages.Conversations) != 1 || inThread.SearchMessages.Conversations[0].ConversationID != scheduleThreadID {
		t.Fatalf("指定话题检索应命中定时任务话题: %+v", inThread.SearchMessages.Conversations)
	}
}

func TestScheduleMainModeRejectsDeliveryThread(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}
	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}

	// 1. once 默认 main：传 delivery_thread 被拒
	delay := 600
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "一次性", Prompt: "执行", DelaySeconds: &delay, DeliveryThreadID: userThread.ID,
	}); err == nil || !strings.Contains(err.Error(), "仅独立后台会话") {
		t.Fatalf("once 默认 main 应拒绝 delivery_thread，实际 err=%v", err)
	}
	// 2. 显式 main cron：传 delivery_thread 被拒
	cron := "0 9 * * *"
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "主会话", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionMain),
		DeliveryThreadID: userThread.ID,
	}); err == nil || !strings.Contains(err.Error(), "仅独立后台会话") {
		t.Fatalf("main 模式应拒绝 delivery_thread，实际 err=%v", err)
	}
	// 3. main 任务 update 设置 delivery_thread 被拒，清空保持允许
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "主会话", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionMain),
	}); err != nil {
		t.Fatalf("创建 main 任务失败: %v", err)
	}
	scheds := eng.store.LoadSchedules()
	sched := scheds[len(scheds)-1]
	if _, err := backend.ScheduleUpdate(context.Background(), caller, mcp.ScheduleUpdateParams{
		ID: sched.ID, DeliveryThreadID: ptrStr(userThread.ID),
	}); err == nil || !strings.Contains(err.Error(), "仅独立后台会话") {
		t.Fatalf("main 任务 update 应拒绝 delivery_thread，实际 err=%v", err)
	}
	if _, err := backend.ScheduleUpdate(context.Background(), caller, mcp.ScheduleUpdateParams{
		ID: sched.ID, DeliveryThreadID: ptrStr(""),
	}); err != nil {
		t.Fatalf("main 任务清空 delivery_thread 应允许: %v", err)
	}
}

func TestScheduleRotationPreservesClearedDeliveryThread(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}
	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	cron := "0 9 * * *"
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "轮换任务", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionIsolated),
		DeliveryThreadID: userThread.ID,
	}); err != nil {
		t.Fatalf("schedule_create 失败: %v", err)
	}
	sched := eng.store.LoadSchedules()[0]

	// 模拟清空投递目标已落盘但主循环尚未刷新镜像
	if _, _, err := eng.scheduler.UpdateWithoutNotify(sched.ID, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
		cur.DeliveryThreadID = ""
		return cur, nil
	}); err != nil {
		t.Fatalf("清空落盘失败: %v", err)
	}
	newThreadID := "thread-rotated"
	rotatedThread := userThread
	rotatedThread.ID = newThreadID
	rotatedThread.Title = newThreadID
	if err := eng.store.UpsertThread(rotatedThread); err != nil {
		t.Fatalf("创建轮换话题失败: %v", err)
	}
	var staleDelivery, mirrorDelivery string
	var rotateErr error
	if !eng.doSync(func() {
		for _, sc := range eng.schedules {
			if sc.ID == sched.ID {
				staleDelivery = sc.DeliveryThreadID
			}
		}
		rotateErr = eng.updateScheduleThreadID(sched.ID, newThreadID)
		for _, sc := range eng.schedules {
			if sc.ID == sched.ID {
				mirrorDelivery = sc.DeliveryThreadID
			}
		}
	}) {
		t.Fatalf("引擎正在停止")
	}
	if staleDelivery != userThread.ID {
		t.Fatalf("前置：镜像应仍为旧投递目标，实际 %q", staleDelivery)
	}
	if rotateErr != nil {
		t.Fatalf("轮换写回新话题失败: %v", rotateErr)
	}
	var got protocol.BotSchedule
	for _, sc := range eng.store.LoadSchedules() {
		if sc.ID == sched.ID {
			got = sc
		}
	}
	if got.ThreadID != newThreadID || got.DeliveryThreadID != "" {
		t.Fatalf("轮换写回应保留已清空的 deliveryThreadId，实际 %+v", got)
	}
	if mirrorDelivery != "" {
		t.Fatalf("轮换后镜像应刷新清空结果，实际 %q", mirrorDelivery)
	}
}

func TestProactivePostRejectsStaleSourceThread(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}
	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	cron := "0 9 * * *"
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "来源校验", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionIsolated),
		DeliveryThreadID: userThread.ID,
	}); err != nil {
		t.Fatalf("schedule_create 失败: %v", err)
	}
	sched := eng.store.LoadSchedules()[0]
	schedCaller := installCallerForThread(t, eng, lead.ID, sched.ThreadID)

	// 队列中先关闭来源话题并清掉 Run，再执行主动 post
	var mutateErr error
	if !eng.doSync(func() {
		_, _, mutateErr = eng.mutateThreadLocked(sched.ThreadID, func(cur *protocol.Thread) bool {
			cur.Status = protocol.ThreadStatusClosed
			cur.Run = nil
			return true
		})
	}) {
		t.Fatalf("引擎正在停止")
	}
	if mutateErr != nil {
		t.Fatalf("关闭来源话题失败: %v", mutateErr)
	}
	cursor := eventCursor(t, eng)
	if _, err := backend.Post(context.Background(), schedCaller, "", "失效来源消息", "定时任务"); err == nil {
		t.Fatalf("来源话题失效后主动 post 应被拒绝")
	}
	for _, tk := range eng.store.LoadTasks() {
		if tk.Reply != nil && tk.Reply.Text == "失效来源消息" {
			t.Fatalf("来源失效不应落盘任务: %+v", tk)
		}
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 0 {
		t.Fatalf("来源失效不应发通知: %v", ids)
	}
}

func TestScheduleClearThenProactivePostQueuedUsesDefaultTarget(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, eng, lead.ID)
	backend := &engineMCPBackend{eng: eng}
	userThread, err := eng.createThread(lead.ID, "用户话题", nil, nil)
	if err != nil {
		t.Fatalf("创建用户话题失败: %v", err)
	}
	cron := "0 9 * * *"
	if _, err := backend.ScheduleCreate(context.Background(), caller, mcp.ScheduleCreateParams{
		Name: "连续入队", Prompt: "执行", Cron: &cron, SessionMode: ptrStr(protocol.ScheduleSessionIsolated),
		DeliveryThreadID: userThread.ID,
	}); err != nil {
		t.Fatalf("schedule_create 失败: %v", err)
	}
	sched := eng.store.LoadSchedules()[0]
	schedCaller := installCallerForThread(t, eng, lead.ID, sched.ThreadID)
	cursor := eventCursor(t, eng)

	// 阻塞主循环后按顺序排入“清空投递目标”与“主动 post”，再放行
	started := make(chan struct{})
	release := make(chan struct{})
	if !eng.doAsync(func() {
		close(started)
		<-release
	}) {
		t.Fatalf("引擎正在停止")
	}
	<-started
	updateDone := make(chan error, 1)
	go func() {
		_, err := backend.ScheduleUpdate(context.Background(), caller, mcp.ScheduleUpdateParams{
			ID: sched.ID, DeliveryThreadID: ptrStr(""),
		})
		updateDone <- err
	}()
	waitCmdQueued(t, eng, 1)
	postDone := make(chan error, 1)
	go func() {
		_, err := backend.Post(context.Background(), schedCaller, "", "连续入队消息", "定时任务")
		postDone <- err
	}()
	waitCmdQueued(t, eng, 2)
	close(release)
	if err := <-updateDone; err != nil {
		t.Fatalf("schedule_update 清空失败: %v", err)
	}
	if err := <-postDone; err != nil {
		t.Fatalf("主动 post 失败: %v", err)
	}
	if got := lastProactiveTask(t, eng.store, "连续入队消息"); got.ThreadID != lead.ID {
		t.Fatalf("清空后主动 post 应落到 Bot 默认话题 %s，实际 %s", lead.ID, got.ThreadID)
	}
	if ids := notifyConversationIDs(t, eng, cursor); len(ids) != 1 || ids[0] != nil {
		t.Fatalf("默认话题通知 convID 应为 nil: %v", ids)
	}
}

// waitCmdQueued 等待引擎命令队列至少排队 want 条（主循环阻塞时用于固定入队顺序）。
func waitCmdQueued(t *testing.T, eng *Engine, want int) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for len(eng.cmdCh) < want {
		if time.Now().After(deadline) {
			t.Fatalf("等待命令队列达到 %d 条超时，当前 %d", want, len(eng.cmdCh))
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func ptrStr(v string) *string { return &v }
