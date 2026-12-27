package engine_test

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

type adrDispatchSetup struct {
	h                *testHarness
	c                *unixRPCClient
	lead             protocol.Bot
	member           protocol.Bot
	project          protocol.Project
	leadThread       protocol.Thread
	leadTask         protocol.DispatchTask
	dispatchThreadID string
	dispatchTaskID   string
}

// adrSetupProjectDispatch 创建活跃项目并从 lead 项目话题向成员派出一条新派单话题。
func adrSetupProjectDispatch(t *testing.T) adrDispatchSetup {
	t.Helper()
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "派单成员")
	project := createProjectRPC(t, c, "派单项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	leadThread := createProjectThread(t, c, lead.ID, "lead 话题", &project.ID, nil)
	leadTask := startThreadTask(t, h, c, leadThread.ID, "开工派单")
	send := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "处理这件派单事项", "task_id": leadTask.ID,
	})
	if send.Error != nil {
		t.Fatalf("派单失败: %+v", send)
	}
	taskID, threadID := parseBotSendReply(t, send)
	waitUntil(t, 2*time.Second, "派单话题收到消息", func() bool {
		return len(threadMessages(h, h.runner, threadID)) >= 1
	})
	waitUntil(t, 2*time.Second, "派单任务进入运行中", func() bool {
		tk, ok := runningTaskOnThread(h, threadID)
		return ok && tk.ID == taskID
	})
	return adrDispatchSetup{
		h: h, c: c, lead: lead, member: member, project: project,
		leadThread: leadThread, leadTask: leadTask,
		dispatchThreadID: threadID, dispatchTaskID: taskID,
	}
}

func TestADRStep1DispatchedByBotID(t *testing.T) {
	setup := adrSetupProjectDispatch(t)
	th := loadThread(t, setup.h, setup.dispatchThreadID)
	if th.DispatchedByBotID == nil || *th.DispatchedByBotID != setup.lead.ID {
		t.Fatalf("派单话题应记录发起 Bot: %+v", th.DispatchedByBotID)
	}
	userThread := loadThread(t, setup.h, setup.leadThread.ID)
	if userThread.DispatchedByBotID != nil {
		t.Fatalf("用户话题不应有 dispatchedByBotId: %+v", userThread.DispatchedByBotID)
	}
	raw, err := json.Marshal(userThread)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "dispatchedByBotId") {
		t.Fatalf("用户话题 JSON 不应输出 dispatchedByBotId: %s", raw)
	}
	// 存量派单话题不回填
	now := protocol.NowTimestamp()
	legacy := protocol.Thread{
		ID: "legacy-dispatch-thread", BotID: setup.member.ID, ProjectID: &setup.project.ID, Title: "存量派单",
		Kind: protocol.ThreadKindDispatch, Status: protocol.ThreadStatusOpen, RunDir: "/tmp/legacy-dispatch",
		LaunchMode: protocol.ThreadLaunchModeHosted, Session: protocol.ThreadSession{State: protocol.ThreadSessionNone},
		CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
	}
	if err := setup.h.store.UpsertThread(legacy); err != nil {
		t.Fatal(err)
	}
	setup.c.call(protocol.MethodReload, nil)
	got := loadThread(t, setup.h, legacy.ID)
	if got.DispatchedByBotID != nil {
		t.Fatalf("存量派单话题不应被回填 dispatchedByBotId: %+v", got.DispatchedByBotID)
	}
}

func TestADRStep1ReplyCloseUserTaskNeverClosed(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "用户任务项目", nil, lead.ID)
	thread := createProjectThread(t, c, lead.ID, "用户话题", &project.ID, nil)
	task := startThreadTask(t, h, c, thread.ID, "用户发的任务")
	r := mcpCallInThread(t, h, c, lead.ID, thread.ID, "reply", map[string]any{
		"task_id": task.ID, "text": "已经完成", "close": true,
	})
	if r.Error != nil || r.Text == nil {
		t.Fatalf("reply 应照常成功: %+v", r)
	}
	if !strings.Contains(*r.Text, "已忽略 close") || !strings.Contains(*r.Text, "用户发起") {
		t.Fatalf("用户任务 close=true 应提示已忽略: %q", *r.Text)
	}
	if got := loadThread(t, h, thread.ID); !got.IsOpen() {
		t.Fatalf("用户发起的任务绝不能被 Bot 关闭: %+v", got)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	found := false
	for _, th := range snap.Snapshot.Snapshot.Threads {
		if th.ID == thread.ID {
			found = true
		}
	}
	if !found {
		t.Fatalf("未关闭的用户话题应仍在快照 threads 中")
	}
}

