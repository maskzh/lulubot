package schedule

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func loadLocation(t *testing.T, name string) *time.Location {
	t.Helper()
	loc, err := time.LoadLocation(name)
	if err != nil {
		t.Fatalf("加载时区 %s 失败: %v", name, err)
	}
	return loc
}

func bitmaskValues(mask uint64, minVal, maxVal int) []int {
	var out []int
	for v := minVal; v <= maxVal; v++ {
		if mask&(uint64(1)<<uint(v)) != 0 {
			out = append(out, v)
		}
	}
	return out
}

func newScheduleFixture(t *testing.T) (*store.SQLStore, protocol.Bot) {
	t.Helper()
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	ws := filepath.Join(root, "bots", "lulu")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatalf("创建工作目录失败: %v", err)
	}
	bot := protocol.Bot{
		ID:              "bot-a",
		Name:            "Lulu",
		AgentID:         "codex",
		WorkspacePath:   ws,
		MemoryNamespace: "bot-lulu",
		CreatedAt:       protocol.NowTimestamp(),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	return st, bot
}

func TestCronParsingAndMatching(t *testing.T) {
	expr, err := parseCron("*/15 9-17/2 1,15 * 1-5")
	if err != nil {
		t.Fatalf("解析合法 Cron 失败: %v", err)
	}
	if got := bitmaskValues(expr.spec.Minute, 0, 59); !slices.Equal(got, []int{0, 15, 30, 45}) {
		t.Fatalf("分钟集合不符: %v", got)
	}
	if got := bitmaskValues(expr.spec.Hour, 0, 23); !slices.Equal(got, []int{9, 11, 13, 15, 17}) {
		t.Fatalf("小时集合不符: %v", got)
	}
	if got := bitmaskValues(expr.spec.Dom, 1, 31); !slices.Equal(got, []int{1, 15}) {
		t.Fatalf("日期集合不符: %v", got)
	}
	if got := bitmaskValues(expr.spec.Month, 1, 12); len(got) != 12 {
		t.Fatalf("月份应为 1..12，实际: %v", got)
	}
	if got := bitmaskValues(expr.spec.Dow, 0, 6); !slices.Equal(got, []int{1, 2, 3, 4, 5}) {
		t.Fatalf("星期集合不符: %v", got)
	}

	// 单值带步长（如 10/20 -> 10, 30, 50）
	singleStep, err := parseCron("10/20 * * * *")
	if err != nil {
		t.Fatalf("解析单值步长失败: %v", err)
	}
	if got := bitmaskValues(singleStep.spec.Minute, 0, 59); !slices.Equal(got, []int{10, 30, 50}) {
		t.Fatalf("单值步长分钟集合不符: %v", got)
	}

	// 周日 0 与 7 等价
	sun0, err := parseCron("0 8 * * 0")
	if err != nil {
		t.Fatalf("解析周日 0 失败: %v", err)
	}
	sun7, err := parseCron("0 8 * * 7")
	if err != nil {
		t.Fatalf("解析周日 7 失败: %v", err)
	}
	if !slices.Equal(bitmaskValues(sun0.spec.Dow, 0, 6), []int{0}) || !slices.Equal(bitmaskValues(sun7.spec.Dow, 0, 6), []int{0}) {
		t.Fatalf("周日 0/7 归一化异常: %v / %v", bitmaskValues(sun0.spec.Dow, 0, 6), bitmaskValues(sun7.spec.Dow, 0, 6))
	}

	shanghai := loadLocation(t, "Asia/Shanghai")
	// 2026-12-05 是周六，下一次周日 08:00 为 2026-12-06 08:00
	sat := time.Date(2026, 12, 5, 10, 0, 0, 0, shanghai)
	wantSun := time.Date(2026, 12, 6, 8, 0, 0, 0, shanghai)
	got0, ok0 := sun0.NextFireTime(sat, shanghai)
	got7, ok7 := sun7.NextFireTime(sat, shanghai)
	if !ok0 || !got0.Equal(wantSun) || !ok7 || !got7.Equal(wantSun) {
		t.Fatalf("周日下次触发计算错误: got0=%v got7=%v want=%v", got0, got7, wantSun)
	}
}

