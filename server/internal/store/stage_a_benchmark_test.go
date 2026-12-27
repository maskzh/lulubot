package store

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store/legacyjson"
)

const (
	// benchTotalActiveTasks 合成基准的活跃任务总数（与真实 4.3 MB 量级任务集相近）。
	benchTotalActiveTasks = 950
	// benchArchiveThreadTasks 触发归档话题预置的活跃终态任务数（达到单会话 200 条上限）。
	benchArchiveThreadTasks = 200
	// benchOtherThreadTasks 其余每个话题预置的活跃任务数（140 终态 + 10 进行中）。
	benchOtherThreadTasks = 150
	// benchOtherThreadCount 其余话题数量（总共 200 + 5*150 = 950 条）。
	benchOtherThreadCount = 5
	// benchUpdateTaskIndex 单任务更新基准选中的进行中任务下标（thread-2 的进行中任务，正文约 4 KB）。
	benchUpdateTaskIndex = 492
	// benchArchiveNewTaskBytes 归档基准每次新插入任务的目标 JSON 字节数（约等于平均正文长度）。
	benchArchiveNewTaskBytes = 4500
)

// benchSizeQuantiles 按本机任务正文长度的 20 分位中点构造的基准任务 JSON 目标字节数（均值约 4.52 KB，总计约 4.3 MB）。
var benchSizeQuantiles = []int{
	402, 419, 733, 888, 1032, 1240, 1490, 1744, 2071, 2525,
	2918, 3427, 3975, 4699, 5587, 6678, 8233, 10142, 13523, 20111,
}

// buildBenchmarkTasks 确定性构造 950 条活跃任务（200 条终态达到归档阈值的话题 + 5 个普通话题）。
func buildBenchmarkTasks() ([]protocol.DispatchTask, int) {
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	tasks := make([]protocol.DispatchTask, 0, benchTotalActiveTasks)
	updateIndex := -1
	for i := 0; i < benchTotalActiveTasks; i++ {
		threadID := "thread-archive"
		status := protocol.TaskStatusCompleted
		if i >= benchArchiveThreadTasks {
			j := i - benchArchiveThreadTasks
			threadID = fmt.Sprintf("thread-%d", j/benchOtherThreadTasks+1)
			if j%benchOtherThreadTasks >= 140 {
				status = protocol.TaskStatusRunning
			}
		}
		target := benchSizeQuantiles[i%len(benchSizeQuantiles)]
		task := buildBenchmarkTask(fmt.Sprintf("bench-task-%04d", i), threadID, status, base.Add(time.Duration(i)*time.Second), target)
		if i == benchUpdateTaskIndex {
			if task.Status != protocol.TaskStatusRunning {
				panic("基准更新目标任务必须为进行中状态")
			}
			updateIndex = len(tasks)
		}
		tasks = append(tasks, task)
	}
	if updateIndex < 0 {
		panic("未找到基准更新目标任务")
	}
	return tasks, updateIndex
}

// buildBenchmarkTask 构造指定目标 JSON 字节数的合成任务，正文填充到 Reply（终态）或 Prompt（进行中）。
func buildBenchmarkTask(id, threadID, status string, ts time.Time, targetBytes int) protocol.DispatchTask {
	prompt := "合成基准任务 " + id
	steps := []protocol.TaskStep{}
	stepCount := 0
	switch {
	case targetBytes >= 12000:
		stepCount = 16
	case targetBytes >= 6000:
		stepCount = 10
	case targetBytes >= 3000:
		stepCount = 5
	case targetBytes >= 1200:
		stepCount = 2
	}
	for s := 0; s < stepCount; s++ {
		steps = append(steps, protocol.TaskStep{
			Text:      fmt.Sprintf("合成步骤 %02d：同步核对数据与结果", s),
			CreatedAt: protocol.NewTimestamp(ts.Add(time.Duration(s) * time.Second)),
		})
	}
	task := protocol.DispatchTask{
		ID: id, BotID: "bot-bench", BotName: "Lumi", Prompt: prompt,
		ThreadID: threadID, CreatedAt: protocol.NewTimestamp(ts), Status: status,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: steps,
	}
	if status == protocol.TaskStatusCompleted {
		done := protocol.NewTimestamp(ts.Add(time.Second))
		task.CompletedAt = &done
		task.Reply = &protocol.TaskReply{Text: "", CreatedAt: protocol.NewTimestamp(ts.Add(time.Second))}
	} else {
		await := 0
		task.AwaitTurnAfter = &await
	}
	raw, err := json.Marshal(task)
	if err != nil {
		panic(err)
	}
	remaining := targetBytes - len(raw)
	if remaining > 0 {
		filler := strings.Repeat("x", remaining)
		if task.Reply != nil {
			task.Reply.Text = filler
		} else {
			task.Prompt += filler
		}
	}
	return task
}