func TestADRStep1ReplyCloseSuccessAndConditions(t *testing.T) {
	t.Run("满足条件关闭派单话题", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		th := loadThread(t, setup.h, setup.dispatchThreadID)
		term := th.Run.TerminalName
		setup.h.runner.mu.Lock()
		setup.h.runner.liveStatus[term] = protocol.BotStateWorking
		setup.h.runner.mu.Unlock()
		r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", map[string]any{
			"task_id": setup.dispatchTaskID, "text": "已处理完成", "close": true,
		})
		if r.Error != nil || r.Text == nil || !strings.Contains(*r.Text, "已关闭本话题") {
			t.Fatalf("满足条件的 reply(close=true) 应关闭话题: %+v", r)
		}
		after := loadThread(t, setup.h, setup.dispatchThreadID)
		if after.IsOpen() {
			t.Fatalf("派单话题应已关闭: %+v", after)
		}
		if after.Run == nil || after.Run.TerminalName != term {
			t.Fatalf("关闭不应同步清除执行意图或停止终端: %+v", after.Run)
		}
		snap := setup.c.call(protocol.MethodSnapshot, nil)
		for _, item := range snap.Snapshot.Snapshot.Threads {
			if item.ID == setup.dispatchThreadID {
				t.Fatalf("已关闭话题应从快照 threads 中移除")
			}
		}
	})

	t.Run("话题上还有其他未完成任务时忽略关闭", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		tk := runningTaskOnThreadID(setup.h, setup.dispatchThreadID)
		extra := protocol.DispatchTask{
			ID: "extra-pending-task", BotID: setup.member.ID, BotName: setup.member.Name, Prompt: "还有一件待办",
			ThreadID: setup.dispatchThreadID, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if err := setup.h.store.UpsertTask(extra); err != nil {
			t.Fatal(err)
		}
		r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", map[string]any{
			"task_id": tk.ID, "text": "这件完成了", "close": true,
		})
		if r.Error != nil || r.Text == nil || !strings.Contains(*r.Text, "已忽略 close") || !strings.Contains(*r.Text, "未完成") {
			t.Fatalf("存在其他未完成任务应忽略 close: %+v", r)
		}
		if got := loadThread(t, setup.h, setup.dispatchThreadID); !got.IsOpen() {
			t.Fatalf("条件不满足时话题应保持开放: %+v", got)
		}
	})
}

// runningTaskOnThreadID 返回指定话题上当前运行中的任务。
func runningTaskOnThreadID(h *testHarness, threadID string) protocol.DispatchTask {
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning {
			return tk
		}
	}
	return protocol.DispatchTask{}
}

func TestADRStep1ReplyCloseDoesNotInterruptTurnAndReclaimsAfterIdle(t *testing.T) {
	setup := adrSetupProjectDispatch(t)
	th := loadThread(t, setup.h, setup.dispatchThreadID)
	term := th.Run.TerminalName
	setup.h.runner.mu.Lock()
	setup.h.runner.liveStatus[term] = protocol.BotStateWorking
	setup.h.runner.mu.Unlock()

	r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", map[string]any{
		"task_id": setup.dispatchTaskID, "text": "已处理完成", "close": true,
	})
	if r.Error != nil || r.Text == nil || !strings.Contains(*r.Text, "已关闭本话题") {
		t.Fatalf("reply(close=true) 失败: %+v", r)
	}
	// 关闭后当前轮仍在运行，不得被杀
	setup.h.runner.mu.Lock()
	killedNow := strings.Contains(strings.Join(setup.h.runner.killedTerms, ","), term)
	liveNow := setup.h.runner.liveTerms[term]
	setup.h.runner.mu.Unlock()
	if killedNow || !liveNow {
		t.Fatalf("关闭不应打断当前轮: killed=%v live=%v", killedNow, liveNow)
	}
	// 当前轮仍 working 时刷新状态也不应回收
	_ = setup.c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(50 * time.Millisecond)
	setup.h.runner.mu.Lock()
	killedWorking := strings.Contains(strings.Join(setup.h.runner.killedTerms, ","), term)
	liveWorking := setup.h.runner.liveTerms[term]
	setup.h.runner.mu.Unlock()
	if killedWorking || !liveWorking {
		t.Fatalf("本轮未结束时不得回收终端: killed=%v live=%v", killedWorking, liveWorking)
	}
	// 本轮结束（进入 idle）后终端被安全回收
	setup.h.runner.mu.Lock()
	setup.h.runner.liveStatus[term] = protocol.BotStateIdle
	setup.h.runner.mu.Unlock()
	_ = setup.c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "关闭话题本轮结束后终端被回收", func() bool {
		cur := loadThread(t, setup.h, setup.dispatchThreadID)
		setup.h.runner.mu.Lock()
		defer setup.h.runner.mu.Unlock()
		return cur.Run == nil && !setup.h.runner.liveTerms[term] &&
			strings.Contains(strings.Join(setup.h.runner.killedTerms, ","), term)
	})
}

