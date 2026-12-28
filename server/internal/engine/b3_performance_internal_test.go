//go:build !race

package engine

import (
	"context"
	"fmt"
	"runtime"
	"sort"
	"strings"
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

	// 真实规模：2000 条任务，每条含多步 Steps，确保提交路径不再全量深拷贝任务镜像。
	perfSteps := make([]protocol.TaskStep, 8)
	for i := range perfSteps {
		perfSteps[i] = protocol.TaskStep{Text: "步骤-" + string(rune('A'+i)) + "-" + strings.Repeat("处理中", 8), CreatedAt: protocol.NewTimestamp(now)}
	}
	task := b3Task("perf-claim", bot, bot.ID, protocol.TaskStatusRunning, now)
	task.Steps = append([]protocol.TaskStep(nil), perfSteps...)
	seedTasks := make([]protocol.DispatchTask, 0, 2000)
	seedTasks = append(seedTasks, task)
	for i := 1; i < 2000; i++ {
		tk := b3Task(fmt.Sprintf("perf-bg-%04d", i), bot, bot.ID, protocol.TaskStatusRunning, now.Add(-time.Duration(i)*time.Millisecond))
		tk.Steps = append([]protocol.TaskStep(nil), perfSteps...)
		seedTasks = append(seedTasks, tk)
	}
	var seedErr error
	eng.doSync(func() {
		seedErr = eng.commitLocked(func(s *txSession) error {
			for _, tk := range seedTasks {
				rec, err := s.PutTask(tk)
				if err != nil {
					return err
				}
				eng.applyTaskUpsertMemoryLocked(tk, rec.Seq)
			}
			return nil
		})
	})
	if seedErr != nil {
		t.Fatalf("写入 2000 条性能测试任务失败: %v", seedErr)
	}
	var seeded int
	eng.doSync(func() { seeded = len(eng.tasks) })
	if seeded < 2000 {
		t.Fatalf("内存任务镜像应达到 2000 条真实规模，实际 %d", seeded)
	}

	// 1. 单次投递提交增量（claim 合并进 markSending）：从 kick 到发送前只允许 1 次提交。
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
	for i := 0; i < 5; i++ {
		eng.doSync(func() {
			_ = eng.commitLocked(func(s *txSession) error {
				_, _, txErr := eng.mutateTaskCondTx(s, task.ID, func(tk *protocol.DispatchTask) bool {
					tk.Label = ptrTo("perf")
					return true
				})
				return txErr
			})
		})
	}
	var memBefore runtime.MemStats
	runtime.ReadMemStats(&memBefore)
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
	var memAfter runtime.MemStats
	runtime.ReadMemStats(&memAfter)
	allocPerCommit := (memAfter.TotalAlloc - memBefore.TotalAlloc) / uint64(len(commitDurs))
	sort.Slice(commitDurs, func(i, j int) bool { return commitDurs[i] < commitDurs[j] })
	p50 := b3Percentile(commitDurs, 0.50)
	t.Logf("2000 任务单会话：单次提交 p50=%v（阈值 ≤2ms，FULL），单次提交 alloc=%d B（阈值 ≤128 KiB）", p50, allocPerCommit)
	if p50 > 2*time.Millisecond {
		t.Fatalf("单次提交 p50=%v 超过阈值 2ms", p50)
	}
	if allocPerCommit > 128*1024 {
		t.Fatalf("单次提交 alloc=%d B 超过阈值 128 KiB", allocPerCommit)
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

	// 2000 条任务分散在 80 个会话（接近现网形态，窗口约等于全量），同样门禁。
	engMany, _ := newB1Engine(t, &b1Runner{}, nil)
	botMany, err := engMany.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	convs := make([]string, 0, 80)
	convs = append(convs, botMany.ID)
	var threadErr error
	engMany.doSync(func() {
		for i := 1; i < 80; i++ {
			th, thErr := engMany.createThreadRecordLocked(botMany, fmt.Sprintf("conv-%02d", i), protocol.ThreadKindDispatch, nil, nil, nil, nil)
			if thErr != nil {
				threadErr = thErr
				return
			}
			convs = append(convs, th.ID)
		}
	})
	if threadErr != nil {
		t.Fatalf("创建 80 会话失败: %v", threadErr)
	}
	manyNow := time.Now().UTC()
	seedMany := make([]protocol.DispatchTask, 0, 2000)
	for i := 0; i < 2000; i++ {
		convID := convs[i%len(convs)]
		tk := b3Task(fmt.Sprintf("perf-many-%04d", i), botMany, convID, protocol.TaskStatusRunning, manyNow.Add(-time.Duration(i)*time.Millisecond))
		tk.Steps = append([]protocol.TaskStep(nil), perfSteps...)
		seedMany = append(seedMany, tk)
	}
	var seedManyErr error
	engMany.doSync(func() {
		seedManyErr = engMany.commitLocked(func(s *txSession) error {
			for _, tk := range seedMany {
				rec, putErr := s.PutTask(tk)
				if putErr != nil {
					return putErr
				}
				engMany.applyTaskUpsertMemoryLocked(tk, rec.Seq)
			}
			return nil
		})
	})
	if seedManyErr != nil {
		t.Fatalf("写入 80 会话 2000 条性能测试任务失败: %v", seedManyErr)
	}
	var seededMany int
	engMany.doSync(func() { seededMany = len(engMany.tasks) })
	if seededMany < 2000 {
		t.Fatalf("80 会话内存任务镜像应达到 2000 条，实际 %d", seededMany)
	}
	manyTaskID := seedMany[0].ID
	for i := 0; i < 5; i++ {
		engMany.doSync(func() {
			_ = engMany.commitLocked(func(s *txSession) error {
				_, _, txErr := engMany.mutateTaskCondTx(s, manyTaskID, func(tk *protocol.DispatchTask) bool {
					tk.Label = ptrTo("perf")
					return true
				})
				return txErr
			})
		})
	}
	runtime.ReadMemStats(&memBefore)
	manyDurs := make([]time.Duration, 0, 120)
	for i := 0; i < 120; i++ {
		start := time.Now()
		var commitErr error
		if !engMany.doSync(func() {
			commitErr = engMany.commitLocked(func(s *txSession) error {
				_, _, txErr := engMany.mutateTaskCondTx(s, manyTaskID, func(tk *protocol.DispatchTask) bool {
					tk.Label = ptrTo("perf")
					return true
				})
				return txErr
			})
		}) {
			t.Fatal("引擎已停止")
		}
		if commitErr != nil {
			t.Fatalf("提交失败: %v", commitErr)
		}
		manyDurs = append(manyDurs, time.Since(start))
	}
	runtime.ReadMemStats(&memAfter)
	allocMany := (memAfter.TotalAlloc - memBefore.TotalAlloc) / uint64(len(manyDurs))
	sort.Slice(manyDurs, func(i, j int) bool { return manyDurs[i] < manyDurs[j] })
	manyP50 := b3Percentile(manyDurs, 0.50)
	t.Logf("2000 任务 80 会话：单次提交 p50=%v（阈值 ≤2ms，FULL），单次提交 alloc=%d B（阈值 ≤128 KiB）", manyP50, allocMany)
	if manyP50 > 2*time.Millisecond {
		t.Fatalf("80 会话单次提交 p50=%v 超过阈值 2ms", manyP50)
	}
	if allocMany > 128*1024 {
		t.Fatalf("80 会话单次提交 alloc=%d B 超过阈值 128 KiB", allocMany)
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
