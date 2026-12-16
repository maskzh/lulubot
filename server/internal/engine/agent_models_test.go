package engine

import (
	"context"
	"errors"
	"slices"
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

	eng.refreshAgentModelsAsync()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		var agyLen, piLen, piLiteLen int
		eng.doSync(func() {
			agyLen = len(eng.agentModels["agy"])
			piLen = len(eng.agentModels["pi"])
			piLiteLen = len(eng.agentModels["pi-lite"])
		})
		if agyLen == 1 && piLen == 1 && piLiteLen == 1 {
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
	if got := piCalls.Load(); got != 1 {
		t.Fatalf("共享同一 CLI 的两个 Pi Agent 应去重只探测 1 次，实际=%d", got)
	}
}
