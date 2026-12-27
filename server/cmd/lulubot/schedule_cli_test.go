package main

import (
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestCLIScheduleDeliveryThreadAndThreadListVisibility(t *testing.T) {
	root, _ := startThreadCLITestServer(t)

	mustThreadCLI(t, "thread", "create", "Lulu", "--title", "发布讨论")
	userThread := findThreadByTitle(t, "发布讨论")

	// 1. schedule create 指定 --delivery-thread（支持按标题解析）
	out := mustThreadCLI(t, "schedule", "create", "Lulu", "--name", "早报", "--prompt", "汇总",
		"--in", "3600", "--session-mode", "isolated", "--delivery-thread", "发布讨论")
	if !strings.Contains(out, "- delivery_thread: "+userThread.ID) {
		t.Fatalf("schedule create 应展示投递目标话题: %q", out)
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	if len(snap.Schedules) != 1 || snap.Schedules[0].DeliveryThreadID != userThread.ID {
		t.Fatalf("应落盘 deliveryThreadId: %+v", snap.Schedules)
	}
	sched := snap.Schedules[0]

	// 2. schedule update 切换投递目标与 --clear-delivery-thread / --delivery-thread "" 清除
	if out := mustThreadCLI(t, "schedule", "update", sched.ID, "--delivery-thread", userThread.ID); !strings.Contains(out, "- delivery_thread: "+userThread.ID) {
		t.Fatalf("schedule update 指定投递目标输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "schedule", "update", sched.ID, "--clear-delivery-thread"); strings.Contains(out, "delivery_thread") {
		t.Fatalf("--clear-delivery-thread 后不应展示投递目标: %q", out)
	}
	if got := loadSchedule(t, sched.ID); got.DeliveryThreadID != "" {
		t.Fatalf("--clear-delivery-thread 应清空 deliveryThreadId: %+v", got)
	}
	mustThreadCLI(t, "schedule", "update", sched.ID, "--delivery-thread", "发布讨论")
	if code, _, _ := runThreadCLI(t, "schedule", "update", sched.ID, "--delivery-thread", ""); code == exitCodeOK {
		t.Fatalf("--delivery-thread 空值应报错，清空请用 --clear-delivery-thread")
	}
	if got := loadSchedule(t, sched.ID); got.DeliveryThreadID != userThread.ID {
		t.Fatalf("空值失败后原投递目标应保持不变: %+v", got)
	}
	mustThreadCLI(t, "schedule", "update", sched.ID, "--clear-delivery-thread")
	if got := loadSchedule(t, sched.ID); got.DeliveryThreadID != "" {
		t.Fatalf("--clear-delivery-thread 应清空 deliveryThreadId: %+v", got)
	}

	// 3. thread list 默认隐藏 schedule / 非项目 dispatch，--all 可见
	dispatchID := "thread-dispatch-cli"
	st := store.NewFileStore(root)
	dispatch := protocol.Thread{
		ID: dispatchID, BotID: "bot-1", Title: "系统派单", Kind: protocol.ThreadKindDispatch,
		Status: protocol.ThreadStatusOpen, LaunchMode: protocol.ThreadLaunchModeHosted,
		Session:   protocol.ThreadSession{State: protocol.ThreadSessionNone},
		CreatedAt: protocol.NewTimestamp(time.Now()), UpdatedAt: protocol.NewTimestamp(time.Now()),
		LastActiveAt: protocol.NewTimestamp(time.Now()),
	}
	if err := st.UpsertThread(dispatch); err != nil {
		t.Fatalf("写入 dispatch 话题失败: %v", err)
	}
	if _, err := callRPC(protocol.MethodReload, nil); err != nil {
		t.Fatalf("reload 失败: %v", err)
	}
	defaultOut := mustThreadCLI(t, "thread", "list", "Lulu")
	if strings.Contains(defaultOut, sched.ThreadID) || strings.Contains(defaultOut, dispatchID) || strings.Contains(defaultOut, "  schedule  ") || strings.Contains(defaultOut, "  dispatch  ") {
		t.Fatalf("thread list 默认应隐藏系统后台话题: %q", defaultOut)
	}
	if !strings.Contains(defaultOut, userThread.ID) || !strings.Contains(defaultOut, "Lulu") {
		t.Fatalf("thread list 应保留用户可见话题: %q", defaultOut)
	}
	allOut := mustThreadCLI(t, "thread", "list", "Lulu", "--all")
	if !strings.Contains(allOut, sched.ThreadID) || !strings.Contains(allOut, "  schedule  ") || !strings.Contains(allOut, dispatchID) || !strings.Contains(allOut, "  dispatch  ") {
		t.Fatalf("thread list --all 应包含系统后台话题: %q", allOut)
	}
}

func loadSchedule(t *testing.T, id string) protocol.BotSchedule {
	t.Helper()
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	for _, sc := range snap.Schedules {
		if sc.ID == id {
			return sc
		}
	}
	t.Fatalf("未找到定时任务 %s", id)
	return protocol.BotSchedule{}
}