func TestCronCrossDayMonthLeapYearAndTimezone(t *testing.T) {
	shanghai := loadLocation(t, "Asia/Shanghai")

	// 跨天：23:55 之后每天 00:10 -> 次日 00:10
	daily, _ := parseCron("10 0 * * *")
	lateNight := time.Date(2026, 12, 4, 23, 55, 0, 0, shanghai)
	got, ok := daily.NextFireTime(lateNight, shanghai)
	want := time.Date(2026, 12, 5, 0, 10, 0, 0, shanghai)
	if !ok || !got.Equal(want) {
		t.Fatalf("跨天计算错误: got=%v want=%v", got, want)
	}

	// 跨月：31 号在 4 月不存在，应跳到 5 月 31 日
	day31, _ := parseCron("0 9 31 * *")
	apr1 := time.Date(2026, 4, 1, 0, 0, 0, 0, shanghai)
	got, ok = day31.NextFireTime(apr1, shanghai)
	want = time.Date(2026, 5, 31, 9, 0, 0, 0, shanghai)
	if !ok || !got.Equal(want) {
		t.Fatalf("跨月 31 号计算错误: got=%v want=%v", got, want)
	}

	// 闰年 2 月 29 日：2026 非闰年，应跳到 2028-02-29 09:30
	leap, _ := parseCron("30 9 29 2 *")
	in2026 := time.Date(2026, 3, 1, 0, 0, 0, 0, shanghai)
	got, ok = leap.NextFireTime(in2026, shanghai)
	want = time.Date(2028, 2, 29, 9, 30, 0, 0, shanghai)
	if !ok || !got.Equal(want) {
		t.Fatalf("闰年 2 月 29 日计算错误: got=%v want=%v", got, want)
	}

	// 永不成立的日期（2 月 31 日）：超过搜索上限返回 false
	impossible, _ := parseCron("0 9 31 2 *")
	if _, ok := impossible.NextFireTime(in2026, shanghai); ok {
		t.Fatalf("2 月 31 日应返回无下次触发时间")
	}

	// Vixie Cron 语义：日与周均非通配时取并集（每月 15 日 或 每周一）
	unionExpr, _ := parseCron("0 9 15 * 1")
	// 2026-12-06 是周日，12-07 是周一（满足 dow），早于 12-15
	sun := time.Date(2026, 12, 6, 10, 0, 0, 0, shanghai)
	got, ok = unionExpr.NextFireTime(sun, shanghai)
	want = time.Date(2026, 12, 7, 9, 0, 0, 0, shanghai)
	if !ok || !got.Equal(want) {
		t.Fatalf("Vixie Cron 日+周并集计算错误: got=%v want=%v", got, want)
	}

	// 时区差异：同一绝对时刻在 UTC 与 Asia/Shanghai 下各自按目标时区 09:00 触发
	nineAM, _ := parseCron("0 9 * * *")
	utcInstant := time.Date(2026, 12, 4, 2, 0, 0, 0, time.UTC) // 上海时间 10:00
	gotUTC, okUTC := nineAM.NextFireTime(utcInstant, time.UTC)
	gotCN, okCN := nineAM.NextFireTime(utcInstant, shanghai)
	if !okUTC || !gotUTC.Equal(time.Date(2026, 12, 4, 9, 0, 0, 0, time.UTC)) {
		t.Fatalf("UTC 时区计算错误: got=%v", gotUTC)
	}
	if !okCN || !gotCN.Equal(time.Date(2026, 12, 5, 9, 0, 0, 0, shanghai)) {
		t.Fatalf("上海时区计算错误: got=%v", gotCN)
	}
}

func TestCronInvalidExpressions(t *testing.T) {
	invalidCases := []string{
		"",
		"* * * *",
		"* * * * * *",
		"60 * * * *",
		"* 24 * * *",
		"* * 0 * *",
		"* * 32 * *",
		"* * * 13 *",
		"* * * * 8",
		"*/0 * * * *",
		"10-5 * * * *",
		"abc * * * *",
		"1,,2 * * * *",
		"*/1/2 * * * *",
		"1-2-3 * * * *",
	}
	for _, raw := range invalidCases {
		_, err := parseCron(raw)
		if err == nil {
			t.Fatalf("非法 Cron %q 应报错", raw)
		}
		var parseErr *cronParseError
		if !errors.As(err, &parseErr) {
			t.Fatalf("非法 Cron %q 应返回 CronParseError，实际: %T %v", raw, err, err)
		}
	}
}

