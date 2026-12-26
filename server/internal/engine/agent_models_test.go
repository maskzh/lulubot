package engine

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestRefreshAgentModels_RetriesTransientFailureAndDeduplicates(t *testing.T) {
	eng, _ := newAuditEngine(t)

	// 注入自定义 Pi Agent，验证同可执行文件只探测一次且同步写入两个 Agent
	eng.doSync(func() {
		eng.agents = append(eng.agents, protocol.ExternalAgent{
			ID:          "pi-lite",
			Name:        "Pi-Lite",
			Command:     []string{"pi", "-a"},
			Integration: protocol.IntegrationPi,
		})
	})

	var agyCalls atomic.Int32
	var piCalls atomic.Int32
	var claudeCalls atomic.Int32
	var codexCalls atomic.Int32
	eng.modelRetryDelay = 15 * time.Millisecond
	eng.modelCommandRunner = func(_ context.Context, argv []string, _ time.Duration) (string, error) {
		if slices.Equal(argv, []string{"agy", "models"}) {
			if agyCalls.Add(1) == 1 {
				return "", errors.New("命令执行超时")
			}
			return "gemini-4-neon-high\tGemini 4 Neon (High)\n", nil
		}
		if slices.Equal(argv, []string{"pi", "--list-models"}) {
			piCalls.Add(1)
			return "provider model\nopenai gpt-5.4\n", nil
		}
		return "", errors.New("unexpected command")
	}
	eng.modelStdioRunner = func(_ context.Context, argv []string, _ time.Duration, interact func(stdin io.Writer, stdout io.Reader) error) error {
		if len(argv) > 0 && argv[0] == "claude" {
			if claudeCalls.Add(1) == 1 {
				return errors.New("claude 初始化临时失败")
			}
			resp := `{"type":"control_response","response":{"subtype":"success","request_id":"lulubot-init","response":{"models":[{"value":"opus","displayName":"Opus"}]}}}` + "\n"
			return interact(io.Discard, strings.NewReader(resp))
		}
		if slices.Equal(argv, []string{"codex", "app-server"}) {
			codexCalls.Add(1)
			return serveStubCodexModels(interact, `[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","displayName":"GPT-6.3 Astra","hidden":false}]`)
		}
		return errors.New("unexpected stdio command")
	}

	eng.refreshAgentModelsAsync()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		var agyLen, piLen, piLiteLen, claudeLen, codexLen int
		eng.doSync(func() {
			agyLen = len(eng.agentModels["agy"])
			piLen = len(eng.agentModels["pi"])
			piLiteLen = len(eng.agentModels["pi-lite"])
			claudeLen = len(eng.agentModels["claude-code"])
			codexLen = len(eng.agentModels["codex"])
		})
		if agyLen == 1 && piLen == 1 && piLiteLen == 1 && claudeLen == 1 && codexLen == 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	var models map[string][]protocol.AgentModelOption
	eng.doSync(func() {
		models = copyAgentModelsMap(eng.agentModels)
	})
	if len(models["agy"]) != 1 || models["agy"][0].ID != "gemini-4-neon-high" {
		t.Fatalf("agy 首次失败后应通过重试拿到模型列表，实际=%+v (agyCalls=%d)", models["agy"], agyCalls.Load())
	}
	if len(models["pi"]) != 1 || len(models["pi-lite"]) != 1 {
		t.Fatalf("pi 与 pi-lite 都应拿到模型列表，实际 pi=%+v pi-lite=%+v", models["pi"], models["pi-lite"])
	}
	if len(models["claude-code"]) != 1 || models["claude-code"][0].ID != "opus" {
		t.Fatalf("claude-code 首次失败后应通过重试拿到模型列表，实际=%+v (claudeCalls=%d)", models["claude-code"], claudeCalls.Load())
	}
	if len(models["codex"]) != 1 || models["codex"][0].ID != "gpt-6.3-astra" {
		t.Fatalf("codex 应拿到模型列表，实际=%+v (codexCalls=%d)", models["codex"], codexCalls.Load())
	}
	if got := piCalls.Load(); got != 1 {
		t.Fatalf("共享同一 CLI 的两个 Pi Agent 应去重只探测 1 次，实际=%d", got)
	}
}