func TestADRStep1ReclaimProjectDispatchStopsTerminalOnly(t *testing.T) {
	root, err := os.MkdirTemp("", "adr-reclaim-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	// 开启定时循环并使用短回收时限，验证真实回收循环
	h, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), false, 50*time.Millisecond)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "回收成员")
	project := createProjectRPC(t, c, "回收项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)

	// 项目派单话题
	leadProjectThread := createProjectThread(t, c, lead.ID, "lead 项目话题", &project.ID, nil)
	leadProjectTask := startThreadTask(t, h, c, leadProjectThread.ID, "项目开工")
	sendProject := mcpCallInThread(t, h, c, lead.ID, leadProjectThread.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "项目派单", "task_id": leadProjectTask.ID,
	})
	if sendProject.Error != nil {
		t.Fatalf("项目派单失败: %+v", sendProject)
	}
	projectTaskID, projectDispatchThreadID := parseBotSendReply(t, sendProject)
	waitUntil(t, 2*time.Second, "项目派单话题收到消息", func() bool {
		return len(threadMessages(h, h.runner, projectDispatchThreadID)) >= 1
	})

	// 非项目派单话题（系统后台）
	leadPrivateTask := startThreadTask(t, h, c, lead.ID, "私聊开工")
	sendPrivate := mcpCallInThread(t, h, c, lead.ID, lead.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "非项目派单", "task_id": leadPrivateTask.ID,
	})
	if sendPrivate.Error != nil {
		t.Fatalf("非项目派单失败: %+v", sendPrivate)
	}
	privateTaskID, privateDispatchThreadID := parseBotSendReply(t, sendPrivate)
	waitUntil(t, 2*time.Second, "非项目派单话题收到消息", func() bool {
		return len(threadMessages(h, h.runner, privateDispatchThreadID)) >= 1
	})

	projectTerm := loadThread(t, h, projectDispatchThreadID).Run.TerminalName
	privateTerm := loadThread(t, h, privateDispatchThreadID).Run.TerminalName
	// 先在 working 状态下完成派单任务（不关闭话题）
	h.runner.mu.Lock()
	h.runner.liveStatus[projectTerm] = protocol.BotStateWorking
	h.runner.liveStatus[privateTerm] = protocol.BotStateWorking
	h.runner.mu.Unlock()
	if r := mcpCallInThread(t, h, c, member.ID, projectDispatchThreadID, "reply", map[string]any{"task_id": projectTaskID, "text": "项目完成"}); r.Error != nil {
		t.Fatalf("项目派单 reply 失败: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, member.ID, privateDispatchThreadID, "reply", map[string]any{"task_id": privateTaskID, "text": "私聊完成"}); r.Error != nil {
		t.Fatalf("非项目派单 reply 失败: %+v", r)
	}
	// 模拟两个派单话题均已空闲超过回收时限
	oldSince := time.Now().Add(-2 * time.Hour).UnixMilli()
	h.runner.mu.Lock()
	h.runner.liveStatus[projectTerm] = protocol.BotStateIdle
	h.runner.liveStatus[privateTerm] = protocol.BotStateIdle
	h.runner.statusSinceMS[projectTerm] = oldSince
	h.runner.statusSinceMS[privateTerm] = oldSince
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 3*time.Second, "空闲回收停止两个派单话题的终端", func() bool {
		p := loadThread(t, h, projectDispatchThreadID)
		q := loadThread(t, h, privateDispatchThreadID)
		h.runner.mu.Lock()
		defer h.runner.mu.Unlock()
		return p.Run == nil && q.Run == nil && !h.runner.liveTerms[projectTerm] && !h.runner.liveTerms[privateTerm]
	})
	waitUntil(t, 2*time.Second, "非项目派单话题被自动关闭", func() bool {
		return !loadThread(t, h, privateDispatchThreadID).IsOpen()
	})
	if got := loadThread(t, h, projectDispatchThreadID); !got.IsOpen() {
		t.Fatalf("项目派单话题空闲回收只停终端，必须保持 open: %+v", got)
	}
}

