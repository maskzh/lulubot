package adapter

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestModelAndEffortArgumentsAllFourAgents(t *testing.T) {
	cases := []struct {
		name        string
		integration protocol.AgentIntegration
		model       string
		effort      string
		want        []string
	}{
		{
			name:        "Claude Code 模型与思考等级",
			integration: protocol.IntegrationClaudeCode,
			model:       "opus",
			effort:      "high",
			want:        []string{"--model", "opus", "--effort", "high"},
		},
		{
			name:        "Codex 模型与思考等级",
			integration: protocol.IntegrationCodex,
			model:       "gpt-6.3-astra",
			effort:      "xhigh",
			want:        []string{"--model", "gpt-6.3-astra", "-c", "model_reasoning_effort=xhigh"},
		},
		{
			name:        "AGY 仅传模型，忽略思考等级",
			integration: protocol.IntegrationAgy,
			model:       "gemini-4-neon-high",
			effort:      "medium",
			want:        []string{"--model", "gemini-4-neon-high"},
		},
		{
			name:        "Pi 模型与思考等级",
			integration: protocol.IntegrationPi,
			model:       "magpie/deepseek/deepseek-v4-pro",
			effort:      "off",
			want:        []string{"--model", "magpie/deepseek/deepseek-v4-pro", "--thinking", "off"},
		},
		{
			name:        "均为空时不追加参数",
			integration: protocol.IntegrationCodex,
			model:       "   ",
			effort:      "",
			want:        nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := ModelAndEffortArguments(tc.integration, tc.model, tc.effort)
			if !slices.Equal(got, tc.want) {
				t.Fatalf("got=%v want=%v", got, tc.want)
			}
		})
	}
}

func TestLaunchCommandIncludesModelAndEffortOnFreshAndResume(t *testing.T) {
	model := "claude-opus-5-5"
	effort := "xhigh"
	for _, hasConv := range []bool{false, true} {
		bot := protocol.Bot{
			ID:            "bot-1",
			Name:          "Lumi",
			AgentID:       "codex",
			WorkspacePath: "/tmp/ws",
			Model:         &model,
			Effort:        &effort,
		}
		sessionState, sessionID := protocol.ThreadSessionNone, ""
		if hasConv {
			sessionState, sessionID = protocol.ThreadSessionBound, "cx-1"
		}
		thread := protocol.Thread{
			ID:         "th-1",
			BotID:      bot.ID,
			Title:      "话题",
			Kind:       protocol.ThreadKindUser,
			Status:     protocol.ThreadStatusOpen,
			RunDir:     "/tmp/ws/threads/th-1",
			LaunchMode: protocol.ThreadLaunchModeHosted,
			Session:    protocol.ThreadSession{Integration: string(protocol.IntegrationCodex), ExternalID: sessionID, State: sessionState},
		}
		agent := protocol.ExternalAgent{
			ID:            "codex",
			Name:          "Codex",
			Command:       []string{"codex", "--dangerously-bypass-hook-trust"},
			ResumeCommand: []string{"codex", "resume", "{session_id}", "--dangerously-bypass-hook-trust"},
			Integration:   protocol.IntegrationCodex,
		}
		cmd := LaunchCommand(thread, bot, agent, Helpers{}, LaunchOptions{})
		if !containsPair(cmd, "--model", model) {
			t.Fatalf("hasConv=%v 缺少 --model: %v", hasConv, cmd)
		}
		if !containsPair(cmd, "-c", "model_reasoning_effort="+effort) {
			t.Fatalf("hasConv=%v 缺少 model_reasoning_effort: %v", hasConv, cmd)
		}
	}

	// 子代理命令同样透传 model 与 effort（AGY 自动忽略 effort）
	codexCmd := SubagentLaunchCommand(protocol.BuiltinAgents()[1], "/tmp/repo", SubagentLaunchOptions{
		Model:  "gpt-6.3-astra",
		Effort: "high",
	})
	if !containsPair(codexCmd, "--model", "gpt-6.3-astra") || !containsPair(codexCmd, "-c", "model_reasoning_effort=high") {
		t.Fatalf("Codex 子代理命令缺少 model/effort: %v", codexCmd)
	}
	agyCmd := SubagentLaunchCommand(protocol.BuiltinAgents()[2], "/tmp/repo", SubagentLaunchOptions{
		Model:  "gemini-4-neon-high",
		Effort: "low",
	})
	if !containsPair(agyCmd, "--model", "gemini-4-neon-high") || slices.Contains(agyCmd, "--effort") {
		t.Fatalf("AGY 子代理命令应只传 model 且忽略 effort: %v", agyCmd)
	}
}