func TestRefreshAgentModels_SkipsCachedAndRefreshesOnNewSession(t *testing.T) {
	eng, st := newAuditEngine(t)

	bot := protocol.Bot{
		ID:            "bot-codex",
		Name:          "Codex Bot",
		AgentID:       "codex",
		WorkspacePath: t.TempDir(),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault,
		Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath,
		LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "codex",
		Session:    protocol.ThreadSession{Integration: "codex", ExternalID: "conv-1", State: protocol.ThreadSessionBound},
		Generation: 1,
	}); err != nil {
		t.Fatalf("UpsertThread 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
	})

	var codexCalls atomic.Int32
	eng.modelRetryDelay = 10 * time.Millisecond
	eng.modelCommandRunner = func(_ context.Context, argv []string, _ time.Duration) (string, error) {
		if slices.Equal(argv, []string{"agy", "models"}) {
			return "gemini-4-neon-high\tGemini 4 Neon\n", nil
		}
		if slices.Equal(argv, []string{"pi", "--list-models"}) {
			return "provider model\nopenai gpt-5.4\n", nil
		}
		return "", errors.New("unexpected command")
	}
	eng.modelStdioRunner = func(_ context.Context, argv []string, _ time.Duration, interact func(stdin io.Writer, stdout io.Reader) error) error {
		if len(argv) > 0 && argv[0] == "claude" {
			resp := `{"type":"control_response","response":{"subtype":"success","request_id":"lulubot-init","response":{"models":[{"value":"opus","displayName":"Opus"}]}}}` + "\n"
			return interact(io.Discard, strings.NewReader(resp))
		}
		if slices.Equal(argv, []string{"codex", "app-server"}) {
			n := codexCalls.Add(1)
			if n == 1 {
				return serveStubCodexModels(interact, `[{"id":"gpt-6.2-astra","model":"gpt-6.2-astra","displayName":"GPT-6.2 Astra","hidden":false}]`)
			}
			return serveStubCodexModels(interact, `[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","displayName":"GPT-6.3 Astra","hidden":false}]`)
		}
		return errors.New("unexpected stdio command")
	}

	// 1. 首次刷新：缓存各 Agent 模型列表
	eng.refreshAgentModelsAsync()
	waitForCondition(t, 2*time.Second, func() bool {
		var ok bool
		eng.doSync(func() {
			ok = len(eng.agentModels["codex"]) == 1 && eng.agentModels["codex"][0].ID == "gpt-6.2-astra" &&
				len(eng.agentModels["claude-code"]) == 1 && len(eng.agentModels["agy"]) == 1 && len(eng.agentModels["pi"]) == 1
		})
		return ok
	}, "首次缓存未就绪")

	// 2. 再次调用常规刷新：已缓存的 Agent 不应重复探测
	eng.refreshAgentModelsAsync()
	time.Sleep(50 * time.Millisecond)
	if got := codexCalls.Load(); got != 1 {
		t.Fatalf("已缓存后常规刷新不应重复探测 codex，实际调用次数=%d", got)
	}

	// 3. 开启新会话（resetBotContext）：应后台刷新该 Bot 对应 Agent 的模型列表并更新缓存
	eng.resetBotContext(bot)
	waitForCondition(t, 2*time.Second, func() bool {
		var id string
		eng.doSync(func() {
			if len(eng.agentModels["codex"]) > 0 {
				id = eng.agentModels["codex"][0].ID
			}
		})
		return id == "gpt-6.3-astra"
	}, "开启新会话后未更新 codex 模型缓存")

	if got := codexCalls.Load(); got != 2 {
		t.Fatalf("开启新会话应只额外刷新 1 次 codex，实际总调用次数=%d", got)
	}
}

func serveStubCodexModels(interact func(stdin io.Writer, stdout io.Reader) error, dataJSON string) error {
	prIn, pwIn := io.Pipe()
	prOut, pwOut := io.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer pwOut.Close()
		sc := bufio.NewScanner(prIn)
		for sc.Scan() {
			var req struct {
				ID     *int   `json:"id"`
				Method string `json:"method"`
			}
			if json.Unmarshal(sc.Bytes(), &req) != nil {
				continue
			}
			switch req.Method {
			case "initialize":
				_, _ = io.WriteString(pwOut, `{"id":1,"result":{}}`+"\n")
			case "model/list":
				_, _ = io.WriteString(pwOut, `{"id":2,"result":{"data":`+dataJSON+`,"nextCursor":""}}`+"\n")
			}
		}
	}()
	err := interact(pwIn, prOut)
	_ = pwIn.Close()
	_ = prOut.Close()
	<-done
	return err
}

func waitForCondition(t *testing.T, timeout time.Duration, check func() bool, msg string) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if check() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal(msg)
}

func TestCodexHookRefreshesStaleModelCatalog(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot := protocol.Bot{ID: "luke", Name: "Luke", AgentID: "codex", WorkspacePath: t.TempDir()}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault,
		Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath,
		LaunchMode: protocol.ThreadLaunchModeHosted,
		AgentID:    "codex",
		Session:    protocol.ThreadSession{Integration: "codex", ExternalID: "cx-1", State: protocol.ThreadSessionBound},
		Generation: 1,
		Run:        &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning},
	}); err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
		eng.agentModels["codex"] = []protocol.AgentModelOption{{ID: "tw/codex/gpt-6.3-astra"}}
	})
	var calls atomic.Int32
	eng.modelStdioRunner = func(_ context.Context, _ []string, _ time.Duration, interact func(io.Writer, io.Reader) error) error {
		calls.Add(1)
		return serveStubCodexModels(interact, `[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra"}]`)
	}
	for range 2 {
		eng.handleHook(bot.ID, term, []byte(`{"model":"gpt-6.3-astra"}`))
	}
	waitForCondition(t, 2*time.Second, func() bool {
		var ok bool
		eng.doSync(func() {
			models := eng.agentModels["codex"]
			ok = len(models) == 1 && models[0].ID == "gpt-6.3-astra"
		})
		return ok
	}, "主会话上报的模型不在旧目录中，未刷新")
	if calls.Load() != 1 {
		t.Fatalf("探测次数=%d", calls.Load())
	}
}