func TestDueEvaluationMaxRunsRotationAndPromptPolicy(t *testing.T) {
	shanghai := loadLocation(t, "Asia/Shanghai")
	t0 := time.Date(2026, 12, 4, 9, 0, 0, 0, shanghai)
	t0TS := protocol.NewTimestamp(t0)

	// 1. 一次性任务到期触发后自动暂停
	once := protocol.BotSchedule{
		ID:          "sched-once-1111",
		BotID:       "bot-a",
		Name:        "开会提醒",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &t0TS},
		Prompt:      "提醒开会",
		SessionMode: protocol.ScheduleSessionMain,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(t0.Add(-5 * time.Minute)),
		NextFireAt:  &t0TS,
	}
	if isDue(once, t0.Add(-time.Second)) {
		t.Fatalf("未到触发时间不应到期")
	}
	if !isDue(once, t0) {
		t.Fatalf("到达触发时间应判定为到期")
	}
	advanceOnFire(&once, t0, shanghai)
	if once.Enabled || once.NextFireAt != nil || once.FireCount != 1 || once.LastStatus == nil || once.LastStatus.Type != protocol.ScheduleRunTriggered {
		t.Fatalf("一次性任务触发后状态异常: %+v", once)
	}

	// 2. 带 maxRuns=2 的 Cron 任务 + 手动触发不改变周期
	expr := "0 * * * *"
	maxRuns := 2
	limited := protocol.BotSchedule{
		ID:          "sched-limit-2222",
		BotID:       "bot-a",
		Name:        "整点播报",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:      "整点播报",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(t0.Add(-time.Minute)),
		NextFireAt:  &t0TS,
		MaxRuns:     &maxRuns,
	}
	advanceOnFire(&limited, t0, shanghai)
	t1 := time.Date(2026, 12, 4, 10, 0, 0, 0, shanghai)
	if !limited.Enabled || limited.FireCount != 1 || limited.NextFireAt == nil || !limited.NextFireAt.Time.Equal(t1) {
		t.Fatalf("第 1 次触发后状态异常: %+v", limited)
	}

	manualCopy := limited
	manualTime := time.Date(2026, 12, 4, 9, 30, 0, 0, shanghai)
	recordManualRun(&manualCopy, manualTime)
	if !manualCopy.Enabled || manualCopy.FireCount != 2 || !manualCopy.NextFireAt.Time.Equal(t1) || !manualCopy.LastFiredAt.Time.Equal(manualTime) {
		t.Fatalf("手动执行不应改变原定时周期: %+v", manualCopy)
	}

	advanceOnFire(&limited, t1, shanghai)
	if limited.Enabled || limited.NextFireAt != nil || limited.FireCount != 2 {
		t.Fatalf("达到 maxRuns 后应自动暂停: %+v", limited)
	}

	// 3. 触发封包格式（完整指令 / 简短提醒 / XML 转义）
	fullMsg := formatTriggerMessage(once, true)
	wantFull := "<lulubot schedule=\"sched-once-1111\" name=\"开会提醒\">\n提醒开会\n</lulubot>"
	if fullMsg != wantFull {
		t.Fatalf("完整触发封包不符:\ngot:  %q\nwant: %q", fullMsg, wantFull)
	}
	shortMsg := formatTriggerMessage(once, false)
	wantShort := "<lulubot schedule=\"sched-once-1111\" name=\"开会提醒\">\n按本会话此前收到的指令执行。\n</lulubot>"
	if shortMsg != wantShort {
		t.Fatalf("简短提醒封包不符:\ngot:  %q\nwant: %q", shortMsg, wantShort)
	}

	// 4. 独立会话轮换与指令变更重置 SessionRuns
	rotateRuns := 2
	pollExpr := "* * * * *"
	poll := protocol.BotSchedule{
		ID:                "sched-poll-0001",
		BotID:             "bot-a",
		Name:              "轮询",
		Kind:              protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &pollExpr},
		Prompt:            "检查新消息",
		SessionMode:       protocol.ScheduleSessionIsolated,
		Enabled:           true,
		SessionRotateRuns: &rotateRuns,
	}
	if rotated := beginSessionRound(&poll); rotated || poll.SessionEpoch != 0 || poll.SessionRuns != 1 || !needsFullPrompt(poll) {
		t.Fatalf("首轮轮次状态异常: rotated=%v sched=%+v", rotated, poll)
	}
	if rotated := beginSessionRound(&poll); rotated || poll.SessionRuns != 2 || needsFullPrompt(poll) {
		t.Fatalf("第二轮应发简短提醒: rotated=%v sched=%+v", rotated, poll)
	}
	// 指令变更 -> SessionRuns 重置为 0，下一轮重发完整指令
	newPrompt := "检查重要告警"
	updatedPoll, err := ApplyUpdate(poll, UpdateParams{Prompt: &newPrompt}, t0, shanghai)
	if err != nil {
		t.Fatalf("ApplyUpdate 失败: %v", err)
	}
	if updatedPoll.SessionRuns != 0 {
		t.Fatalf("指令变更后应重置 SessionRuns=0，实际: %d", updatedPoll.SessionRuns)
	}
	if rotated := beginSessionRound(&updatedPoll); rotated || updatedPoll.SessionRuns != 1 || !needsFullPrompt(updatedPoll) {
		t.Fatalf("指令变更后的下一轮应下发完整指令: rotated=%v sched=%+v", rotated, updatedPoll)
	}

	// 跑满 2 轮后换代：sessionEpoch +1、sessionRuns 归 1、重新下发完整指令
	beginSessionRound(&updatedPoll) // sessionRuns = 2
	if rotated := beginSessionRound(&updatedPoll); !rotated || updatedPoll.SessionEpoch != 1 || updatedPoll.SessionRuns != 1 || !needsFullPrompt(updatedPoll) {
		t.Fatalf("跑满轮数后应换代并重新发完整指令: rotated=%v sched=%+v", rotated, updatedPoll)
	}
	updatedPoll.SessionRotateRuns = nil
	if EffectiveSessionRotateRuns(updatedPoll) != defaultSessionRotateRuns {
		t.Fatalf("未设置换代轮数时应回退默认值 %d", defaultSessionRotateRuns)
	}

	// 5. 主会话任务不计轮次，每次都发完整指令
	if rotated := beginSessionRound(&once); rotated || once.SessionRuns != 0 || !needsFullPrompt(once) {
		t.Fatalf("主会话任务不应计轮次: rotated=%v sched=%+v", rotated, once)
	}
}

func TestScheduleThreadTerminalNameShortAndUnique(t *testing.T) {
	ids := []string{
		"sched-longxiajiqungaoj-643c",
		"sched-feishu-sdk-sheng-2f18",
		"0192f6a1-2b3c-7d4e-8f90-123456789abc",
		"thread-" + makeID("a very very long schedule task name for truncation test", "abcd"),
	}
	seen := make(map[string]struct{}, len(ids))
	for i, id := range ids {
		name := protocol.ThreadTerminalName(id, i+1)
		if len(name) > 32 || !strings.HasPrefix(name, protocol.ThreadTerminalPrefix()) {
			t.Fatalf("话题终端名不符合 herdr 规范: %q (len=%d)", name, len(name))
		}
		if _, dup := seen[name]; dup {
			t.Fatalf("不同话题终端名碰撞: %q", name)
		}
		seen[name] = struct{}{}
	}
	threads := []protocol.Thread{{
		ID:         "0192f6a1-2b3c-7d4e-8f90-123456789abc",
		Generation: 7,
		Run: &protocol.ThreadRun{
			Generation:   7,
			TerminalName: protocol.ThreadTerminalName("0192f6a1-2b3c-7d4e-8f90-123456789abc", 7),
			State:        protocol.ThreadRunRunning,
		},
	}}
	name := protocol.ThreadTerminalName(threads[0].ID, 7)
	got, gen, ok := protocol.FindThreadByTerminalName(threads, name)
	if !ok || got.ID != threads[0].ID || gen != 7 {
		t.Fatalf("终端名应可反查完整 (threadId, generation): got=%+v gen=%d ok=%v", got, gen, ok)
	}
}