// buildArchiveInsertTasks 预生成归档基准每次提交唯一的终态任务（ID 与创建时间递增，确保触发 200 条上限归档）。
func buildArchiveInsertTasks(n int) []protocol.DispatchTask {
	base := time.Date(2026, 12, 2, 0, 0, 0, 0, time.UTC)
	out := make([]protocol.DispatchTask, n)
	for i := 0; i < n; i++ {
		out[i] = buildBenchmarkTask(
			fmt.Sprintf("bench-archive-new-%06d", i),
			"thread-archive",
			protocol.TaskStatusCompleted,
			base.Add(time.Duration(i)*time.Second),
			benchArchiveNewTaskBytes,
		)
	}
	return out
}

// openBenchmarkSQLStore 打开隔离目录的 SQLStore 并一次性写入合成任务。
func openBenchmarkSQLStore(b *testing.B, tasks []protocol.DispatchTask) (*SQLStore, string) {
	b.Helper()
	root := b.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeCLI})
	if err != nil {
		b.Fatalf("打开基准 SQLStore 失败: %v", err)
	}
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	if err := st.UpsertBot(protocol.Bot{
		ID: "bot-bench", Name: "Lumi", AgentID: "claude-code",
		WorkspacePath: filepath.Join(root, "bots", "bot-bench"), MemoryNamespace: "bot-bench",
		CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		_ = st.Close()
		b.Fatalf("写入基准 Bot 失败: %v", err)
	}
	threadIDs := []string{"thread-archive"}
	for i := 1; i <= benchOtherThreadCount; i++ {
		threadIDs = append(threadIDs, fmt.Sprintf("thread-%d", i))
	}
	for _, threadID := range threadIDs {
		if err := st.UpsertThread(protocol.Thread{
			ID: threadID, BotID: "bot-bench", Title: threadID, Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen,
			RunDir: filepath.Join(root, "threads", threadID), LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "claude-code",
			CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
		}); err != nil {
			_ = st.Close()
			b.Fatalf("写入基准话题失败: %v", err)
		}
	}
	if _, err := st.CommitTasks(func(tx TaskTx) error {
		for _, task := range tasks {
			if _, err := tx.PutTask(task); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		_ = st.Close()
		b.Fatalf("写入基准合成任务失败: %v", err)
	}
	return st, root
}

// openBenchmarkLegacyStore 构造旧版 JSON 布局的同规模任务文件。
func openBenchmarkLegacyStore(b *testing.B, tasks []protocol.DispatchTask) *legacyjson.FileStore {
	b.Helper()
	root := b.TempDir()
	st := legacyjson.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		b.Fatalf("初始化 legacyjson 基准目录失败: %v", err)
	}
	data, err := protocol.MarshalDisk(tasks, false)
	if err != nil {
		b.Fatalf("序列化 legacyjson 基准任务失败: %v", err)
	}
	if err := os.WriteFile(filepath.Join(root, "state", "tasks.json"), data, 0o600); err != nil {
		b.Fatalf("写入 legacyjson 基准任务失败: %v", err)
	}
	return st
}

// benchmarkLatencyStats 记录每次操作耗时并计算 p50/p99（毫秒）。
type benchmarkLatencyStats struct {
	samples []time.Duration
}

// record 记录单次操作耗时。
func (s *benchmarkLatencyStats) record(d time.Duration) {
	s.samples = append(s.samples, d)
}

// reportMetrics 排序样本并把 p50/p99 毫秒值上报到 benchmark 输出。
func (s *benchmarkLatencyStats) reportMetrics(b *testing.B) {
	b.Helper()
	if len(s.samples) == 0 {
		b.Fatal("没有可统计的基准样本")
	}
	sort.Slice(s.samples, func(i, j int) bool { return s.samples[i] < s.samples[j] })
	p50 := s.samples[(len(s.samples)-1)*50/100]
	p99 := s.samples[(len(s.samples)-1)*99/100]
	b.ReportMetric(float64(p50.Nanoseconds())/1e6, "ms/p50")
	b.ReportMetric(float64(p99.Nanoseconds())/1e6, "ms/p99")
}

// benchmarkTaskUpdateSQL 测量单任务更新提交（读改写同一任务并替换步骤文本）。
func benchmarkTaskUpdateSQL(b *testing.B, syncMode string) {
	tasks, updateIndex := buildBenchmarkTasks()
	st, _ := openBenchmarkSQLStore(b, tasks)
	defer func() { _ = st.Close() }()
	targetID := tasks[updateIndex].ID
	if syncMode == "NORMAL" {
		// 仅基准对照：在专用测试连接上临时切 NORMAL，生产写连接 DSN 始终为 synchronous=FULL。
		if _, err := st.writeDB.Exec(`PRAGMA synchronous=NORMAL`); err != nil {
			b.Fatalf("切换 NORMAL 对照失败: %v", err)
		}
	}
	var syncLevel int
	if err := st.writeDB.QueryRow(`PRAGMA synchronous`).Scan(&syncLevel); err != nil {
		b.Fatalf("读取 synchronous 失败: %v", err)
	}
	wantSync := 2
	if syncMode == "NORMAL" {
		wantSync = 1
	}
	if syncLevel != wantSync {
		b.Fatalf("synchronous 级别不符: got=%d want=%d", syncLevel, wantSync)
	}
	texts := []string{"基准步骤更新 A：已核对数据并生成结论", "基准步骤更新 B：已核对数据并生成结论第二版"}
	var stats benchmarkLatencyStats
	stats.samples = make([]time.Duration, 0, b.N)
	b.ReportMetric(float64(len(tasks)), "tasks")
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stepText := texts[i%2]
		start := time.Now()
		_, err := st.CommitTasks(func(tx TaskTx) error {
			rec, found, err := tx.GetTask(targetID)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("基准目标任务不存在: %s", targetID)
			}
			cand := rec.Task
			cand.Steps = []protocol.TaskStep{{Text: stepText, CreatedAt: cand.CreatedAt}}
			_, err = tx.PutTask(cand)
			return err
		})
		elapsed := time.Since(start)
		if err != nil {
			b.Fatalf("SQL 更新提交失败: %v", err)
		}
		stats.record(elapsed)
	}
	b.StopTimer()
	stats.reportMetrics(b)
}