func TestADRStep1ReopenThread(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "重开项目", nil, lead.ID)
	thread := createProjectThread(t, c, lead.ID, "可重开话题", &project.ID, nil)
	if r := c.call(protocol.MethodCloseThread, map[string]any{"threadId": thread.ID}); r.Error != nil {
		t.Fatalf("关闭话题失败: %+v", r)
	}
	reopened := c.call(protocol.MethodReopenThread, map[string]any{"threadId": thread.ID})
	if reopened.Error != nil || reopened.Kind != protocol.ReplyKindThread || reopened.Thread == nil || !reopened.Thread.IsOpen() {
		t.Fatalf("reopenThread 失败: %+v", reopened)
	}
	// 幂等
	again := c.call(protocol.MethodReopenThread, map[string]any{"threadId": thread.ID})
	if again.Error != nil || again.Thread == nil || !again.Thread.IsOpen() || again.Thread.ID != thread.ID {
		t.Fatalf("对已开放话题 reopenThread 应幂等: %+v", again)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	found := false
	for _, item := range snap.Snapshot.Snapshot.Threads {
		if item.ID == thread.ID && item.IsOpen() {
			found = true
		}
	}
	if !found {
		t.Fatalf("重新打开的话题应回到快照 threads")
	}
	// 默认话题被拒绝
	if r := c.call(protocol.MethodReopenThread, map[string]any{"threadId": lead.ID}); r.Error == nil {
		t.Fatalf("默认话题 reopenThread 应被拒绝: %+v", r)
	}
	// 归档项目话题被拒绝
	archivedProject := createProjectRPC(t, c, "归档重开项目", nil, lead.ID)
	archivedThread := createProjectThread(t, c, lead.ID, "归档前话题", &archivedProject.ID, nil)
	if r := c.call(protocol.MethodCloseThread, map[string]any{"threadId": archivedThread.ID}); r.Error != nil {
		t.Fatalf("关闭归档项目话题失败: %+v", r)
	}
	if r := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": archivedProject.ID, "confirm": true}); r.Error != nil || r.Project == nil || !r.Project.Archived {
		t.Fatalf("归档项目失败: %+v", r)
	}
	if r := c.call(protocol.MethodReopenThread, map[string]any{"threadId": archivedThread.ID}); r.Error == nil || !strings.Contains(r.Error.Message, "归档") {
		t.Fatalf("归档项目话题 reopenThread 应被拒绝: %+v", r)
	}
}

func adrClosedThread(id, botID, projectID string, kind string, status string, updatedAt time.Time) protocol.Thread {
	pid := projectID
	return protocol.Thread{
		ID: id, BotID: botID, ProjectID: &pid, Title: id, Kind: kind, Status: status,
		RunDir: "/tmp/" + id, LaunchMode: protocol.ThreadLaunchModeHosted,
		Session:   protocol.ThreadSession{State: protocol.ThreadSessionNone},
		CreatedAt: protocol.NewTimestamp(updatedAt), UpdatedAt: protocol.NewTimestamp(updatedAt),
		LastActiveAt: protocol.NewTimestamp(updatedAt),
	}
}