func TestAlertTrackerDeduplicationAndSessionTransitions(t *testing.T) {
	tracker := newAlertTracker()

	if !tracker.RecordDeliveryFailure("s1", "连接超时") {
		t.Fatalf("首次失败应通知")
	}
	if tracker.RecordDeliveryFailure("s1", "连接超时") {
		t.Fatalf("连续相同错误应去重")
	}
	if tracker.RecordDeliveryFailure("s1", "  连接超时 \n") {
		t.Fatalf("仅空白差异的相同错误应去重")
	}
	if !tracker.RecordDeliveryFailure("s2", "连接超时") {
		t.Fatalf("其他任务互不干扰")
	}
	if !tracker.RecordDeliveryFailure("s1", "鉴权失败") {
		t.Fatalf("错误内容变化应重新通知")
	}
	if tracker.RecordDeliveryFailure("s1", "鉴权失败") {
		t.Fatalf("变化后连续同错继续去重")
	}
	tracker.RecordDeliverySuccess("s1")
	if !tracker.RecordDeliveryFailure("s1", "鉴权失败") {
		t.Fatalf("投递成功恢复后再次失败应重新通知")
	}
	tracker.Remove("s1")
	if !tracker.RecordDeliveryFailure("s1", "鉴权失败") {
		t.Fatalf("移除记录后再次失败应重新通知")
	}

	idle := protocol.BotRuntimeStatus{State: protocol.BotStateIdle}
	working := protocol.BotRuntimeStatus{State: protocol.BotStateWorking}
	running := protocol.BotRuntimeStatus{State: protocol.BotStateRunning}
	offline := protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
	blankMsg := "   "
	blankErr := protocol.BotRuntimeStatus{State: protocol.BotStateIdle, ErrorMessage: &blankMsg}
	pMsg := "需要批准执行命令"
	prompt := &protocol.BotBlockedPrompt{Kind: "permission", Message: &pMsg}
	blocked := protocol.BotRuntimeStatus{State: protocol.BotStateBlocked, Blocked: prompt}
	err1Text := "用量耗尽"
	err2Text := "  鉴权失败  "
	err1 := protocol.BotRuntimeStatus{State: protocol.BotStateIdle, ErrorMessage: &err1Text}
	err2 := protocol.BotRuntimeStatus{State: protocol.BotStateIdle, ErrorMessage: &err2Text}

	if SessionAlertTransition(nil, idle) != nil ||
		SessionAlertTransition(&idle, working) != nil ||
		SessionAlertTransition(&working, running) != nil ||
		SessionAlertTransition(&running, idle) != nil ||
		SessionAlertTransition(&idle, offline) != nil ||
		SessionAlertTransition(&idle, blankErr) != nil {
		t.Fatalf("正常状态与空白错误不应触发告警")
	}

	if alert := SessionAlertTransition(nil, blocked); alert == nil || alert.Kind != SessionAlertBlocked || alert.Blocked != prompt {
		t.Fatalf("nil -> blocked 应触发告警: %+v", alert)
	}
	if alert := SessionAlertTransition(&blocked, blocked); alert != nil {
		t.Fatalf("持续 blocked 不应重复告警: %+v", alert)
	}
	if alert := SessionAlertTransition(&idle, blocked); alert == nil || alert.Kind != SessionAlertBlocked {
		t.Fatalf("idle -> blocked 应重新告警: %+v", alert)
	}

	if alert := SessionAlertTransition(&working, err1); alert == nil || alert.Kind != SessionAlertError || alert.ErrorMessage != "用量耗尽" {
		t.Fatalf("working -> error 应触发告警: %+v", alert)
	}
	if alert := SessionAlertTransition(&err1, err2); alert != nil {
		t.Fatalf("持续 error 不应重复告警: %+v", alert)
	}
	if alert := SessionAlertTransition(&idle, err2); alert == nil || alert.Kind != SessionAlertError || alert.ErrorMessage != "鉴权失败" {
		t.Fatalf("恢复后再次 error 应触发告警并裁剪空白: %+v", alert)
	}
}