// BenchmarkStageA_TaskUpdate_SQL_FULL 单任务更新提交（synchronous=FULL）。
func BenchmarkStageA_TaskUpdate_SQL_FULL(b *testing.B) {
	benchmarkTaskUpdateSQL(b, "FULL")
}

// BenchmarkStageA_TaskUpdate_SQL_NORMAL 仅作对比：同数据量下 synchronous=NORMAL（生产配置保持 FULL）。
func BenchmarkStageA_TaskUpdate_SQL_NORMAL(b *testing.B) {
	benchmarkTaskUpdateSQL(b, "NORMAL")
}

// BenchmarkStageA_TaskUpdate_LegacyJSON 旧版 JSON 整份写入（load + 全量写 tasks.json）。
func BenchmarkStageA_TaskUpdate_LegacyJSON(b *testing.B) {
	tasks, updateIndex := buildBenchmarkTasks()
	st := openBenchmarkLegacyStore(b, tasks)
	targetID := tasks[updateIndex].ID
	texts := []string{"基准步骤更新 A：已核对数据并生成结论", "基准步骤更新 B：已核对数据并生成结论第二版"}
	var stats benchmarkLatencyStats
	stats.samples = make([]time.Duration, 0, b.N)
	b.ReportMetric(float64(len(tasks)), "tasks")
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stepText := texts[i%2]
		fixed := stepText
		start := time.Now()
		_, updated, err := st.UpdateTask(targetID, func(tk *protocol.DispatchTask) bool {
			tk.Steps = []protocol.TaskStep{{Text: fixed, CreatedAt: tk.CreatedAt}}
			return true
		})
		elapsed := time.Since(start)
		if err != nil || !updated {
			b.Fatalf("legacyjson 更新失败: updated=%v err=%v", updated, err)
		}
		stats.record(elapsed)
	}
	b.StopTimer()
	stats.reportMetrics(b)
}

