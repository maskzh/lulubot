package engine

import (
	"context"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
)

// graceRaceRunner 可阻塞终端的 get 查询以模拟 reply 结单前已在途的刷新，并按需返回指定状态载荷。
type graceRaceRunner struct {
	mu         sync.Mutex
	turn       int
	statusJSON string
	fgName     string
	armed      bool
	entered    chan struct{}
	release    chan struct{}
}

func (r *graceRaceRunner) configure(turn int, statusJSON, fgName string) {
	r.mu.Lock()
	r.turn = turn
	r.statusJSON = statusJSON
	r.fgName = fgName
	r.mu.Unlock()
}

func (r *graceRaceRunner) arm(entered, release chan struct{}) {
	r.mu.Lock()
	r.armed = true
	r.entered = entered
	r.release = release
	r.mu.Unlock()
}

func (r *graceRaceRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "ls":
		return `{"terminals":[]}`, nil
	case "get":
		term := spec.Args[1]
		r.mu.Lock()
		armed, entered, release := r.armed, r.entered, r.release
		r.armed = false
		turn, statusJSON, fgName := r.turn, r.statusJSON, r.fgName
		r.mu.Unlock()
		if armed {
			close(entered)
			<-release
		}
		fg := ""
		if fgName != "" {
			fg = fmt.Sprintf(`,"foreground":{"name":%q}`, fgName)
		}
		return fmt.Sprintf(`{"name":%q,"state":"live","status":%s,"turn":%d%s}`, term, statusJSON, turn, fg), nil
	}
	return "", nil
}

func (r *graceRaceRunner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

// TestPostReplyGraceDropsInFlightRefresh 验证 reply 结单进入静默窗口时作废结单前在途的 refreshBotStates，
// 旧响应携带旧前台命令、旧回合或旧 idle 时均被序号丢弃，不撤窗也不翻回 working。
func TestPostReplyGraceDropsInFlightRefresh(t *testing.T) {
	cases := []struct {
		name      string
		oldStatus string
		oldTurn   int
		oldFgName string
	}{
		{name: "旧前台命令", oldStatus: `{"state":"working"}`, oldTurn: 1, oldFgName: "git"},
		{name: "旧回合", oldStatus: `{"state":"working"}`, oldTurn: 2},
		{name: "旧空闲", oldStatus: `{"state":"idle","msg":"old-idle"}`, oldTurn: 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			runner := &graceRaceRunner{}
			runner.configure(1, `{"state":"working"}`, "")
			eng, _ := newB1Engine(t, runner, nil)
			lead, err := eng.createLead(protocol.BuiltinAgents()[0])
			if err != nil {
				t.Fatalf("createLead 失败: %v", err)
			}
			eng.doSync(func() { eng.reloadLocked(true) })
			th := b1InstallRunningThread(t, eng, lead)
			term := th.Run.TerminalName
			task := b1RunningTask("task-grace-race", lead, th.ID)
			task.Status = protocol.TaskStatusCompleted
			task.AwaitTurnAfter = intPtr(1)
			stageAUpsertTask(t, eng, task)
			eng.doSync(func() {
				eng.threadStatuses[th.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateWorking, Turn: intPtr(1)}
			})

			entered := make(chan struct{})
			release := make(chan struct{})
			runner.configure(tc.oldTurn, tc.oldStatus, tc.oldFgName)
			runner.arm(entered, release)
			done := make(chan struct{})
			go func() {
				eng.refreshBotStates(context.Background(), term)
				close(done)
			}()
			select {
			case <-entered:
			case <-time.After(2 * time.Second):
				t.Fatalf("等待在途刷新进入 get 超时")
			}

			// 模拟 reply 结单进入静默窗口；结单后新派发的刷新尚未登记 reqSeq
			if !eng.doSync(func() { eng.startPostReplyGraceLocked(th.ID, task) }) {
				t.Fatalf("引擎已停止")
			}
			close(release)
			select {
			case <-done:
			case <-time.After(2 * time.Second):
				t.Fatalf("等待旧刷新返回超时")
			}

			var st protocol.BotRuntimeStatus
			var hasGrace bool
			eng.doSync(func() {
				st = eng.threadStatuses[th.ID]
				_, hasGrace = eng.turnState.postReplyGraces[th.ID]
			})
			if !hasGrace {
				t.Fatalf("结单前在途的旧刷新响应不应撤掉静默窗口")
			}
			if st.State != protocol.BotStateIdle {
				t.Fatalf("结单前在途的旧刷新响应不应翻回状态，期望 idle 实际 %s", st.State)
			}
			if st.Message != nil && *st.Message == "old-idle" {
				t.Fatalf("结单前在途的旧空闲响应应被序号丢弃，不应写入旧消息 %q", *st.Message)
			}

			// 窗口仍有效时，同回合 working 刷新继续暂隐为 idle
			runner.configure(1, `{"state":"working"}`, "")
			eng.refreshBotStates(context.Background(), term)
			eng.doSync(func() { st = eng.threadStatuses[th.ID] })
			if st.State != protocol.BotStateIdle {
				t.Fatalf("静默窗口内同回合 working 应继续暂隐为 idle，实际 %s", st.State)
			}
		})
	}
}

