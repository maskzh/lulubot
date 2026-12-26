package runtime

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

type fakeCall struct {
	spec CommandSpec
}

type fakeRunner struct {
	mu      sync.Mutex
	calls   []fakeCall
	handler func(ctx context.Context, spec CommandSpec) (string, error)
	stream  func(ctx context.Context, spec CommandSpec) (StreamProcess, error)
}

func (f *fakeRunner) Run(ctx context.Context, spec CommandSpec) (string, error) {
	f.mu.Lock()
	f.calls = append(f.calls, fakeCall{spec: spec})
	h := f.handler
	f.mu.Unlock()
	if h != nil {
		return h(ctx, spec)
	}
	return "", nil
}

func (f *fakeRunner) StartStream(ctx context.Context, spec CommandSpec) (StreamProcess, error) {
	f.mu.Lock()
	f.calls = append(f.calls, fakeCall{spec: spec})
	s := f.stream
	f.mu.Unlock()
	if s != nil {
		return s(ctx, spec)
	}
	return nil, io.EOF
}

func (f *fakeRunner) recordedArgs() [][]string {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([][]string, len(f.calls))
	for i, c := range f.calls {
		out[i] = append([]string(nil), c.spec.Args...)
	}
	return out
}

type fakeStreamProcess struct {
	pr   *io.PipeReader
	pw   *io.PipeWriter
	done chan struct{}
}

func newFakeStreamProcess() *fakeStreamProcess {
	pr, pw := io.Pipe()
	return &fakeStreamProcess{pr: pr, pw: pw, done: make(chan struct{})}
}

func (p *fakeStreamProcess) Stdout() io.ReadCloser { return p.pr }
func (p *fakeStreamProcess) Wait() error {
	<-p.done
	return nil
}
func (p *fakeStreamProcess) Kill() error {
	_ = p.pw.Close()
	_ = p.pr.Close()
	select {
	case <-p.done:
	default:
		close(p.done)
	}
	return nil
}