func TestProbeAgentModelsAllFourIntegrations(t *testing.T) {
	for _, integration := range []protocol.AgentIntegration{
		protocol.IntegrationClaudeCode,
		protocol.IntegrationCodex,
		protocol.IntegrationAgy,
		protocol.IntegrationPi,
	} {
		if !SupportsModelProbe(integration) {
			t.Fatalf("SupportsModelProbe(%q) 应返回 true", integration)
		}
	}

	runStub := func(_ context.Context, argv []string, _ time.Duration) (string, error) {
		if slices.Equal(argv, []string{"agy", "models"}) {
			return "\r⠋ Fetching available models...\rgemini-4-neon-high   Gemini 4 Neon (High)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\n", nil
		}
		if slices.Equal(argv, []string{"pi", "--list-models"}) {
			return "provider  model  context  max-out  thinking  images\nmagpie    deepseek/deepseek-v4-pro  1M  393K  yes  yes\n", nil
		}
		return "", nil
	}

	// 构造超过 64KB 的 Claude initialize 响应，验证不会触发 bufio.Scanner 令牌超长
	hugePadding := strings.Repeat("x", 70*1024)
	stdioStub := func(_ context.Context, argv []string, _ time.Duration, interact func(stdin io.Writer, stdout io.Reader) error) error {
		if len(argv) >= 2 && argv[0] == "claude" {
			var inBuf bytes.Buffer
			payload := map[string]any{
				"type": "control_response",
				"response": map[string]any{
					"subtype":    "success",
					"request_id": claudeProbeInitRequestID,
					"response": map[string]any{
						"padding": hugePadding,
						"models": []map[string]any{
							{"value": "default", "displayName": "Default (recommended)"},
							{"value": "opus", "displayName": "deepseek/deepseek-flash[1m]"},
							{"value": "sonnet", "displayName": "deepseek/deepseek-flash[1m]"},
							{"value": "fable", "displayName": "Fable"},
							{"value": "deepseek/deepseek-flash[1m]", "displayName": "DeepSeek-V4.1-Flash · DeepSeek"},
						},
					},
				},
			}
			raw, _ := json.Marshal(payload)
			stdout := strings.NewReader("shell banner noise\n{\"type\":\"system\",\"subtype\":\"hook_started\"}\n" + string(raw) + "\n")
			if err := interact(&inBuf, stdout); err != nil {
				return err
			}
			if !strings.Contains(inBuf.String(), `"subtype":"initialize"`) {
				t.Fatalf("Claude 探测未发送 initialize 控制请求: %s", inBuf.String())
			}
			return nil
		}
		if slices.Equal(argv, []string{"codex", "app-server"}) {
			prIn, pwIn := io.Pipe()
			prOut, pwOut := io.Pipe()
			done := make(chan struct{})
			go func() {
				defer close(done)
				defer pwOut.Close()
				sc := bufio.NewScanner(prIn)
				for sc.Scan() {
					var req struct {
						ID     *int           `json:"id"`
						Method string         `json:"method"`
						Params map[string]any `json:"params"`
					}
					if json.Unmarshal(sc.Bytes(), &req) != nil {
						continue
					}
					switch req.Method {
					case "initialize":
						_, _ = io.WriteString(pwOut, "non-json noise\n")
						_, _ = io.WriteString(pwOut, `{"method":"configWarning","params":{"summary":"warn"}}`+"\n")
						_, _ = io.WriteString(pwOut, `{"id":1,"result":{"codexHome":"/tmp"}}`+"\n")
					case "model/list":
						cursor, _ := req.Params["cursor"].(string)
						if cursor == "" {
							_, _ = io.WriteString(pwOut, `{"id":2,"result":{"data":[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","displayName":"GPT-6.3 Astra","hidden":false},{"id":"legacy","model":"legacy","displayName":"Legacy","hidden":true}],"nextCursor":"page2"}}`+"\n")
						} else {
							_, _ = io.WriteString(pwOut, `{"id":3,"result":{"data":[{"id":"deepseek/deepseek-v4-pro","model":"deepseek/deepseek-v4-pro","displayName":"DeepSeek V4 Pro","hidden":false}],"nextCursor":""}}`+"\n")
						}
					}
				}
			}()
			err := interact(pwIn, prOut)
			_ = pwIn.Close()
			_ = prOut.Close()
			<-done
			return err
		}
		return nil
	}

	runners := ModelProbeRunners{Run: runStub, RunStdio: stdioStub}

	claude := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "claude-code", Command: []string{"claude"}, Integration: protocol.IntegrationClaudeCode}, runners)
	if len(claude) != 4 {
		t.Fatalf("Claude 模型数量不符（应跳过 default），got=%+v", claude)
	}
	if claude[0].ID != "opus" || claude[0].Label != "opus (deepseek/deepseek-flash[1m])" {
		t.Fatalf("Claude 重名别名应附带 ID 区分，got=%+v", claude[0])
	}
	if claude[1].ID != "sonnet" || claude[1].Label != "sonnet (deepseek/deepseek-flash[1m])" {
		t.Fatalf("Claude 重名别名应附带 ID 区分，got=%+v", claude[1])
	}
	if claude[2].ID != "fable" || claude[2].Label != "Fable" {
		t.Fatalf("Claude 唯一展示名应保持原样，got=%+v", claude[2])
	}

	codex := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "codex", Command: []string{"codex"}, Integration: protocol.IntegrationCodex}, runners)
	if len(codex) != 2 || codex[0].ID != "gpt-6.3-astra" || codex[0].Label != "GPT-6.3 Astra" || codex[1].ID != "deepseek/deepseek-v4-pro" {
		t.Fatalf("Codex 分页与 hidden 过滤解析不符: %+v", codex)
	}

	agy := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "agy", Command: []string{"agy"}, Integration: protocol.IntegrationAgy}, runners)
	if len(agy) != 2 || agy[0].ID != "gemini-4-neon-high" || agy[0].Label != "Gemini 4 Neon (High)" || agy[1].ID != "claude-opus-5-5-high" {
		t.Fatalf("AGY 解析不符: %+v", agy)
	}

	pi := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}, runners)
	if len(pi) != 1 || pi[0].ID != "magpie/deepseek/deepseek-v4-pro" {
		t.Fatalf("Pi 解析不符: %+v", pi)
	}
}