// TestBreakPostReplyGraceDropsInFlightIdleRefresh 验证新工具 Hook 主动撤窗恢复 working 时，
// 撤窗前已在途的旧 idle 刷新会被序号丢弃，不得把状态刷回 idle 或清掉刚写入的活动。
func TestBreakPostReplyGraceDropsInFlightIdleRefresh(t *testing.T) {
	runner := &graceRaceRunner{}
	runner.configure(1, `{"state":"working"}`, "")
	eng, _ := newB1Engine(t, runner, nil)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("createLead 失败: %v", err)
	}
	eng.doSync(func() { eng.reloadLocked(true) })
	th := b1InstallRunningThread(t, eng, lead)
	term := th.Run.TerminalName
	task := b1RunningTask("task-break-race", lead, th.ID)
	task.Status = protocol.TaskStatusCompleted
	task.AwaitTurnAfter = intPtr(1)
	stageAUpsertTask(t, eng, task)
	eng.doSync(func() {
		eng.threadStatuses[th.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateWorking, Turn: intPtr(1)}
		eng.startPostReplyGraceLocked(th.ID, task)
	})

	// 窗口内发起的刷新拿到旧 idle，阻塞在回写前
	entered := make(chan struct{})
	release := make(chan struct{})
	runner.configure(1, `{"state":"idle","msg":"stale-grace-idle"}`, "")
	runner.arm(entered, release)
	done := make(chan struct{})
	go func() {
		eng.refreshBotStates(context.Background(), term)
		close(done)
	}()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待在途刷新进入 get 超时")
	}

	// 此时在途旧请求已捕获 stale-grace-idle；将终端切换为新工具实际运行中的 working
	runner.configure(1, `{"state":"working"}`, "")

	// 新工具 Bash PreToolUse 到达：主动撤窗、恢复 working 并写入 runningCommand 活动
	eng.handleHook(lead.ID, term, []byte(`{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status"}}`))

	// 放行撤窗前在途的旧 idle 响应
	close(release)
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待旧刷新返回超时")
	}

	var (
		st     protocol.BotRuntimeStatus
		act    protocol.BotActivity
		hasAct bool
	)
	eng.doSync(func() {
		st = eng.threadStatuses[th.ID]
		act, hasAct = eng.threadActivities[th.ID]
	})
	if st.State != protocol.BotStateWorking {
		t.Fatalf("撤窗前在途旧 idle 不应把状态刷回 idle，期望 working 实际 %s", st.State)
	}
	if st.Message != nil && *st.Message == "stale-grace-idle" {
		t.Fatalf("撤窗前在途旧 idle 应被序号丢弃，不应写入 %q", *st.Message)
	}
	if !hasAct || act.Kind != "runningCommand" {
		t.Fatalf("撤窗前在途旧 idle 不应清掉刚写入的 Bash 活动，实际 %+v (has=%v)", act, hasAct)
	}
}