func TestSchedulerCheckDueOverlapRotationFiringAndGenerationCancel(t *testing.T) {
	st, bot := newScheduleFixture(t)
	shanghai := loadLocation(t, "Asia/Shanghai")
	now := time.Date(2026, 12, 4, 9, 0, 0, 0, shanghai)
	nowTS := protocol.NewTimestamp(now)
	expr := "* * * * *"
	rotateRuns := 2

	busySched := protocol.BotSchedule{
		ID:          "sched-busy-0001",
		BotID:       bot.ID,
		Name:        "忙碌任务",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:      "巡检 A",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(now.Add(-2 * time.Minute)),
		NextFireAt:  &nowTS,
	}
	rotSched := protocol.BotSchedule{
		ID:                "sched-rot-0002",
		BotID:             bot.ID,
		Name:              "换代任务",
		Kind:              protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:            "巡检 B",
		SessionMode:       protocol.ScheduleSessionIsolated,
		Enabled:           true,
		CreatedAt:         protocol.NewTimestamp(now.Add(-time.Minute)),
		NextFireAt:        &nowTS,
		SessionRotateRuns: &rotateRuns,
		SessionRuns:       2,
	}
	if err := st.UpsertSchedule(busySched); err != nil {
		t.Fatalf("写入 busySched 失败: %v", err)
	}
	if err := st.UpsertSchedule(rotSched); err != nil {
		t.Fatalf("写入 rotSched 失败: %v", err)
	}
	rotSched.ThreadID = "thread-rot-0002"
	if err := st.UpsertThread(protocol.Thread{
		ID: rotSched.ThreadID, BotID: bot.ID, Title: rotSched.Name, Kind: protocol.ThreadKindSchedule,
		Status: protocol.ThreadStatusOpen, RunDir: filepath.Join(st.ThreadsDir(), rotSched.ThreadID),
		LaunchMode: protocol.ThreadLaunchModeHosted,
	}); err != nil {
		t.Fatalf("写入旧话题失败: %v", err)
	}
	if err := st.UpsertSchedule(rotSched); err != nil {
		t.Fatalf("写入 rotSched 失败: %v", err)
	}

	var deliveredReqs []DeliveryRequest
	var mu sync.Mutex
	deliverStart := make(chan struct{}, 1)
	deliverRelease := make(chan struct{})

	sched := NewScheduler(st, Hooks{
		IsStillRunning: func(s protocol.BotSchedule, _ protocol.Bot) bool {
			return s.ID == busySched.ID
		},
		Deliver: func(_ context.Context, req DeliveryRequest) error {
			mu.Lock()
			deliveredReqs = append(deliveredReqs, req)
			mu.Unlock()
			select {
			case deliverStart <- struct{}{}:
			default:
			}
			<-deliverRelease
			return nil
		},
	}, withLocation(shanghai), WithClock(func() time.Time { return now }))

	// 1. 扫描到期任务：busySched 跳过重叠周期并顺延，rotSched 换代投递；投递期间重复扫描被 firing 拦截
	sched.CheckDue(context.Background())
	<-deliverStart
	if !sched.isFiring(rotSched.ID) {
		t.Fatalf("rotSched 投递期间应处于 firing 集合中")
	}
	// 并发重入 CheckDue 与 RunNow 不应二次触发
	sched.CheckDue(context.Background())
	if err := sched.RunNow(context.Background(), rotSched.ID); err != nil {
		t.Fatalf("RunNow 忽略 firing 中任务不应报错: %v", err)
	}
	close(deliverRelease)
	sched.Wait()

	mu.Lock()
	reqCount := len(deliveredReqs)
	firstReq := deliveredReqs[0]
	mu.Unlock()
	if reqCount != 1 {
		t.Fatalf("应仅投递 1 次（防重入），实际: %d", reqCount)
	}
	if !firstReq.Rotated || firstReq.PreviousThreadID != rotSched.ThreadID || firstReq.ThreadID != "" || firstReq.Schedule.SessionRuns != 1 {
		t.Fatalf("换代投递参数异常: %+v", firstReq)
	}
	if !strings.Contains(firstReq.Message, "巡检 B") {
		t.Fatalf("换代首轮应包含完整指令: %s", firstReq.Message)
	}
	if len(st.LoadThreads()) != 1 || st.LoadThreads()[0].ID != rotSched.ThreadID {
		t.Fatalf("调度器只负责下发换代请求，旧话题由 engine 在停止旧终端后关闭")
	}
	// 验证 busySched 未累加 fireCount 且已顺延到 09:01
	var gotBusy protocol.BotSchedule
	for _, item := range st.LoadSchedules() {
		if item.ID == busySched.ID {
			gotBusy = item
		}
	}
	if gotBusy.FireCount != 0 || gotBusy.NextFireAt == nil || !gotBusy.NextFireAt.Time.Equal(now.Add(time.Minute)) {
		t.Fatalf("重叠周期跳过状态异常: %+v", gotBusy)
	}

	// 2. 投递期间被暂停：generations 递增，投递完成后丢弃结果并停掉孤立会话
	inFlightStart := make(chan struct{})
	inFlightDone := make(chan struct{})
	var stopCalls atomic.Int32
	var refreshCalls atomic.Int32

	sched2 := NewScheduler(st, Hooks{
		Deliver: func(_ context.Context, _ DeliveryRequest) error {
			close(inFlightStart)
			<-inFlightDone
			return nil
		},
		StopSession: func(_ protocol.BotSchedule, _ protocol.Bot, forget bool) {
			if !forget {
				stopCalls.Add(1)
			}
		},
		OnRefreshState: func(_ string) {
			refreshCalls.Add(1)
		},
	}, withLocation(shanghai), WithClock(func() time.Time { return now }))

	if err := sched2.RunNow(context.Background(), rotSched.ID); err != nil {
		t.Fatalf("手动触发失败: %v", err)
	}
	<-inFlightStart
	genBefore := sched2.generation(rotSched.ID)
	if _, err := sched2.ToggleEnabled(rotSched.ID); err != nil {
		t.Fatalf("暂停任务失败: %v", err)
	}
	if sched2.generation(rotSched.ID) != genBefore+1 {
		t.Fatalf("暂停任务后投递代次应递增")
	}
	close(inFlightDone)
	sched2.Wait()

	if refreshCalls.Load() != 0 {
		t.Fatalf("代次失效的在途投递应被丢弃，不应刷新状态")
	}
	// ToggleEnabled 调一次 StopSession + 在途完成后检测到代次失效再停一次，均不应作废会话记录
	if stopCalls.Load() < 2 {
		t.Fatalf("投递期间暂停并送达后应停止独立会话，实际调用次数: %d", stopCalls.Load())
	}
}

func TestSchedulerDeliveryFailureDedupAndReconcile(t *testing.T) {
	st, bot := newScheduleFixture(t)
	shanghai := loadLocation(t, "Asia/Shanghai")
	now := time.Date(2026, 12, 4, 9, 0, 0, 0, shanghai)
	nowTS := protocol.NewTimestamp(now)
	expr := "* * * * *"

	item := protocol.BotSchedule{
		ID:          "sched-fail-0001",
		BotID:       bot.ID,
		Name:        "失败测试",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:      "检查日志",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(now.Add(-time.Minute)),
		NextFireAt:  &nowTS,
	}
	if err := st.UpsertSchedule(item); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}

	curNow := now
	var notifyCount atomic.Int32
	var clearActiveCount atomic.Int32
	var stoppedDeleted atomic.Int32

	sched := NewScheduler(st, Hooks{
		Deliver: func(_ context.Context, _ DeliveryRequest) error {
			return errors.New("连接超时")
		},
		ClearActive: func(_ protocol.BotSchedule, _ protocol.Bot) {
			clearActiveCount.Add(1)
		},
		OnNotify: func(_ protocol.Bot, kind protocol.BotNotificationKind) {
			if kind.Kind == protocol.NotifyKindScheduleFailed {
				notifyCount.Add(1)
			}
		},
		StopSession: func(_ protocol.BotSchedule, _ protocol.Bot, forget bool) {
			if forget {
				stoppedDeleted.Add(1)
			}
		},
	}, withLocation(shanghai), WithClock(func() time.Time { return curNow }))

	// 第一次失败：告警 1 次，SessionRuns 归零
	sched.CheckDue(context.Background())
	sched.Wait()
	if notifyCount.Load() != 1 || clearActiveCount.Load() != 1 {
		t.Fatalf("首次失败应告警 1 次并清理活跃态: notify=%d clear=%d", notifyCount.Load(), clearActiveCount.Load())
	}
	saved := st.LoadSchedules()[0]
	if saved.SessionRuns != 0 || saved.LastStatus == nil || saved.LastStatus.Type != protocol.ScheduleRunFailed {
		t.Fatalf("失败后应重置 SessionRuns=0 并记录失败状态: %+v", saved)
	}

	// 推进 1 分钟后再次同错失败：去重不重复告警
	curNow = curNow.Add(time.Minute)
	sched.CheckDue(context.Background())
	sched.Wait()
	if notifyCount.Load() != 1 {
		t.Fatalf("连续相同失败应去重，实际告警次数: %d", notifyCount.Load())
	}

	// 外部删除任务：ReconcileExternalDeactivations 应触发停会话（forgetConversation=true）并递增代次
	prev := st.LoadSchedules()
	sched.ReconcileExternalDeactivations(prev, nil)
	if stoppedDeleted.Load() != 1 {
		t.Fatalf("外部删除任务后应停掉并作废会话，实际: %d", stoppedDeleted.Load())
	}
}