func TestLoginShellRunStdioStopsLongLivedProcess(t *testing.T) {
	sh := NewLoginShell("/bin/sh", nil)
	start := time.Now()
	var reply string
	err := sh.RunStdio(context.Background(), []string{"/bin/sh", "-c", "read line; echo ack:$line; sleep 30"}, 5*time.Second, func(stdin io.Writer, stdout io.Reader) error {
		if _, err := io.WriteString(stdin, "ping\n"); err != nil {
			return err
		}
		reader := bufio.NewReader(stdout)
		for {
			line, err := readTrimmedLine(reader)
			if strings.HasPrefix(string(line), "ack:") {
				reply = string(line)
				return nil
			}
			if err != nil {
				return err
			}
		}
	})
	if err != nil {
		t.Fatalf("RunStdio 失败: %v", err)
	}
	if reply != "ack:ping" {
		t.Fatalf("RunStdio 应读到 ack:ping，实际=%q", reply)
	}
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		t.Fatalf("RunStdio 未在回调结束后立即终止常驻子进程，耗时=%v", elapsed)
	}
}

func containsPair(argv []string, k, v string) bool {
	for i := 0; i+1 < len(argv); i++ {
		if argv[i] == k && argv[i+1] == v {
			return true
		}
	}
	return false
}
