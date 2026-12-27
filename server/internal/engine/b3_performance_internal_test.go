//go:build !race

package engine

import (
	"context"
	"sort"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func b3Percentile(sorted []time.Duration, p float64) time.Duration {
	if len(sorted) == 0 {
		return 0
	}
	idx := int(float64(len(sorted)-1) * p)
	if idx < 0 {
		idx = 0
	}
	if idx >= len(sorted) {
		idx = len(sorted) - 1
	}
	return sorted[idx]
}

func TestB3PerformanceGates(t *testing.T) {
	sendEntered := make(chan struct{}, 1)
	releaseSend := make(chan struct{})
	runner := &b1Runner{}
	runner.onSend = func(_ context.Context, _, _ string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		<-releaseSend
		return `{"turn":2,"status":"idle"}`, nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	now := time.Now().UTC()

	// 1. 单次投递提交增量（claim 合并进 markSending）：从 kick 到发送前只允许 1 次提交。
	task := b3Task("perf-claim", bot, bot.ID, protocol.TaskStatusRunning, now)
	stageAUpsertTask(t, eng, task)
	token := "perf-token"
	payload := eng.doSyncPayloadForTest(t, task, bot, token, 1)
	if err := eng.commitOnLoop(func(s *txSession) error {
		_, err := s.InsertDelivery(store.Delivery{
			ID: "perf-dlv", ThreadID: bot.ID, Kind: deliveryKindDeliver, Priority: deliveryPriorityNormal,
			TaskID: task.ID, RefID: "1", DedupKey: bot.ID + ":deliver:" + task.ID + ":1",
			SendToken: token, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
		})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	var beforeSeq uint64
	eng.doSync(func() { beforeSeq = eng.lastCommitSeq })
	eng.doSync(func() { eng.kickThreadWorkerLocked(bot.ID) })
	select {
	case <-sendEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("投递未开始发送")
	}
	var afterSeq uint64
	eng.doSync(func() { afterSeq = eng.lastCommitSeq })
	delta := afterSeq - beforeSeq
	t.Logf("单次投递提交增量=%d（阈值 ≤1）", delta)
	if delta > 1 {
		t.Fatalf("单次投递提交增量=%d 超过阈值 1", delta)
	}
	close(releaseSend)
	b1Wait(t, "投递完成", func() bool {
		rows, _ := eng.store.ListDeliveriesForTask(task.ID)
		for _, d := range rows {
			if d.ID == "perf-dlv" && d.State == deliveryStateDone {
				return true
			}
		}
		return false
	})

	// 2. 单次提交 p50（FULL）：事务内更新任务状态保持 running。
	commitDurs := make([]time.Duration, 0, 120)
	for i := 0; i < 120; i++ {
		start := time.Now()
		var commitErr error
		if !eng.doSync(func() {
			commitErr = eng.commitLocked(func(s *txSession) error {
				_, _, txErr := eng.mutateTaskCondTx(s, task.ID, func(tk *protocol.DispatchTask) bool {
					tk.Label = ptrTo("perf")
					return true
				})
				return txErr
			})
		}) {
			t.Fatal("引擎已停止")
		}
		durs := time.Since(start)
		if commitErr != nil {
			t.Fatalf("提交失败: %v", commitErr)
		}
		commitDurs = append(commitDurs, durs)
	}
	sort.Slice(commitDurs, func(i, j int) bool { return commitDurs[i] < commitDurs[j] })
	p50 := b3Percentile(commitDurs, 0.50)
	t.Logf("单次提交 p50=%v（阈值 ≤2ms，FULL）", p50)
	if p50 > 2*time.Millisecond {
		t.Fatalf("单次提交 p50=%v 超过阈值 2ms", p50)
	}

	// 3. 载荷构造 p99。
	buildDurs := make([]time.Duration, 0, 200)
	if !eng.doSync(func() {
		for i := 0; i < 200; i++ {
			start := time.Now()
			_ = eng.buildTaskDeliveryPayloadLocked(task, bot, bot.ID, deliveryKindDeliver, nil, 1, token)
			buildDurs = append(buildDurs, time.Since(start))
		}
	}) {
		t.Fatal("引擎已停止")
	}
	sort.Slice(buildDurs, func(i, j int) bool { return buildDurs[i] < buildDurs[j] })
	p99 := b3Percentile(buildDurs, 0.99)
	t.Logf("载荷构造 p99=%v（阈值 ≤5ms）", p99)
	if p99 > 5*time.Millisecond {
		t.Fatalf("载荷构造 p99=%v 超过阈值 5ms", p99)
	}
}

func (e *Engine) doSyncPayloadForTest(t *testing.T, task protocol.DispatchTask, bot protocol.Bot, token string, epoch int) deliveryPayload {
	t.Helper()
	var out deliveryPayload
	if !e.doSync(func() {
		out = e.buildTaskDeliveryPayloadLocked(task, bot, bot.ID, deliveryKindDeliver, nil, epoch, token)
	}) {
		t.Fatal("引擎已停止")
	}
	return out
}

func ptrTo(s string) *string { return &s }