func TestDeliveryThreadRequiresIsolatedSessionMode(t *testing.T) {
	shanghai := loadLocation(t, "Asia/Shanghai")
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, shanghai)
	delay := 600
	if _, err := BuildNewSchedule(CreateParams{
		BotID: "bot-a", Name: "一次性", Prompt: "test", DelaySeconds: &delay, DeliveryThreadID: "t-1",
	}, now, shanghai); !errors.Is(err, ErrInvalidSchedule) || !strings.Contains(err.Error(), "仅独立后台会话") {
		t.Fatalf("once 默认 main 传 delivery_thread 应被拒，实际 err=%v", err)
	}
	cronExpr := "0 9 * * *"
	isolated, err := BuildNewSchedule(CreateParams{
		BotID: "bot-a", Name: "周期", Prompt: "test", Cron: &cronExpr, DeliveryThreadID: "t-1",
	}, now, shanghai)
	if err != nil || isolated.DeliveryThreadID != "t-1" {
		t.Fatalf("isolated 应支持 delivery_thread: sched=%+v err=%v", isolated, err)
	}
	mainMode := protocol.ScheduleSessionMain
	onceMain, err := BuildNewSchedule(CreateParams{
		BotID: "bot-a", Name: "主会话", Prompt: "test", DelaySeconds: &delay, SessionMode: &mainMode,
	}, now, shanghai)
	if err != nil {
		t.Fatalf("创建 main 任务失败: %v", err)
	}
	target := "t-1"
	if _, err := ApplyUpdate(onceMain, UpdateParams{DeliveryThreadID: &target}, now, shanghai); !errors.Is(err, ErrInvalidSchedule) || !strings.Contains(err.Error(), "仅独立后台会话") {
		t.Fatalf("main 任务 update 设置 delivery_thread 应被拒，实际 err=%v", err)
	}
	empty := ""
	if updated, err := ApplyUpdate(onceMain, UpdateParams{DeliveryThreadID: &empty}, now, shanghai); err != nil || updated.DeliveryThreadID != "" {
		t.Fatalf("main 任务应允许清空 delivery_thread: updated=%+v err=%v", updated, err)
	}
}