// BenchmarkStageA_ArchiveCommit_SQL_FULL 触发单会话 200 条活跃上限归档的提交（synchronous=FULL）。
func BenchmarkStageA_ArchiveCommit_SQL_FULL(b *testing.B) {
	tasks, _ := buildBenchmarkTasks()
	st, _ := openBenchmarkSQLStore(b, tasks)
	defer func() { _ = st.Close() }()
	inserts := buildArchiveInsertTasks(b.N)
	var stats benchmarkLatencyStats
	stats.samples = make([]time.Duration, 0, b.N)
	b.ReportMetric(float64(len(tasks)), "tasks")
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		task := inserts[i]
		start := time.Now()
		res, err := st.CommitTasks(func(tx TaskTx) error {
			_, err := tx.PutTask(task)
			return err
		})
		elapsed := time.Since(start)
		if err != nil {
			b.Fatalf("SQL 归档提交失败: %v", err)
		}
		if len(res.Archived) != 1 {
			b.Fatalf("归档提交应恰好淘汰 1 条最旧任务: archived=%d", len(res.Archived))
		}
		stats.record(elapsed)
	}
	b.StopTimer()
	stats.reportMetrics(b)
}

// BenchmarkStageA_LoadTasks_SQL 启动加载活跃任务（SQLStore）。
func BenchmarkStageA_LoadTasks_SQL(b *testing.B) {
	tasks, _ := buildBenchmarkTasks()
	st, _ := openBenchmarkSQLStore(b, tasks)
	defer func() { _ = st.Close() }()
	var stats benchmarkLatencyStats
	stats.samples = make([]time.Duration, 0, b.N)
	b.ReportMetric(float64(len(tasks)), "tasks")
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		start := time.Now()
		records, _, err := st.LoadTasksWithSeq()
		elapsed := time.Since(start)
		if err != nil || len(records) != benchTotalActiveTasks {
			b.Fatalf("SQL 启动加载失败: len=%d err=%v", len(records), err)
		}
		stats.record(elapsed)
	}
	b.StopTimer()
	stats.reportMetrics(b)
}

// BenchmarkStageA_LoadTasks_LegacyJSON 启动加载活跃任务（旧版 LoadTasksChecked）。
func BenchmarkStageA_LoadTasks_LegacyJSON(b *testing.B) {
	tasks, _ := buildBenchmarkTasks()
	st := openBenchmarkLegacyStore(b, tasks)
	var stats benchmarkLatencyStats
	stats.samples = make([]time.Duration, 0, b.N)
	b.ReportMetric(float64(len(tasks)), "tasks")
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		start := time.Now()
		loaded, err := st.LoadTasksChecked()
		elapsed := time.Since(start)
		if err != nil || len(loaded) != benchTotalActiveTasks {
			b.Fatalf("legacyjson 启动加载失败: len=%d err=%v", len(loaded), err)
		}
		stats.record(elapsed)
	}
	b.StopTimer()
	stats.reportMetrics(b)
}

// TestStageABenchmarkDatasetSize 校验合成基准数据约为 950 条活跃任务、4.3 MB 量级。
func TestStageABenchmarkDatasetSize(t *testing.T) {
	tasks, updateIndex := buildBenchmarkTasks()
	if len(tasks) != benchTotalActiveTasks {
		t.Fatalf("基准任务数不符: %d", len(tasks))
	}
	if updateIndex < 0 || updateIndex >= len(tasks) {
		t.Fatalf("基准更新任务下标非法: %d", updateIndex)
	}
	data, err := protocol.MarshalDisk(tasks, false)
	if err != nil {
		t.Fatal(err)
	}
	sizeMB := float64(len(data)) / (1024 * 1024)
	t.Logf("合成基准任务集: %d 条活跃任务, %.2f MB (%d bytes)", len(tasks), sizeMB, len(data))
	if sizeMB < 4.0 || sizeMB > 4.7 {
		t.Fatalf("基准任务集应约 4.3 MB，实际 %.2f MB (%d bytes)", sizeMB, len(data))
	}
	perThread := make(map[string]int)
	for _, task := range tasks {
		if task.Status == protocol.TaskStatusCompleted {
			perThread[task.ThreadID]++
		}
	}
	if perThread["thread-archive"] != benchArchiveThreadTasks {
		t.Fatalf("归档话题终态任务数应为 %d: %d", benchArchiveThreadTasks, perThread["thread-archive"])
	}
	for i := 1; i <= benchOtherThreadCount; i++ {
		key := fmt.Sprintf("thread-%d", i)
		if perThread[key] >= benchArchiveThreadTasks {
			t.Fatalf("普通话题 %s 终态任务数不应达到 200 上限: %d", key, perThread[key])
		}
	}
}