func TestADRStep1ListClosedThreadsPaginationAndSort(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "关闭列表项目", nil, lead.ID)
	archivedProject := createProjectRPC(t, c, "关闭列表归档项目", nil, lead.ID)
	if r := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": archivedProject.ID, "confirm": true}); r.Error != nil {
		t.Fatalf("归档项目失败: %+v", r)
	}

	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	threads := h.store.LoadThreads()
	expected := []string{"th-tie-a", "th-tie-b"}
	tieAt := base.Add(1000 * time.Minute)
	threads = append(threads,
		adrClosedThread("th-tie-b", lead.ID, project.ID, protocol.ThreadKindUser, protocol.ThreadStatusClosed, tieAt),
		adrClosedThread("th-tie-a", lead.ID, project.ID, protocol.ThreadKindUser, protocol.ThreadStatusClosed, tieAt),
	)
	for i := 0; i < 105; i++ {
		id := fmt.Sprintf("th-c-%03d", i)
		updated := base.Add(time.Duration(i) * time.Minute)
		threads = append(threads, adrClosedThread(id, lead.ID, project.ID, protocol.ThreadKindUser, protocol.ThreadStatusClosed, updated))
	}
	// 按 updatedAt 倒序期望顺序（并列按 id 升序）
	expected = []string{"th-tie-a", "th-tie-b"}
	for i := 104; i >= 0; i-- {
		expected = append(expected, fmt.Sprintf("th-c-%03d", i))
	}
	// 系统后台话题与开放话题必须被排除
	threads = append(threads,
		adrClosedThread("thread-sched-closed", lead.ID, project.ID, protocol.ThreadKindSchedule, protocol.ThreadStatusClosed, base.Add(2000*time.Minute)),
		adrClosedThread("th-open-excluded", lead.ID, project.ID, protocol.ThreadKindUser, protocol.ThreadStatusOpen, base.Add(1500*time.Minute)),
		adrClosedThread("th-other-project", lead.ID, archivedProject.ID, protocol.ThreadKindUser, protocol.ThreadStatusClosed, base.Add(1400*time.Minute)),
	)
	if err := h.store.SaveThreads(threads); err != nil {
		t.Fatalf("写入话题失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}

	first := c.call(protocol.MethodListClosedThreads, map[string]any{"projectId": project.ID})
	if first.Error != nil || first.Kind != protocol.ReplyKindClosedThreads || first.ClosedThreads == nil {
		t.Fatalf("listClosedThreads 失败: %+v", first)
	}
	if len(first.ClosedThreads.ClosedThreads) != 30 {
		t.Fatalf("limit 缺省应为 30，实际 %d", len(first.ClosedThreads.ClosedThreads))
	}
	if first.ClosedThreads.NextCursor == nil || *first.ClosedThreads.NextCursor != expected[29] {
		t.Fatalf("下一页游标应为第 30 条 ID: %+v want=%s", first.ClosedThreads.NextCursor, expected[29])
	}
	for i, th := range first.ClosedThreads.ClosedThreads {
		if th.ID != expected[i] {
			t.Fatalf("第 %d 条顺序不符: got=%s want=%s", i, th.ID, expected[i])
		}
	}
	// 上限 100
	capped := c.call(protocol.MethodListClosedThreads, map[string]any{"projectId": project.ID, "limit": 500})
	if capped.Error != nil || capped.ClosedThreads == nil || len(capped.ClosedThreads.ClosedThreads) != 100 || capped.ClosedThreads.NextCursor == nil {
		t.Fatalf("limit 上限应为 100: %+v", capped)
	}
	// cursor 翻页无重复无遗漏
	var collected []string
	cursor := ""
	guard := 0
	for {
		guard++
		if guard > 30 {
			t.Fatalf("分页出现死循环")
		}
		params := map[string]any{"projectId": project.ID, "limit": 13}
		if cursor != "" {
			params["cursor"] = cursor
		}
		page := c.call(protocol.MethodListClosedThreads, params)
		if page.Error != nil || page.ClosedThreads == nil {
			t.Fatalf("翻页失败: %+v", page)
		}
		for _, th := range page.ClosedThreads.ClosedThreads {
			collected = append(collected, th.ID)
		}
		if page.ClosedThreads.NextCursor == nil {
			break
		}
		cursor = *page.ClosedThreads.NextCursor
	}
	if len(collected) != len(expected) {
		t.Fatalf("翻页总数不符: got=%d want=%d", len(collected), len(expected))
	}
	seen := map[string]bool{}
	for i, id := range collected {
		if seen[id] {
			t.Fatalf("翻页出现重复: %s", id)
		}
		seen[id] = true
		if id != expected[i] {
			t.Fatalf("翻页第 %d 条不符: got=%s want=%s", i, id, expected[i])
		}
	}
	// 已归档项目可查
	archivedPage := c.call(protocol.MethodListClosedThreads, map[string]any{"projectId": archivedProject.ID})
	if archivedPage.Error != nil || archivedPage.ClosedThreads == nil || len(archivedPage.ClosedThreads.ClosedThreads) != 1 || archivedPage.ClosedThreads.ClosedThreads[0].ID != "th-other-project" {
		t.Fatalf("已归档项目已关闭话题应可查: %+v", archivedPage)
	}
}

func TestADRStep1BoardSnapshotDerivedFromThreads(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "OwnerA")
	memberB := createNamedBot(t, h, c, lead, "OwnerB")

	projectID := "prj-adr-snap"
	now := time.Now().UTC()
	project := protocol.Project{
		ID: projectID, Name: "快照项目", LeadBotID: lead.ID, MemberBotIDs: []string{memberA.ID, memberB.ID},
		Status: protocol.ProjectStatusActive, CreatedAt: protocol.NewTimestamp(now),
	}
	if err := h.store.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := h.store.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	// 历史 kind=card 条目（只读兼容，未读按 note 渲染，正文为空取 card.title）
	cardRaw, err := json.Marshal(map[string]any{
		"seq": 1, "ts": "2026-12-26T09:30:00Z", "kind": "card", "taskId": "",
		"fromBotId": memberB.ID, "fromName": "OwnerB", "targetBotId": memberA.ID, "text": "",
		"card": map[string]any{"id": "c-1", "rev": 1, "title": "历史卡片标题", "status": "todo", "ownerBotId": memberB.ID},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(h.store.BoardFilePath(projectID), append(cardRaw, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}

	leadID := lead.ID
	threads := h.store.LoadThreads()
	makeThread := func(id, botID, title, kind string, lastActive time.Time) protocol.Thread {
		gen := 1
		return protocol.Thread{
			ID: id, BotID: botID, ProjectID: &projectID, Title: title, Kind: kind, Status: protocol.ThreadStatusOpen,
			RunDir: "/tmp/" + id, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "claude-code",
			Session: protocol.ThreadSession{State: protocol.ThreadSessionNone}, Generation: gen,
			Run:       &protocol.ThreadRun{Generation: gen, TerminalName: protocol.ThreadTerminalName(id, gen), State: protocol.ThreadRunRunning, StartedAt: protocol.NewTimestamp(lastActive)},
			CreatedAt: protocol.NewTimestamp(lastActive), UpdatedAt: protocol.NewTimestamp(lastActive), LastActiveAt: protocol.NewTimestamp(lastActive),
		}
	}
	leadUser := makeThread("th-lead-user", lead.ID, "用户话题", protocol.ThreadKindUser, now.Add(-30*time.Minute))
	blocked := makeThread("th-blocked", memberB.ID, "等确认事项", protocol.ThreadKindUser, now.Add(-10*time.Minute))
	dispatch := makeThread("th-dispatch", memberB.ID, "派单事项", protocol.ThreadKindDispatch, now.Add(-5*time.Minute))
	dispatch.DispatchedByBotID = &leadID
	memberAThread := makeThread("th-member-a", memberA.ID, "成员A的事项", protocol.ThreadKindUser, now.Add(-20*time.Minute))
	threads = append(threads, leadUser, blocked, dispatch, memberAThread)
	for i := 0; i < 35; i++ {
		id := fmt.Sprintf("th-extra-%02d", i)
		threads = append(threads, makeThread(id, memberB.ID, id, protocol.ThreadKindUser, now.Add(-2*time.Hour-time.Duration(i)*time.Minute)))
	}
	if err := h.store.SaveThreads(threads); err != nil {
		t.Fatal(err)
	}

	longReply := strings.Repeat("甲", 80)
	leadTask := protocol.DispatchTask{
		ID: "task-lead-user", BotID: lead.ID, BotName: lead.Name, Prompt: "用户问题", ThreadID: leadUser.ID,
		CreatedAt: protocol.NewTimestamp(now.Add(-29 * time.Minute)), Status: protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		Reply: &protocol.TaskReply{Text: "用户话题回复不应泄露", CreatedAt: protocol.NewTimestamp(now.Add(-28 * time.Minute))},
	}
	dispatchTask := protocol.DispatchTask{
		ID: "task-dispatch", BotID: memberB.ID, BotName: memberB.Name, Prompt: "派单问题", ThreadID: dispatch.ID,
		CreatedAt: protocol.NewTimestamp(now.Add(-4 * time.Minute)), Status: protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		Reply: &protocol.TaskReply{Text: longReply, CreatedAt: protocol.NewTimestamp(now.Add(-3 * time.Minute))},
	}
	for _, tk := range []protocol.DispatchTask{leadTask, dispatchTask} {
		if err := h.store.UpsertTask(tk); err != nil {
			t.Fatal(err)
		}
	}
	// 设置四个主话题的真实终端状态
	oldSince := now.Add(-time.Hour).UnixMilli()
	h.runner.mu.Lock()
	for _, tc := range []struct {
		term  string
		state string
	}{
		{leadUser.Run.TerminalName, protocol.BotStateIdle},
		{blocked.Run.TerminalName, protocol.BotStateBlocked},
		{dispatch.Run.TerminalName, protocol.BotStateWorking},
		{memberAThread.Run.TerminalName, protocol.BotStateWorking},
	} {
		h.runner.liveTerms[tc.term] = true
		h.runner.liveStatus[tc.term] = tc.state
		h.runner.statusSinceMS[tc.term] = oldSince
	}
	h.runner.mu.Unlock()
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	leadSnapReply := mcpCallInThread(t, h, c, lead.ID, leadUser.ID, "board_snapshot", map[string]any{})
	if leadSnapReply.Error != nil || leadSnapReply.Text == nil {
		t.Fatalf("lead board_snapshot 失败: %+v", leadSnapReply)
	}
	leadSnap := *leadSnapReply.Text
	if !strings.Contains(leadSnap, "项目：快照项目（"+projectID+"）") || !strings.Contains(leadSnap, "开放话题（39）：") {
		t.Fatalf("快照头部不符:\n%s", leadSnap)
	}
	lines := strings.Split(leadSnap, "\n")
	topicLineCount := 0
	for _, line := range lines {
		if strings.HasPrefix(line, "- [") {
			topicLineCount++
		}
	}
	if topicLineCount != 30 || !strings.Contains(leadSnap, "另有 9 条") {
		t.Fatalf("最多展示 30 行并写另有 K 条: count=%d\n%s", topicLineCount, leadSnap)
	}
	findLine := func(sub string) (int, string) {
		for i, line := range lines {
			if strings.Contains(line, sub) {
				return i, line
			}
		}
		return -1, ""
	}
	iBlocked, lineBlocked := findLine("等确认事项")
	iDispatch, lineDispatch := findLine("派单事项")
	iMemberA, lineMemberA := findLine("成员A的事项")
	iLeadUser, lineLeadUser := findLine("用户话题")
	if iBlocked < 0 || iDispatch < 0 || iMemberA < 0 || iLeadUser < 0 {
		t.Fatalf("快照缺少预期话题行:\n%s", leadSnap)
	}
	if !(iBlocked < iDispatch && iDispatch < iMemberA && iMemberA < iLeadUser) {
		t.Fatalf("排序应为 等用户确认 > 工作中(lastActive 倒序) > 空闲: %d %d %d %d\n%s", iBlocked, iDispatch, iMemberA, iLeadUser, leadSnap)
	}
	if !strings.HasPrefix(lineBlocked, "- [等用户确认] 等确认事项｜OwnerB｜th-blocked｜") {
		t.Fatalf("等用户确认行格式不符: %q", lineBlocked)
	}
	if !strings.HasPrefix(lineDispatch, "- [工作中] 派单事项｜Lulu → OwnerB｜th-dispatch｜") {
		t.Fatalf("派单行格式不符: %q", lineDispatch)
	}
	if !strings.Contains(lineDispatch, "｜最近回复：") {
		t.Fatalf("派单话题行应带最近回复: %q", lineDispatch)
	}
	replySummary := lineDispatch[strings.Index(lineDispatch, "｜最近回复：")+len("｜最近回复："):]
	if len([]rune(replySummary)) > 60 || !strings.HasSuffix(replySummary, "…") {
		t.Fatalf("最近回复摘要应截断到 ≤60 字: %q", replySummary)
	}
	if !strings.HasPrefix(lineMemberA, "- [工作中] 成员A的事项｜OwnerA｜th-member-a｜") {
		t.Fatalf("用户话题行格式不符: %q", lineMemberA)
	}
	if strings.Contains(lineLeadUser, "最近回复：") || strings.Contains(lineLeadUser, "用户话题回复不应泄露") {
		t.Fatalf("Lead 看用户话题不应出现最近回复: %q", lineLeadUser)
	}
	if !strings.HasPrefix(lineLeadUser, "- [空闲] 用户话题｜Lulu｜th-lead-user｜") {
		t.Fatalf("用户话题行格式不符: %q", lineLeadUser)
	}
	if !strings.Contains(leadSnap, "#1 [note] OwnerB：历史卡片标题") {
		t.Fatalf("历史 card 条目应按 note 渲染并回退 card.title:\n%s", leadSnap)
	}
	// 已读推进后再次拉取不应重复展示未读
	leadSnap2 := mcpCallInThread(t, h, c, lead.ID, leadUser.ID, "board_snapshot", map[string]any{})
	if leadSnap2.Error != nil || leadSnap2.Text == nil || strings.Contains(*leadSnap2.Text, "历史卡片标题") {
		t.Fatalf("已读后再次拉取不应重复展示历史未读: %+v", leadSnap2)
	}

	memberSnapReply := mcpCallInThread(t, h, c, memberA.ID, memberAThread.ID, "board_snapshot", map[string]any{})
	if memberSnapReply.Error != nil || memberSnapReply.Text == nil {
		t.Fatalf("成员 board_snapshot 失败: %+v", memberSnapReply)
	}
	memberSnap := *memberSnapReply.Text
	if !strings.Contains(memberSnap, "开放话题（1）：") || !strings.Contains(memberSnap, "成员A的事项") {
		t.Fatalf("成员只应看到自己的开放话题:\n%s", memberSnap)
	}
	for _, hidden := range []string{"用户话题", "派单事项", "等确认事项"} {
		if strings.Contains(memberSnap, hidden) {
			t.Fatalf("成员快照不应泄露其他话题 %q:\n%s", hidden, memberSnap)
		}
	}
	if !strings.Contains(memberSnap, "#1 [note] OwnerB：历史卡片标题") {
		t.Fatalf("指派给成员的未读应可见:\n%s", memberSnap)
	}
}

func TestADRStep1ArchiveBlockersIgnoreHistoricalCards(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	projectID := "prj-adr-archive"
	now := time.Now().UTC()
	project := protocol.Project{
		ID: projectID, Name: "归档预检项目", LeadBotID: lead.ID, MemberBotIDs: []string{},
		Status: protocol.ProjectStatusActive, CreatedAt: protocol.NewTimestamp(now),
	}
	if err := h.store.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := h.store.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	// 历史卡片处于进行中，不应再成为归档阻塞项
	cardRaw, err := json.Marshal(map[string]any{
		"seq": 1, "ts": "2026-12-26T09:30:00Z", "kind": "card", "taskId": "",
		"fromBotId": lead.ID, "fromName": "Lulu", "text": "",
		"card": map[string]any{"id": "c-doing", "rev": 1, "title": "历史进行中卡片", "status": "doing", "ownerBotId": lead.ID},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(h.store.BoardFilePath(projectID), append(cardRaw, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}
	pre := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": projectID, "confirm": false})
	if pre.Error != nil || pre.Project == nil {
		t.Fatalf("归档预检失败: %+v", pre)
	}
	if len(pre.Project.Blockers) != 0 {
		t.Fatalf("历史卡片不应成为归档阻塞项: %+v", pre.Project.Blockers)
	}
	for _, blocker := range pre.Project.Blockers {
		if strings.Contains(blocker, "卡片") {
			t.Fatalf("归档阻塞项不应包含卡片字样: %q", blocker)
		}
	}
}