func TestBuildAndUpdateScheduleValidationAndMissingBotAutoDisable(t *testing.T) {
	shanghai := loadLocation(t, "Asia/Shanghai")
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, shanghai)

	// 1. 三选一冲突或缺失均报错
	if _, err := BuildNewSchedule(CreateParams{BotID: "bot-a", Name: "坏任务", Prompt: "test"}, now, shanghai); !errors.Is(err, ErrInvalidSchedule) {
		t.Fatalf("缺少触发规则应返回 ErrInvalidSchedule，实际: %v", err)
	}
	cronExpr := "0 9 * * 1-5"
	delay := 600
	if _, err := BuildNewSchedule(CreateParams{BotID: "bot-a", Name: "坏任务", Prompt: "test", Cron: &cronExpr, DelaySeconds: &delay}, now, shanghai); !errors.Is(err, ErrInvalidSchedule) {
		t.Fatalf("同时指定 cron 和 delaySeconds 应返回 ErrInvalidSchedule，实际: %v", err)
	}

	// 2. 正常创建 cron（默认 isolated）与 delaySeconds（默认 main）与 fireAt
	maxRuns := 5
	cronSched, err := BuildNewSchedule(CreateParams{
		BotID:   "bot-a",
		Name:    "工作日早报",
		Prompt:  "整理日程",
		Cron:    &cronExpr,
		MaxRuns: &maxRuns,
	}, now, shanghai)
	if err != nil {
		t.Fatalf("创建 cron 任务失败: %v", err)
	}
	wantMonday := time.Date(2026, 12, 7, 9, 0, 0, 0, shanghai)
	if cronSched.SessionMode != protocol.ScheduleSessionIsolated || cronSched.NextFireAt == nil || !cronSched.NextFireAt.Time.Equal(wantMonday) {
		t.Fatalf("cron 任务默认值或下次触发时间不符: %+v", cronSched)
	}

	onceSched, err := BuildNewSchedule(CreateParams{
		BotID:        "bot-a",
		Name:         "十分钟提醒",
		Prompt:       "提醒喝水",
		DelaySeconds: &delay,
	}, now, shanghai)
	if err != nil {
		t.Fatalf("创建 delaySeconds 任务失败: %v", err)
	}
	if onceSched.SessionMode != protocol.ScheduleSessionMain || onceSched.NextFireAt == nil || !onceSched.NextFireAt.Time.Equal(now.Add(10*time.Minute)) {
		t.Fatalf("一次性任务默认值或触发时间不符: %+v", onceSched)
	}

	fireAtStr := "2026-12-05T09:00:00+08:00"
	fireAtSched, err := BuildNewSchedule(CreateParams{
		BotID:  "bot-a",
		Name:   "定点提醒",
		Prompt: "发周报",
		FireAt: &fireAtStr,
	}, now, shanghai)
	if err != nil || fireAtSched.NextFireAt == nil || !fireAtSched.NextFireAt.Time.Equal(time.Date(2026, 12, 5, 9, 0, 0, 0, shanghai)) {
		t.Fatalf("fireAt 解析异常: sched=%+v err=%v", fireAtSched, err)
	}

	// 3. 暂停再重新启用并修改 cron：重算 nextFireAt 且保留原 sessionMode
	disabled := false
	paused, err := ApplyUpdate(cronSched, UpdateParams{Enabled: &disabled}, now, shanghai)
	if err != nil || paused.Enabled || paused.NextFireAt != nil {
		t.Fatalf("暂停失败: %+v err=%v", paused, err)
	}
	enabled := true
	newCron := "30 8 * * *"
	later := time.Date(2026, 12, 7, 10, 0, 0, 0, shanghai)
	resumed, err := ApplyUpdate(paused, UpdateParams{Cron: &newCron, Enabled: &enabled}, later, shanghai)
	if err != nil || !resumed.Enabled || resumed.SessionMode != protocol.ScheduleSessionIsolated || !resumed.NextFireAt.Time.Equal(time.Date(2026, 12, 8, 8, 30, 0, 0, shanghai)) {
		t.Fatalf("重新启用并改 cron 异常: %+v err=%v", resumed, err)
	}

	// 4. 目标 Bot 不存在时，Scheduler.CheckDue 自动暂停并记录失败状态
	st := mustOpenTestStore(t, t.TempDir())
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	dueTS := protocol.NewTimestamp(now)
	if err := st.UpsertBot(protocol.Bot{ID: "bot-missing", Name: "Missing"}); err != nil {
		t.Fatalf("写入缺失 Bot 失败: %v", err)
	}
	orphan := protocol.BotSchedule{
		ID:          "sched-orphan-0001",
		BotID:       "bot-missing",
		Name:        "孤儿任务",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &newCron},
		Prompt:      "巡检",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(now.Add(-time.Minute)),
		NextFireAt:  &dueTS,
	}
	if err := st.CreateSchedule(orphan); err != nil {
		t.Fatalf("写入孤儿任务失败: %v", err)
	}
	execScheduleTestSQL(t, st.RootDir(), `DELETE FROM bots WHERE id='bot-missing'`)
	scheduler := NewScheduler(st, Hooks{}, withLocation(shanghai), WithClock(func() time.Time { return now }), WithCheckInterval(10*time.Millisecond))
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		scheduler.Run(ctx)
		close(done)
	}()
	time.Sleep(30 * time.Millisecond)
	cancel()
	<-done
	scheduler.Wait()

	got := st.LoadSchedules()[0]
	if got.Enabled || got.NextFireAt != nil || got.LastStatus == nil || got.LastStatus.Type != protocol.ScheduleRunFailed {
		t.Fatalf("目标 Bot 缺失时应自动暂停并写失败状态: %+v", got)
	}
}

func TestCronNextFireTimeDSTFallBackDoesNotJumpBackwards(t *testing.T) {
	ny := loadLocation(t, "America/New_York")
	expr, err := parseCron("* * * * *")
	if err != nil {
		t.Fatalf("ParseCron 失败: %v", err)
	}
	// 2026-11-01 01:30:00 EST (-0500) 位于美国夏令时回拨后的第二个 01:xx 小时内
	// UTC 06:30:00 == 01:30:00 EST (-0500)
	after := time.Date(2026, 11, 1, 6, 30, 15, 0, time.UTC).In(ny)
	next, ok := expr.NextFireTime(after, ny)
	if !ok {
		t.Fatalf("NextFireTime 应返回有效时间")
	}
	if !next.After(after) {
		t.Fatalf("夏令时回拨期间 NextFireTime 严禁倒退: after=%v next=%v", after, next)
	}
	want := time.Date(2026, 11, 1, 6, 31, 0, 0, time.UTC).In(ny)
	if !next.Equal(want) {
		t.Fatalf("期望 %v，实际=%v", want, next)
	}
}

func TestStaleDeliveryDoesNotClearReenabledFiringOrStopNewSession(t *testing.T) {
	st, bot := newScheduleFixture(t)
	now := time.Date(2026, 12, 15, 9, 0, 0, 0, time.UTC)
	expr := "0 9 * * *"
	sched := protocol.BotSchedule{
		ID:          "sched-race-1",
		BotID:       bot.ID,
		Name:        "竞态回归",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:      "巡检",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(now.Add(-time.Hour)),
	}
	if err := st.UpsertSchedule(sched); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}

	firstEntered := make(chan struct{})
	releaseFirst := make(chan struct{})
	secondEntered := make(chan struct{})
	releaseSecond := make(chan struct{})

	var mu sync.Mutex
	deliverCalls := 0
	stopSessionCalls := 0

	scheduler := NewScheduler(st, Hooks{
		Deliver: func(_ context.Context, _ DeliveryRequest) error {
			mu.Lock()
			deliverCalls++
			call := deliverCalls
			mu.Unlock()
			if call == 1 {
				close(firstEntered)
				<-releaseFirst
			} else {
				close(secondEntered)
				<-releaseSecond
			}
			return nil
		},
		StopSession: func(_ protocol.BotSchedule, _ protocol.Bot, _ bool) {
			mu.Lock()
			stopSessionCalls++
			mu.Unlock()
		},
	}, WithClock(func() time.Time { return now }), withLocation(time.UTC))

	// 1. 触发第 1 次投递并阻塞在 Deliver 中
	if err := scheduler.RunNow(context.Background(), sched.ID); err != nil {
		t.Fatalf("第 1 次 RunNow 失败: %v", err)
	}
	<-firstEntered

	// 2. 暂停（gen++，触发 1 次 StopSession）后立即重新启用并触发第 2 次投递
	if _, err := scheduler.ToggleEnabled(sched.ID); err != nil {
		t.Fatalf("暂停失败: %v", err)
	}
	if _, err := scheduler.ToggleEnabled(sched.ID); err != nil {
		t.Fatalf("重新启用失败: %v", err)
	}
	if err := scheduler.RunNow(context.Background(), sched.ID); err != nil {
		t.Fatalf("第 2 次 RunNow 失败: %v", err)
	}
	<-secondEntered

	mu.Lock()
	stopsBeforeStaleFinish := stopSessionCalls
	mu.Unlock()

	// 3. 放行过期的第 1 次投递：不得清除第 2 次的 firing 锁，也不得再次 StopSession 误杀新会话
	close(releaseFirst)
	time.Sleep(50 * time.Millisecond)

	if !scheduler.isFiring(sched.ID) {
		t.Fatalf("过期投递收尾误删了新一轮投递的 firing 锁")
	}
	mu.Lock()
	stopsAfterStaleFinish := stopSessionCalls
	mu.Unlock()
	if stopsAfterStaleFinish != stopsBeforeStaleFinish {
		t.Fatalf("过期投递在任务已重新启用时不应调用 StopSession（before=%d after=%d）", stopsBeforeStaleFinish, stopsAfterStaleFinish)
	}

	close(releaseSecond)
	scheduler.Wait()
}