func makeFakeHC(t *testing.T, dir string) string {
	t.Helper()
	p := filepath.Join(dir, "hc")
	if err := os.WriteFile(p, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func fastTimings() *Timings {
	return &Timings{
		SessionReadyWait:       200 * time.Millisecond,
		SessionReadyPoll:       5 * time.Millisecond,
		UnreportedStartupWait:  10 * time.Millisecond,
		TrustPromptSettleDelay: 5 * time.Millisecond,
		StartingRetryTimeout:   200 * time.Millisecond,
		DeliverySampleInterval: 5 * time.Millisecond,
		StableSamplesRequired:  2,
		DeliverySamples:        5,
		InitialDeliveryAttempt: 2,
		SendNowQueueSettle:     5 * time.Millisecond,
		SendNowIdlePoll:        5 * time.Millisecond,
		SendNowIdleTimeout:     50 * time.Millisecond,
	}
}

func TestSendNowPlans(t *testing.T) {
	claude := PlanSendNow(protocol.IntegrationClaudeCode)
	if len(claude.Steps) != 2 || claude.Steps[0].Kind != SendNowStepWaitForQueue || !slices.Equal(claude.Steps[1].Keys, []string{"ctrl+enter"}) {
		t.Fatalf("Claude SendNowPlan 不符: %+v", claude)
	}
	codex := PlanSendNow(protocol.IntegrationCodex)
	if len(codex.Steps) != 2 || !slices.Equal(codex.Steps[1].Keys, []string{"esc"}) {
		t.Fatalf("Codex SendNowPlan 不符: %+v", codex)
	}
	pi := PlanSendNow(protocol.IntegrationPi)
	if len(pi.Steps) != 4 || pi.Steps[2].Kind != SendNowStepWaitUntilIdle || !slices.Equal(pi.Steps[3].Keys, []string{"enter"}) {
		t.Fatalf("Pi SendNowPlan 不符: %+v", pi)
	}
	agy := PlanSendNow(protocol.IntegrationAgy)
	if len(agy.Steps) != 0 {
		t.Fatalf("AGY SendNowPlan 应为空: %+v", agy)
	}
}

func TestServerVersionComparisonAndRestart(t *testing.T) {
	if got := ParseCLIVersion("hc v0.1.22 (darwin/arm64)"); got != "0.1.22" {
		t.Fatalf("ParseCLIVersion 异常: %q", got)
	}
	if got := ParseServerStatusVersion([]byte(`{"version":"0.1.20"}`)); got != "0.1.20" {
		t.Fatalf("ParseServerStatusVersion 异常: %q", got)
	}
	if act := DecideServerVersionAction("0.1.22", "0.1.22", nil); act != ServerActionNone {
		t.Fatalf("版本一致不应重启: %s", act)
	}
	if act := DecideServerVersionAction("0.1.20", "0.1.22", nil); act != ServerActionRestart {
		t.Fatalf("版本不一致应触发重启: %s", act)
	}
	mismatchErr := &ExecutionError{Kind: ErrKindCommandFailed, Detail: "socket is not current for core build"}
	if act := DecideServerVersionAction("", "", mismatchErr); act != ServerActionRestart {
		t.Fatalf("build mismatch 错误应触发重启: %s", act)
	}

	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	sockPath := filepath.Join(tmp, "lulubot.sock")
	if err := os.WriteFile(sockPath, []byte{}, 0o600); err != nil {
		t.Fatal(err)
	}
	fr := &fakeRunner{
		handler: func(_ context.Context, spec CommandSpec) (string, error) {
			if slices.Equal(spec.Args, []string{"server", "status", "--json"}) {
				return `{"version":"0.1.19"}`, nil
			}
			if slices.Equal(spec.Args, []string{"--version"}) {
				return "hc 0.1.22\n", nil
			}
			return "", nil
		},
	}
	rt := NewHerdrRuntime(HerdrOptions{Runner: fr, BundledHCPath: hc, SessionName: DefaultCoreSessionName})
	if action := rt.EnsureServerCurrent(context.Background(), sockPath); action != ServerActionRestart {
		t.Fatalf("期望执行重启，实际 %s", action)
	}
	args := fr.recordedArgs()
	if len(args) != 3 || !slices.Equal(args[2], []string{"server", "restart"}) {
		t.Fatalf("未调用 server restart: %v", args)
	}
}

func TestParseTerminalAndSubagentJSON(t *testing.T) {
	workingRaw := `{
		"state": "live",
		"address": "term-1",
		"turn": 3,
		"title": " 修复编译 ",
		"status_ms": 1700000000000,
		"created_ms": 1699999990000,
		"labels": {"lulubot_build": "123-456"},
		"status": {"state": "working", "msg": "跑单测", "progress": 60},
		"foreground": {"cwd": "/repo", "argv": ["/usr/bin/go", "test", "/very/long/path/to/server/internal/runtime"]}
	}`
	st := ParseTerminalRecord([]byte(workingRaw))
	if st.State != protocol.BotStateWorking || st.Turn == nil || *st.Turn != 3 || st.Progress == nil || *st.Progress != 60 {
		t.Fatalf("working 状态解析不符: %+v", st)
	}
	if st.ForegroundCommand == nil || *st.ForegroundCommand != "go test runtime" {
		t.Fatalf("foregroundCommand 摘要不符: %v", st.ForegroundCommand)
	}
	if st.BuildID == nil || *st.BuildID != "123-456" {
		t.Fatalf("BuildID 解析不符: %v", st.BuildID)
	}

	// MCP 表单提示降级为 unknown
	blockedRaw := `{"state":"live","status":{"state":"blocked","kind":"question","msg":"MCP input: elicit"}}`
	bst := ParseTerminalRecord([]byte(blockedRaw))
	if bst.State != protocol.BotStateBlocked || bst.Blocked == nil || bst.Blocked.Kind != "unknown" {
		t.Fatalf("MCP 表单阻塞应降级为 unknown: %+v", bst)
	}

	// error 状态映射为 idle + ErrorMessage
	errRaw := `{"state":"live","status":{"state":"error","msg":"quota exceeded"}}`
	est := ParseTerminalRecord([]byte(errRaw))
	if est.State != protocol.BotStateIdle || est.ErrorMessage == nil || *est.ErrorMessage != "quota exceeded" {
		t.Fatalf("error 状态解析异常: %+v", est)
	}

	// 子代理列表解析
	listRaw := `{"terminals":[{"name":"sub-fix-1a2b","state":"live","cwd":"/repo","turn":2,"labels":{"lulubot_agent":"claude-code","lulubot_parent":"bot-lulu"},"status":{"state":"idle"}}]}`
	subs := ParseSubagentList([]byte(listRaw), "")
	if len(subs) != 1 || subs[0].Name != "sub-fix-1a2b" || subs[0].AgentID != "claude-code" || !subs[0].IsLive {
		t.Fatalf("ParseSubagentList 异常: %+v", subs)
	}
}

func TestDispatchInitialTaskAndFollowEvents(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	var mu sync.Mutex
	sendCalls := 0
	getCalls := 0

	streamProc := newFakeStreamProcess()
	fr := &fakeRunner{
		handler: func(_ context.Context, spec CommandSpec) (string, error) {
			if spec.ExtraEnv["HC_SESSION"] != "lulubot-test" {
				t.Errorf("HC_SESSION 未透传: %+v", spec.ExtraEnv)
			}
			switch spec.Args[0] {
			case "send":
				mu.Lock()
				sendCalls++
				c := sendCalls
				mu.Unlock()
				if c == 1 {
					return "", &ExecutionError{Kind: ErrKindCommandFailed, Detail: "terminal is still starting"}
				}
				return `{"turn":1,"status":"idle"}`, nil
			case "get":
				mu.Lock()
				getCalls++
				c := getCalls
				mu.Unlock()
				if c <= 1 {
					return `{"state":"live","turn":1,"status":{"state":"idle"}}`, nil
				}
				return `{"state":"live","turn":1,"status":{"state":"working"}}`, nil
			case "read":
				return "ready>", nil
			case "wait":
				return `{"reason":"idle"}`, nil
			default:
				return "", nil
			}
		},
		stream: func(_ context.Context, spec CommandSpec) (StreamProcess, error) {
			if !slices.Equal(spec.Args, []string{"events", "--json", "--label", TerminalLabel}) {
				t.Errorf("events 参数不符: %v", spec.Args)
			}
			go func() {
				_, _ = io.WriteString(streamProc.pw, `{"params":{"type":"status","terminal":{"name":"bot-lulu"}}}`+"\n")
				_, _ = io.WriteString(streamProc.pw, `{"type":"title","name":"bot-lulu","data":{"title":" 梳理架构 "}}`+"\n")
				_ = streamProc.pw.Close()
				close(streamProc.done)
			}()
			return streamProc, nil
		},
	}

	rt := NewHerdrRuntime(HerdrOptions{
		Runner:        fr,
		BundledHCPath: hc,
		SessionName:   "lulubot-test",
		Timings:       fastTimings(),
	})

	// 投递初始任务：首次返回 is still starting 后自动重试，随后通过 working 状态确认接收
	turn, err := rt.DispatchInitialTask(context.Background(), "sub-demo-01", "hello", tmp, "Demo")
	if err != nil {
		t.Fatalf("DispatchInitialTask 失败: %v", err)
	}
	if turn == nil || *turn != 1 {
		t.Fatalf("期望返回 turn=1，实际 %v", turn)
	}

	// WaitTerminal / WaitChildren
	waitOut, err := rt.WaitTerminal(context.Background(), "sub-demo-01", 10)
	if err != nil || !strings.Contains(waitOut, `"idle"`) {
		t.Fatalf("WaitTerminal 异常: out=%q err=%v", waitOut, err)
	}

	// FollowEvents 事件流解析
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	evCh, err := rt.FollowEvents(ctx)
	if err != nil {
		t.Fatalf("FollowEvents 启动失败: %v", err)
	}
	var events []HerdrEvent
	for ev := range evCh {
		events = append(events, ev)
	}
	if len(events) != 2 {
		t.Fatalf("期望收到 2 条事件，实际 %d: %+v", len(events), events)
	}
	if events[0].Terminal != "bot-lulu" || events[1].Type != "title" || events[1].Title != "梳理架构" {
		t.Fatalf("事件内容解析异常: %+v", events)
	}
}

func TestListStatusesUsageAndRex(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	fakeAgy := filepath.Join(tmp, "agy")
	if err := os.WriteFile(fakeAgy, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	fr := &fakeRunner{
		handler: func(_ context.Context, spec CommandSpec) (string, error) {
			if spec.Executable == fakeAgy {
				return `{"command":{"data":{"groups":[{"name":"Gemini","description":"Gemini 3 Pro","buckets":[{"window":"5h","remaining_fraction":0.25,"reset_time":"2026-12-16T00:00:00Z"},{"window":"weekly","remaining_fraction":0.6,"reset_time":"2026-12-20T00:00:00Z"}]}]}}}`, nil
			}
			if len(spec.Args) >= 2 && spec.Args[0] == "get" {
				if spec.Args[1] == "bot-a" {
					return `{"state":"live","status":{"state":"idle"}}`, nil
				}
				return `{"state":"live","status":{"state":"working"}}`, nil
			}
			return "", nil
		},
	}
	rt := NewHerdrRuntime(HerdrOptions{Runner: fr, BundledHCPath: hc, SessionName: DefaultCoreSessionName, Timings: fastTimings()})

	bots := []protocol.Bot{{ID: "b1", Name: "A", HerdrSessionName: "bot-a"}}
	statuses := rt.ListBotStatuses(context.Background(), bots)
	if statuses["b1"].State != protocol.BotStateIdle {
		t.Fatalf("ListBotStatuses 异常: %+v", statuses)
	}

	scheds := []protocol.BotSchedule{
		{ID: "s1", BotID: "b1", SessionMode: protocol.ScheduleSessionIsolated},
		{ID: "s2", BotID: "b1", SessionMode: protocol.ScheduleSessionMain},
	}
	schedStatuses := rt.ListScheduleSessionStatuses(context.Background(), bots, scheds)
	if len(schedStatuses) != 1 || schedStatuses["s1"].State != protocol.BotStateWorking {
		t.Fatalf("ListScheduleSessionStatuses 异常: %+v", schedStatuses)
	}

	usage := rt.FetchAgyUsage(context.Background(), fakeAgy, "Gemini 3 Pro")
	if usage == nil || usage.FiveHourUsedPercent == nil || *usage.FiveHourUsedPercent != 75 || usage.SevenDayUsedPercent == nil || *usage.SevenDayUsedPercent != 40 {
		t.Fatalf("FetchAgyUsage 解析异常: %+v", usage)
	}

	// 验证 Rex 探测与 open_in_rex 请求构造
	appsDir := filepath.Join(tmp, "Applications")
	rexCLI := filepath.Join(appsDir, RexAppBundleName, RexCLIRelativePath)
	if err := os.MkdirAll(filepath.Dir(rexCLI), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rexCLI, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	rex := NewRexLauncher(appsDir)
	rex.goos = darwinGOOS
	if !rex.IsInstalledOnHost() {
		t.Fatal("已安装 Rex.app 时 IsInstalledOnHost 应返回 true")
	}
	rex.goos = "linux"
	if rex.IsInstalledOnHost() {
		t.Fatal("非 macOS 平台 IsInstalledOnHost 应返回 false")
	}
	req := BuildOpenInRexRequest("req-1", bots[0], "sub-fix-01")
	if req.Action != OpenInRexAction || req.Arguments[OpenInRexSubagentArg] != "sub-fix-01" || req.BotID == nil || *req.BotID != "b1" {
		t.Fatalf("BuildOpenInRexRequest 结果异常: %+v", req)
	}

	// 验证子代理名称生成长度与字符合法性
	subName := MakeSubagentTerminalName("My.Feature Branch / Very Long Task Name", "AB12")
	if len(subName) > maxSubagentTerminalNameLen || !strings.HasPrefix(subName, "sub-") || !strings.HasSuffix(subName, "-ab12") {
		t.Fatalf("MakeSubagentTerminalName 不合法: %q", subName)
	}

	// 验证 CoreSessionName 按 LULUBOT_HOME 隔离
	if got := CoreSessionName(map[string]string{}); got != DefaultCoreSessionName {
		t.Fatalf("默认 HC_SESSION 应为 %q，实际 %q", DefaultCoreSessionName, got)
	}
	if got := CoreSessionName(map[string]string{"LULUBOT_HOME": "/tmp/custom"}); !strings.HasPrefix(got, "lulubot-") || len(got) != len("lulubot-")+8 {
		t.Fatalf("隔离 HC_SESSION 格式异常: %q", got)
	}
}

func TestEnsureSessionTrustConfirmAndSendNow(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	var mu sync.Mutex
	getStep := 0
	var keysSent [][]string

	fr := &fakeRunner{
		handler: func(_ context.Context, spec CommandSpec) (string, error) {
			switch spec.Args[0] {
			case "get":
				if len(spec.Args) > 1 && spec.Args[1] == "sub-fb-01" {
					return `{"state":"finished"}`, nil
				}
				mu.Lock()
				getStep++
				step := getStep
				mu.Unlock()
				switch step {
				case 1:
					return `{"state":"finished"}`, nil
				case 2:
					return `{"state":"live","status":{"state":"blocked","kind":"permission","msg":"Do you trust this folder?"}}`, nil
				default:
					return `{"state":"live","status":{"state":"idle"}}`, nil
				}
			case "keys":
				mu.Lock()
				keysSent = append(keysSent, append([]string(nil), spec.Args[2:]...))
				mu.Unlock()
				return "", nil
			case "run":
				if slices.Contains(spec.Args, "--parent") {
					return "", &ExecutionError{Kind: ErrKindCommandFailed, Detail: "parent not found"}
				}
				return "", nil
			default:
				return "", nil
			}
		},
	}

	ended := ""
	rt := NewHerdrRuntime(HerdrOptions{
		Runner:        fr,
		BundledHCPath: hc,
		SessionName:   DefaultCoreSessionName,
		Timings:       fastTimings(),
		OnAutoConfirmEnded: func(name string) {
			ended = name
		},
	})
	bot := protocol.Bot{ID: "b1", Name: "Claude", WorkspacePath: tmp, HerdrSessionName: "bot-claude"}
	started, err := rt.EnsureSession(context.Background(), bot, []string{"claude"}, adapter.StartupTrustPromptFor(protocol.IntegrationClaudeCode), "build-1")
	if err != nil || !started {
		t.Fatalf("EnsureSession 失败: started=%v err=%v", started, err)
	}
	if ended != "bot-claude" {
		t.Fatalf("OnAutoConfirmEnded 未触发: %q", ended)
	}
	if len(keysSent) == 0 || !slices.Equal(keysSent[0], []string{"down", "enter"}) {
		t.Fatalf("目录信任自动确认按键不符: %v", keysSent)
	}

	// SendNow（Pi 策略：esc -> waitUntilIdle -> enter）
	keysSent = nil
	rt.SendNow(context.Background(), bot, protocol.IntegrationPi)
	if len(keysSent) != 2 || !slices.Equal(keysSent[0], []string{"esc"}) || !slices.Equal(keysSent[1], []string{"enter"}) {
		t.Fatalf("Pi SendNow 补键序列不符: %v", keysSent)
	}

	// StartSubagent 父会话不存在时自动回退到 --no-parent
	if err := rt.StartSubagent(context.Background(), "sub-fb-01", tmp, "bot-missing", "codex", []string{"codex"}, nil); err != nil {
		t.Fatalf("StartSubagent 回退 --no-parent 失败: %v", err)
	}
}

type oversizedStreamProcess struct {
	stdout io.ReadCloser
	killed chan struct{}
	once   sync.Once
}

func (p *oversizedStreamProcess) Stdout() io.ReadCloser { return p.stdout }
func (p *oversizedStreamProcess) Kill() error {
	p.once.Do(func() { close(p.killed) })
	return nil
}
func (p *oversizedStreamProcess) Wait() error {
	<-p.killed
	return nil
}

func TestSubscribeEventsKillsProcessOnOversizedLine(t *testing.T) {
	pr, pw := io.Pipe()
	proc := &oversizedStreamProcess{
		stdout: pr,
		killed: make(chan struct{}),
	}
	go func() {
		// 写入超过 eventScannerMaxBytes（4 MiB）的单行且保持进程存活不关闭 stdout
		chunk := bytes.Repeat([]byte("a"), 64*1024)
		for i := 0; i < 70; i++ {
			if _, err := pw.Write(chunk); err != nil {
				return
			}
		}
		_, _ = pw.Write([]byte("\n"))
		<-proc.killed
		_ = pw.Close()
	}()

	tmp := t.TempDir()
	hc := filepath.Join(tmp, "hc")
	_ = os.WriteFile(hc, []byte("#!/bin/sh\n"), 0o755)

	rt := NewHerdrRuntime(HerdrOptions{
		Runner: &fakeRunner{
			stream: func(context.Context, CommandSpec) (StreamProcess, error) {
				return proc, nil
			},
		},
		BundledHCPath: hc,
		SessionName:   DefaultCoreSessionName,
	})
	ch, err := rt.FollowEvents(context.Background())
	if err != nil {
		t.Fatalf("FollowEvents 失败: %v", err)
	}
	select {
	case _, open := <-ch:
		if open {
			t.Fatalf("超长行后事件通道应关闭以触发重连")
		}
	case <-time.After(2 * time.Second):
		_ = proc.Kill()
		t.Fatalf("超长行触发扫描退出后事件通道卡住未关闭")
	}
}

func envMap(entries []string) map[string]string {
	out := make(map[string]string, len(entries))
	for _, entry := range entries {
		if k, v, ok := strings.Cut(entry, "="); ok {
			out[k] = v
		}
	}
	return out
}

func TestBuildProcessEnvStripsPollutedKeys(t *testing.T) {
	t.Setenv("CLAUDECODE", "1")
	t.Setenv("ANTIGRAVITY_FOO", "1")
	t.Setenv("CLAUDE_CODE_ENTRYPOINT", "cli")
	t.Setenv("CODEX_HOME", "/tmp/codex")
	t.Setenv("LULUBOT_BOT_ID", "bot-1")
	t.Setenv("LULUBOT_SESSION_KEY", "secret")
	t.Setenv("LULUBOT_HOME", "/tmp/lulubot-dev")

	env := envMap(buildProcessEnv(map[string]string{
		"HC_SESSION":   "lulubot",
		"LULUBOT_HOME": "/tmp/lulubot-dev",
	}))
	for _, key := range []string{"CLAUDECODE", "ANTIGRAVITY_FOO", "CLAUDE_CODE_ENTRYPOINT", "CODEX_HOME", "LULUBOT_BOT_ID", "LULUBOT_SESSION_KEY"} {
		if _, ok := env[key]; ok {
			t.Fatalf("污染变量 %s 应被剥离", key)
		}
	}
	// 显式传入的 ExtraEnv 照常生效
	if env["HC_SESSION"] != "lulubot" {
		t.Fatalf("显式 HC_SESSION 未保留: %q", env["HC_SESSION"])
	}
	if env["LULUBOT_HOME"] != "/tmp/lulubot-dev" {
		t.Fatalf("LULUBOT_HOME 未保留: %q", env["LULUBOT_HOME"])
	}
}

func TestSanitizeServerProcessEnv(t *testing.T) {
	t.Setenv("CLAUDECODE", "1")
	t.Setenv("HC_SESSION", "lulubot")
	t.Setenv("ANTIGRAVITY_FOO", "1")
	t.Setenv("CLAUDE_CODE_ENTRYPOINT", "cli")
	t.Setenv("CODEX_SANDBOX", "1")
	t.Setenv("LULUBOT_BOT_ID", "bot-1")
	t.Setenv("LULUBOT_SESSION_KEY", "secret")
	t.Setenv("LULUBOT_HOME", "/tmp/lulubot-dev")
	t.Setenv("LULUBOT_KEEP_FLAG", "1")

	SanitizeServerProcessEnv()

	for _, key := range []string{"CLAUDECODE", "HC_SESSION", "ANTIGRAVITY_FOO", "CLAUDE_CODE_ENTRYPOINT", "CODEX_SANDBOX", "LULUBOT_BOT_ID", "LULUBOT_SESSION_KEY"} {
		if v, ok := os.LookupEnv(key); ok {
			t.Fatalf("污染变量 %s 应被清理，但仍为 %q", key, v)
		}
	}
	if v := os.Getenv("LULUBOT_HOME"); v != "/tmp/lulubot-dev" {
		t.Fatalf("LULUBOT_HOME 应保留，实际 %q", v)
	}
	if v := os.Getenv("LULUBOT_KEEP_FLAG"); v != "1" {
		t.Fatalf("普通变量应保留，实际 %q", v)
	}
}

func TestStopTerminalReturnsErrorAndRechecksTerminal(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	var mu sync.Mutex
	var calls [][]string
	killFail := false
	rmFail := false
	lsOut := `{"terminals":[]}`
	lsFail := false
	fr := &fakeRunner{handler: func(_ context.Context, spec CommandSpec) (string, error) {
		mu.Lock()
		calls = append(calls, append([]string(nil), spec.Args...))
		mu.Unlock()
		switch spec.Args[0] {
		case "kill":
			if killFail {
				return "", errors.New("kill failed")
			}
			return "", nil
		case "rm":
			if rmFail {
				return "", errors.New("rm failed")
			}
			return "", nil
		case "ls":
			if lsFail {
				return "", errors.New("ls failed")
			}
			return lsOut, nil
		}
		return "", nil
	}}
	rt := NewHerdrRuntime(HerdrOptions{Runner: fr, BundledHCPath: hc, SessionName: "test-stop"})
	reset := func() {
		mu.Lock()
		calls = nil
		mu.Unlock()
	}
	hasCall := func(name string) bool {
		mu.Lock()
		defer mu.Unlock()
		for _, c := range calls {
			if len(c) > 0 && c[0] == name {
				return true
			}
		}
		return false
	}

	// 1. kill 失败且 ls 复核终端仍存活：返回错误且不继续 rm
	killFail, rmFail, lsFail = true, false, false
	lsOut = `{"terminals":[{"name":"term-1","state":"live"}]}`
	reset()
	if err := rt.StopTerminal(context.Background(), "term-1"); err == nil {
		t.Fatalf("kill 失败且终端仍存活时应返回错误")
	}
	if hasCall("rm") {
		t.Fatalf("kill 失败且终端仍存活时不应继续执行 rm")
	}
	if !hasCall("ls") {
		t.Fatalf("kill 失败时应通过 hc ls 复核终端是否仍存在")
	}

	// 2. kill 失败但 ls 复核终端已不存在：视为已停止，rm 成功即返回 nil
	killFail, rmFail, lsFail = true, false, false
	lsOut = `{"terminals":[]}`
	reset()
	if err := rt.StopTerminal(context.Background(), "term-1"); err != nil {
		t.Fatalf("kill 失败但终端已不存在时应视为已停止: %v", err)
	}

	// 3. kill 成功、rm 失败且 ls 记录仍存在：返回错误
	killFail, rmFail, lsFail = false, true, false
	lsOut = `{"terminals":[{"name":"term-1","state":"finished"}]}`
	reset()
	if err := rt.StopTerminal(context.Background(), "term-1"); err == nil {
		t.Fatalf("rm 失败且终端记录仍存在时应返回错误")
	}

	// 4. rm 失败但 ls 复核记录已不存在：视为清理完成
	killFail, rmFail, lsFail = false, true, false
	lsOut = `{"terminals":[]}`
	reset()
	if err := rt.StopTerminal(context.Background(), "term-1"); err != nil {
		t.Fatalf("rm 失败但终端记录已不存在时应视为已清理: %v", err)
	}

	// 5. kill 失败且 ls 复核本身失败：返回错误供调用方重试
	killFail, rmFail, lsFail = true, false, true
	reset()
	if err := rt.StopTerminal(context.Background(), "term-1"); err == nil {
		t.Fatalf("kill 失败且复核失败时应返回错误")
	}

	// 6. ls 返回不可信结果（{} / 缺字段 / null / 未知状态）不得误判终端已消失，且错误包含原命令错误与复核原因
	untrusted := []string{
		`{}`,
		`{"other":true}`,
		`{"terminals":null}`,
		`{"terminals":[{"name":"term-1","state":"unknown-state"}]}`,
		`{"terminals":[{"state":"live"}]}`,
	}
	for _, out := range untrusted {
		killFail, rmFail, lsFail = true, false, false
		lsOut = out
		reset()
		err := rt.StopTerminal(context.Background(), "term-1")
		if err == nil {
			t.Fatalf("ls 响应 %s 不可信时 kill 失败不应视为停止成功", out)
		}
		if !strings.Contains(err.Error(), "kill failed") || !strings.Contains(err.Error(), "复核") {
			t.Fatalf("错误应包含原命令错误与复核原因，实际: %v", err)
		}
		// rm 失败时同样必须拒绝不可信 ls 输出
		killFail, rmFail, lsFail = false, true, false
		reset()
		err = rt.StopTerminal(context.Background(), "term-1")
		if err == nil {
			t.Fatalf("ls 响应 %s 不可信时 rm 失败不应视为清理完成", out)
		}
		if !strings.Contains(err.Error(), "rm failed") || !strings.Contains(err.Error(), "复核") {
			t.Fatalf("rm 失败错误应包含原命令错误与复核原因，实际: %v", err)
		}
	}
}

func TestParseSubagentListCheckedRejectsIncompleteResponses(t *testing.T) {
	invalid := []string{
		`{}`,
		`{"terminals":null}`,
		`{"terminals":[{"name":"sub-1","state":"bogus"}]}`,
		`{"terminals":[{"state":"live"}]}`,
		`not-json`,
	}
	for _, raw := range invalid {
		if _, err := ParseSubagentListChecked([]byte(raw), "parent-1"); err == nil {
			t.Fatalf("不完整或非法子代理列表应返回错误: %s", raw)
		}
	}
	items, err := ParseSubagentListChecked([]byte(`{"terminals":[{"name":"sub-1","state":"live","status":{"state":"idle"},"labels":{"parent":"parent-1","agent":"codex"}}]}`), "parent-1")
	if err != nil || len(items) != 1 || items[0].Name != "sub-1" || !items[0].IsLive {
		t.Fatalf("合法子代理列表解析异常: items=%+v err=%v", items, err)
	}
}

func TestEnsureSessionPropagatesCleanupFailures(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	bot := protocol.Bot{ID: "b1", Name: "Claude", WorkspacePath: tmp, HerdrSessionName: "term-ensure"}
	run := func(getOut, lsOut string, killErr, rmErr error) error {
		fr := &fakeRunner{handler: func(_ context.Context, spec CommandSpec) (string, error) {
			switch spec.Args[0] {
			case "get":
				return getOut, nil
			case "kill":
				return "", killErr
			case "rm":
				return "", rmErr
			case "ls":
				return lsOut, nil
			}
			return "", nil
		}}
		rt := NewHerdrRuntime(HerdrOptions{Runner: fr, BundledHCPath: hc, SessionName: "test-ensure", Timings: fastTimings()})
		_, err := rt.EnsureSession(context.Background(), bot, []string{"claude"}, nil, "new-build")
		return err
	}

	// 版本过期重启时 kill 失败且复核仍存活：EnsureSession 必须返回错误，不得继续启动
	err := run(`{"state":"live","status":{"state":"idle"},"labels":{"lulubot_build":"old-build"}}`, `{"terminals":[{"name":"term-ensure","state":"live"}]}`, errors.New("kill failed"), nil)
	if err == nil || !strings.Contains(err.Error(), "kill failed") {
		t.Fatalf("EnsureSession 重启前停止失败应返回错误，实际: %v", err)
	}

	// 终端离线时移除旧记录失败且复核记录仍存在：EnsureSession 必须返回错误
	err = run(`{"state":"finished"}`, `{"terminals":[{"name":"term-ensure","state":"finished"}]}`, nil, errors.New("rm failed"))
	if err == nil || !strings.Contains(err.Error(), "rm failed") {
		t.Fatalf("EnsureSession 清理旧记录失败应返回错误，实际: %v", err)
	}
}

func TestStartSubagentRunNotAttempted(t *testing.T) {
	tmp := t.TempDir()
	hc := makeFakeHC(t, tmp)
	// 同名终端仍存活：应在 run 前拒绝并标记未尝试
	occupied := &fakeRunner{handler: func(_ context.Context, spec CommandSpec) (string, error) {
		switch spec.Args[0] {
		case "get":
			return `{"name":"sub-occupied","state":"live","status":{"state":"idle"}}`, nil
		case "rm":
			t.Errorf("占用活跃终端时不应执行 rm")
		}
		return "", nil
	}}
	rt := NewHerdrRuntime(HerdrOptions{Runner: occupied, BundledHCPath: hc, SessionName: "test-pre", Timings: fastTimings()})
	err := rt.StartSubagent(context.Background(), "sub-occupied", tmp, "parent", "codex", []string{"codex"}, nil)
	if err == nil || !IsSubagentRunNotAttempted(err) {
		t.Fatalf("同名活跃终端占用应返回未尝试 run 错误，实际: %v", err)
	}
	if !strings.Contains(err.Error(), "占用") {
		t.Fatalf("错误应说明终端名被占用: %v", err)
	}

	// 启动前清理旧记录失败：同样属于尚未尝试 run
	rmFail := &fakeRunner{handler: func(_ context.Context, spec CommandSpec) (string, error) {
		switch spec.Args[0] {
		case "get":
			return `{"name":"sub-stale","state":"finished"}`, nil
		case "rm":
			return "", errors.New("rm failed")
		case "ls":
			return `{"terminals":[{"name":"sub-stale","state":"finished"}]}`, nil
		}
		return "", nil
	}}
	rt2 := NewHerdrRuntime(HerdrOptions{Runner: rmFail, BundledHCPath: hc, SessionName: "test-pre", Timings: fastTimings()})
	err = rt2.StartSubagent(context.Background(), "sub-stale", tmp, "parent", "codex", []string{"codex"}, nil)
	if err == nil || !IsSubagentRunNotAttempted(err) {
		t.Fatalf("启动前清理失败应返回未尝试 run 错误，实际: %v", err)
	}
}

func TestMakeSubagentTerminalNameRandomSuffixLength(t *testing.T) {
	name := MakeSubagentTerminalName("check", "")
	parts := strings.Split(name, "-")
	if len(parts) != 3 || len(parts[2]) != subagentRandomSuffixBytes*2 {
		t.Fatalf("默认随机后缀应为 %d 位十六进制，实际: %q", subagentRandomSuffixBytes*2, name)
	}
}