func TestDeactivateClearsSessionStatusWhenBotMissingAndUpdateDeactivatesSync(t *testing.T) {
	st, bot := newScheduleFixture(t)
	now := time.Date(2026, 12, 15, 9, 0, 0, 0, time.UTC)
	expr := "0 9 * * *"
	sched := protocol.BotSchedule{
		ID:          "sched-upd-1",
		BotID:       bot.ID,
		Name:        "同步暂停测试",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr},
		Prompt:      "巡检",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(now),
	}
	_ = st.UpsertSchedule(sched)

	stopped := 0
	clearedID := ""
	scheduler := NewScheduler(st, Hooks{
		StopSession: func(_ protocol.BotSchedule, _ protocol.Bot, _ bool) {
			stopped++
		},
		ClearSessionStatus: func(scheduleID string) {
			clearedID = scheduleID
		},
	}, WithClock(func() time.Time { return now }), withLocation(time.UTC))

	// 1. Update 由启用改为暂停应同步触发 Deactivate + StopSession
	_, err := scheduler.Update(sched.ID, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
		cur.Enabled = false
		return cur, nil
	})
	if err != nil {
		t.Fatalf("Update 失败: %v", err)
	}
	if stopped != 1 || scheduler.generation(sched.ID) != 1 {
		t.Fatalf("Update 暂停应同步递增代次并停会话: stopped=%d gen=%d", stopped, scheduler.generation(sched.ID))
	}

	// 2. 删除 Bot 后 Deactivate 应调用 ClearSessionStatus 避免状态泄漏
	_, _ = st.DeleteBotWithResult(bot.ID)
	scheduler.deactivate(sched, true)
	if clearedID != sched.ID {
		t.Fatalf("Bot 已删除时 Deactivate 应回调 ClearSessionStatus，实际=%q", clearedID)
	}
}

func TestCronNumericWeekdayStepAndConcurrentDelete(t *testing.T) {
	// 1. 旧版数字起点星期步进 1/2 应包含周日（1,3,5,7 -> 1,3,5,0），7/1 应支持周日
	expr, err := parseCron("0 9 * * 1/2")
	if err != nil {
		t.Fatalf("解析 1/2 失败: %v", err)
	}
	fri := time.Date(2026, 12, 18, 9, 0, 0, 0, time.UTC) // Friday
	next, ok := expr.NextFireTime(fri, time.UTC)
	if !ok || next.Weekday() != time.Sunday || next.Day() != 20 || next.Hour() != 9 {
		t.Fatalf("周五 09:00 之后 1/2 下次触发应为周日 12-20 09:00，实际 ok=%v next=%v (%v)", ok, next, next.Weekday())
	}
	exprSun, err := parseCron("0 9 * * 7/1")
	if err != nil {
		t.Fatalf("解析 7/1 失败: %v", err)
	}
	nextSun, ok := exprSun.NextFireTime(fri, time.UTC)
	if !ok || nextSun.Weekday() != time.Sunday {
		t.Fatalf("7/1 下次触发应为周日，实际 ok=%v next=%v", ok, nextSun)
	}

	// 2. Delete 与 Update 并发执行时不得复活已删除的定时任务
	st, bot := newScheduleFixture(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	scheduler := NewScheduler(st, Hooks{}, WithClock(func() time.Time { return now }), withLocation(time.UTC))

	for round := 0; round < 10; round++ {
		exprStr := "*/5 * * * *"
		sched := protocol.BotSchedule{
			ID:        fmt.Sprintf("sched-race-%d", round),
			BotID:     bot.ID,
			Name:      "竞态测试",
			Prompt:    "hi",
			Kind:      protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &exprStr},
			Enabled:   true,
			CreatedAt: protocol.NewTimestamp(now),
		}
		if err := st.UpsertSchedule(sched); err != nil {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		wg.Add(2)
		go func(id string) {
			defer wg.Done()
			_, _ = scheduler.Update(id, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
				cur.Prompt = "updated"
				return cur, nil
			})
		}(sched.ID)
		go func(id string) {
			defer wg.Done()
			_, _ = scheduler.Delete(id)
		}(sched.ID)
		wg.Wait()

		for _, remaining := range st.LoadSchedules() {
			if remaining.ID == sched.ID {
				t.Fatalf("第 %d 轮已删除的定时任务 %s 被并发 Update 复活", round, sched.ID)
			}
		}
	}
}
