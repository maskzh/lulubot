package adapter

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestLoginShellWrapAndDetect(t *testing.T) {
	wrapped := Wrap([]string{
		"/usr/bin/env",
		"-u", "OLD_VAR",
		"GIT_TERMINAL_PROMPT=0",
		"MSG=hello world",
		"claude",
		"--permission-mode", "auto",
		"--settings", `{"a":"b"}`,
	}, "/bin/zsh")

	if len(wrapped) != 3 || wrapped[0] != "/bin/zsh" || wrapped[1] != "-ilc" {
		t.Fatalf("Wrap 前缀不符: %v", wrapped)
	}
	script := wrapped[2]
	if !strings.Contains(script, "unset OLD_VAR; export GIT_TERMINAL_PROMPT=0 MSG='hello world'; claude --permission-mode auto --settings '{\"a\":\"b\"}'") {
		t.Fatalf("Wrap 脚本不符合预期: %s", script)
	}

	// 验证 DetectInstalledAgents 使用注入探测函数并缓存结果
	calls := 0
	sh := NewLoginShell("/bin/sh", nil)
	sh.probeFn = func(_ context.Context, name string) bool {
		calls++
		return name == "fake-codex"
	}
	agents := []protocol.ExternalAgent{
		{ID: "a1", Command: []string{"fake-codex"}},
		{ID: "a2", Command: []string{"missing-cli"}},
	}
	got := sh.DetectInstalledAgents(context.Background(), agents)
	if !slices.Equal(got, []string{"a1"}) {
		t.Fatalf("DetectInstalledAgents 结果异常: %v", got)
	}
	// 第二次应命中缓存
	_ = sh.DetectInstalledAgents(context.Background(), agents)
	if calls != 2 {
		t.Fatalf("期望仅探测 2 次（命中缓存），实际 %d 次", calls)
	}
}

func TestInstructionsRenderAndIdempotentUpsert(t *testing.T) {
	tmp := t.TempDir()
	lead := protocol.Bot{
		ID:                 "bot-1",
		Name:               "Lulu",
		MemoryNamespace:    "bot-lulu",
		IsLead:             true,
		DisabledToolGroups: []string{protocol.ToolGroupSchedules},
	}
	worker := protocol.Bot{
		ID:              "bot-2",
		Name:            "Coder",
		MemoryNamespace: "bot-coder",
		IsLead:          false,
	}

	leadRendered := RenderInstructions(DefaultInstructionsTemplate, lead, "/shared")
	if !strings.Contains(leadRendered, "你是 lead") || !strings.Contains(leadRendered, "由你负责写入和整理") {
		t.Fatalf("Lead 模板渲染缺少 lead 段落")
	}
	if strings.Contains(leadRendered, "只有 lead 能写，发现通用事实时告诉 lead") {
		t.Fatalf("Lead 模板不应包含 worker 段落")
	}
	if strings.Contains(leadRendered, "schedule_create") {
		t.Fatalf("关闭 schedules 工具组后不应渲染定时任务段落")
	}
	if !strings.Contains(leadRendered, "/shared/<task_id>/") {
		t.Fatalf("共享目录变量未替换")
	}
	if !strings.Contains(leadRendered, "单 Bot 独立任务不要在共享目录建子目录") ||
		!strings.Contains(leadRendered, "board.jsonl") ||
		!strings.Contains(leadRendered, "@对方Bot名") {
		t.Fatalf("协作指令模板缺少共享板与交棒约定:\n%s", leadRendered)
	}

	workerRendered := RenderInstructions(DefaultInstructionsTemplate, worker, "")
	if strings.Contains(workerRendered, "你是 lead") || !strings.Contains(workerRendered, "只有 lead 能写") {
		t.Fatalf("Worker 模板渲染异常")
	}

	// 验证 AGENTS.md 无损合并与幂等性
	mdPath := filepath.Join(tmp, DefaultInstructionsFileName)
	custom := "# 角色设定\n\n你是前端专家。"
	if err := os.WriteFile(mdPath, []byte(custom), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := UpsertInstructionsFile(mdPath, "v1 内容"); err != nil {
		t.Fatal(err)
	}
	if err := UpsertInstructionsFile(mdPath, "v2 内容"); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(mdPath)
	if err != nil {
		t.Fatal(err)
	}
	text := string(data)
	if strings.Count(text, ManagedBlockStart) != 1 || !strings.Contains(text, "v2 内容") || strings.Contains(text, "v1 内容") {
		t.Fatalf("托管块更新未幂等替换:\n%s", text)
	}
	if !strings.HasPrefix(text, custom) {
		t.Fatalf("自定义设定未保留:\n%s", text)
	}
}

func TestPrepareWorkspaceFourAgents(t *testing.T) {
	tmp := t.TempDir()
	sharedSkills := filepath.Join(tmp, "shared-skills")
	if err := os.MkdirAll(filepath.Join(sharedSkills, "skill-a"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(sharedSkills, "skill-b"), 0o755); err != nil {
		t.Fatal(err)
	}

	memLoc := memory.DefaultLocation(tmp)
	helpers := Helpers{
		LulubotPath: filepath.Join(tmp, "lulubot"),
		MemoryPath:  filepath.Join(tmp, "ai-memory"),
		MCPHTTP:     &mcp.MCPHTTPAccess{Port: mcp.DefaultHTTPPort, Token: "tok-123"},
	}
	sharedMCPs := []protocol.SharedMCPServer{
		{Name: "custom-mcp", Command: "/usr/bin/mcp", Args: []string{"--x"}, Env: map[string]string{"K": "V"}},
	}
	builtins := protocol.BuiltinAgents()
	byIntegration := map[protocol.AgentIntegration]protocol.ExternalAgent{}
	for _, a := range builtins {
		byIntegration[a.Integration] = a
	}

	// 1. Claude Code
	claudeWS := filepath.Join(tmp, "ws-claude")
	botClaude := protocol.Bot{
		ID:              "b-claude",
		Name:            "ClaudeBot",
		AgentID:         "claude-code",
		WorkspacePath:   claudeWS,
		MemoryNamespace: "bot-claudebot",
		EnabledMCPs:     []string{"custom-mcp"},
		EnabledSkills:   []string{"skill-a"},
	}
	// 预先放一个用户自有 MCP 与自定义技能目录，验证不被覆盖
	if err := writeJSONPretty(filepath.Join(claudeWS, ".mcp.json"), map[string]any{
		"mcpServers": map[string]any{
			"user-own": map[string]any{"command": "echo"},
			"memory":   map[string]any{"command": "old"},
		},
	}); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(claudeWS, ".claude", "skills", "skill-user"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := PrepareWorkspace(PrepareOptions{
		Bot:             botClaude,
		Agent:           byIntegration[protocol.IntegrationClaudeCode],
		Helpers:         helpers,
		SharedMCPs:      sharedMCPs,
		SharedSkillsDir: sharedSkills,
		MemoryLocation:  &memLoc,
		HomeDir:         tmp,
	}); err != nil {
		t.Fatalf("PrepareWorkspace(claudeCode) 失败: %v", err)
	}
	mcpJSON, err := readJSONObject(filepath.Join(claudeWS, ".mcp.json"))
	if err != nil {
		t.Fatal(err)
	}
	servers := mcpJSON["mcpServers"].(map[string]any)
	if _, ok := servers["user-own"]; !ok {
		t.Error("Claude .mcp.json 应保留用户自定义 MCP")
	}
	if _, ok := servers["memory"]; ok {
		t.Error("Claude .mcp.json 应移除已退役的 memory MCP")
	}
	luluEntry := servers["lulubot"].(map[string]any)
	if luluEntry["type"] != "http" || luluEntry["url"] != "http://127.0.0.1:7789/mcp/b-claude" {
		t.Fatalf("Claude lulubot MCP 条目不符: %+v", luluEntry)
	}
	settingsJSON, err := readJSONObject(filepath.Join(claudeWS, ".claude", "settings.local.json"))
	if err != nil {
		t.Fatal(err)
	}
	if settingsJSON["enableAllProjectMcpServers"] != true || settingsJSON["instructionFiles"] != claudeInstructionFilesMode {
		t.Fatalf("Claude settings.local.json 缺少必要键: %+v", settingsJSON)
	}
	if _, ok := settingsJSON["statusLine"]; !ok {
		t.Error("Claude settings.local.json 应写入 statusLine")
	}
	// 验证生成的钩子脚本静默容错执行
	outAllow, err := exec.Command(ProgressHookScriptPath(claudeWS), "allow").Output()
	if err != nil || strings.TrimSpace(string(outAllow)) != `{"decision":"allow"}` {
		t.Fatalf("progress-hook.sh allow 输出异常: out=%q err=%v", string(outAllow), err)
	}
	outMem, err := exec.Command(MemoryBootScriptPath(claudeWS), "agy").Output()
	if err != nil || strings.TrimSpace(string(outMem)) != `{}` {
		t.Fatalf("memory-boot-hook.sh 在无数据库时应静默输出 {}，实际 out=%q err=%v", string(outMem), err)
	}
	// 验证软链与取消勾选清理
	if _, err := os.Readlink(filepath.Join(claudeWS, ".claude", "skills", "skill-a")); err != nil {
		t.Fatalf("skill-a 软链未创建: %v", err)
	}
	botClaude.EnabledSkills = nil
	if err := PrepareWorkspace(PrepareOptions{
		Bot:             botClaude,
		Agent:           byIntegration[protocol.IntegrationClaudeCode],
		Helpers:         helpers,
		SharedMCPs:      sharedMCPs,
		SharedSkillsDir: sharedSkills,
		MemoryLocation:  &memLoc,
		HomeDir:         tmp,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(claudeWS, ".claude", "skills", "skill-a")); !os.IsNotExist(err) {
		t.Error("取消勾选后应清理 shared skill 软链")
	}
	if _, err := os.Stat(filepath.Join(claudeWS, ".claude", "skills", "skill-user")); err != nil {
		t.Error("用户自有技能目录不应被删除")
	}

	// 2. Codex
	codexWS := filepath.Join(tmp, "ws-codex")
	if err := PrepareWorkspace(PrepareOptions{
		Bot:             protocol.Bot{ID: "b-codex", Name: "CodexBot", AgentID: "codex", WorkspacePath: codexWS, MemoryNamespace: "bot-codex"},
		Agent:           byIntegration[protocol.IntegrationCodex],
		Helpers:         helpers,
		SharedSkillsDir: sharedSkills,
		MemoryLocation:  &memLoc,
	}); err != nil {
		t.Fatalf("PrepareWorkspace(codex) 失败: %v", err)
	}
	if _, err := os.Stat(filepath.Join(codexWS, ".codex", "hooks.json")); err != nil {
		t.Fatalf("Codex hooks.json 未创建: %v", err)
	}

	// 3. AGY
	agyWS := filepath.Join(tmp, "ws-agy")
	if err := PrepareWorkspace(PrepareOptions{
		Bot:             protocol.Bot{ID: "b-agy", Name: "AgyBot", AgentID: "agy", WorkspacePath: agyWS, MemoryNamespace: "bot-agy"},
		Agent:           byIntegration[protocol.IntegrationAgy],
		Helpers:         helpers,
		SharedSkillsDir: sharedSkills,
		MemoryLocation:  &memLoc,
		HomeDir:         tmp,
	}); err != nil {
		t.Fatalf("PrepareWorkspace(agy) 失败: %v", err)
	}
	agyMCP, err := readJSONObject(filepath.Join(agyWS, ".agents", "plugins", AgyPluginName, "mcp_config.json"))
	if err != nil {
		t.Fatal(err)
	}
	agyLulu := agyMCP["mcpServers"].(map[string]any)["lulubot"].(map[string]any)
	if agyLulu["url"] != "http://127.0.0.1:7789/mcp/b-agy" || agyLulu["command"] != nil {
		t.Fatalf("AGY 插件应使用 HTTP url，实际 %+v", agyLulu)
	}
	if _, ok := agyLulu["serverUrl"]; ok {
		t.Fatalf("AGY 插件不应写旧键 serverUrl，实际 %+v", agyLulu)
	}
	agyHeaders, _ := agyLulu["headers"].(map[string]any)
	if agyHeaders["Authorization"] != "Bearer tok-123" {
		t.Fatalf("AGY 插件缺少 Authorization 请求头，实际 %+v", agyLulu)
	}
	if _, ok := agyHeaders[mcp.SessionHeaderName]; ok {
		t.Fatalf("PrepareWorkspace 未传 SessionKey 时不应写会话头，实际 %+v", agyHeaders)
	}
	agyHooks, err := readJSONObject(filepath.Join(agyWS, ".agents", "plugins", AgyPluginName, "hooks.json"))
	if err != nil {
		t.Fatal(err)
	}
	ss := agyHooks[AgyHookName].(map[string]any)["SessionStart"].([]any)
	if len(ss) != 2 {
		t.Fatalf("AGY 开启记忆时 SessionStart 应有 2 个处理器，实际 %d", len(ss))
	}

	// 4. Pi
	piWS := filepath.Join(tmp, "ws-pi")
	if err := PrepareWorkspace(PrepareOptions{
		Bot:             protocol.Bot{ID: "b-pi", Name: "PiBot", AgentID: "pi", WorkspacePath: piWS, MemoryNamespace: "bot-pi"},
		Agent:           byIntegration[protocol.IntegrationPi],
		Helpers:         helpers,
		SharedSkillsDir: sharedSkills,
	}); err != nil {
		t.Fatalf("PrepareWorkspace(pi) 失败: %v", err)
	}
	piMCP, err := readJSONObject(filepath.Join(piWS, ".pi", "mcp.json"))
	if err != nil {
		t.Fatal(err)
	}
	piLulu := piMCP["mcpServers"].(map[string]any)["lulubot"].(map[string]any)
	if piLulu["exposure"] != "direct" {
		t.Fatalf("Pi lulubot 应设置 exposure=direct，实际 %+v", piLulu)
	}
	if _, err := os.Stat(filepath.Join(piWS, PiExtensionRelPath)); err != nil {
		t.Fatalf("Pi 扩展文件未生成: %v", err)
	}
}

func TestLaunchAndSubagentCommands(t *testing.T) {
	tmp := t.TempDir()
	helpers := Helpers{
		LulubotPath: "/usr/local/bin/lulubot",
		MCPHTTP:     &mcp.MCPHTTPAccess{Port: 7789, Token: "secret"},
	}
	builtins := protocol.BuiltinAgents()
	claude := builtins[0]
	codex := builtins[1]
	agy := builtins[2]
	pi := builtins[3]

	bot := protocol.Bot{
		ID:            "uuid-1",
		Name:          "Alpha",
		WorkspacePath: tmp,
	}
	makeThread := func(id string, integration protocol.AgentIntegration, sessionID string) protocol.Thread {
		return protocol.Thread{
			ID:         id,
			BotID:      bot.ID,
			Title:      "话题",
			Kind:       protocol.ThreadKindUser,
			Status:     protocol.ThreadStatusOpen,
			RunDir:     filepath.Join(tmp, "threads", id),
			LaunchMode: protocol.ThreadLaunchModeHosted,
			Session:    protocol.ThreadSession{Integration: string(integration), ExternalID: sessionID, State: protocol.ThreadSessionBound},
		}
	}

	// Claude 恢复指定会话 ID，并注入托管目录指令与 MCP 配置
	claudeThread := makeThread("th-claude", protocol.IntegrationClaudeCode, "conv-99")
	claudeCmd := LaunchCommand(claudeThread, bot, claude, helpers, LaunchOptions{
		SharedWorkspacePath: filepath.Join(tmp, "shared"),
	})
	joined := strings.Join(claudeCmd, " ")
	if !strings.Contains(joined, "--resume conv-99") || !strings.Contains(joined, "MCP_TOOL_TIMEOUT=1800000") {
		t.Fatalf("Claude 恢复命令异常: %s", joined)
	}

	// Codex 恢复指定会话 ID 并带 HTTP MCP 参数与 --enable hooks
	codexThread := makeThread("th-codex", protocol.IntegrationCodex, "cx-42")
	codexCmd := LaunchCommand(codexThread, bot, codex, helpers, LaunchOptions{})
	codexJoined := strings.Join(codexCmd, " ")
	if !strings.Contains(codexJoined, "codex resume cx-42") || !containsPair(codexCmd, "--enable", "hooks") || strings.Contains(codexJoined, "features.codex_hooks") || !strings.Contains(codexJoined, `mcp_servers.lulubot.url="http://127.0.0.1:7789/mcp/uuid-1"`) {
		t.Fatalf("Codex 恢复命令异常: %s", codexJoined)
	}

	// AGY 恢复使用 --conversation 加记录的会话 ID
	agyThread := makeThread("th-agy", protocol.IntegrationAgy, "agy-77")
	agyCmd := LaunchCommand(agyThread, bot, agy, helpers, LaunchOptions{})
	if !containsPair(agyCmd, "--conversation", "agy-77") || slices.Contains(agyCmd, "--continue") {
		t.Fatalf("AGY 恢复命令替换失败: %v", agyCmd)
	}

	// Pi 带 PI_PROGRAM_STATUS=1 与 --approve
	piThread := makeThread("th-pi", protocol.IntegrationPi, "pi-sess")
	piCmd := LaunchCommand(piThread, bot, pi, helpers, LaunchOptions{})
	if !slices.Contains(piCmd, "PI_PROGRAM_STATUS=1") || !slices.Contains(piCmd, "--approve") {
		t.Fatalf("Pi 启动命令异常: %v", piCmd)
	}

	// 子代理命令：去除 --session-id {session_id} 且透传可选 --model
	subCmd := SubagentLaunchCommand(claude, tmp, SubagentLaunchOptions{Model: "claude-opus-4-6"})
	if slices.Contains(subCmd, "--session-id") || slices.Contains(subCmd, "{session_id}") {
		t.Fatalf("子代理命令不应包含主会话绑定参数: %v", subCmd)
	}
	if !slices.Contains(subCmd, "--model") || !slices.Contains(subCmd, "claude-opus-4-6") {
		t.Fatalf("子代理命令未透传 --model: %v", subCmd)
	}

	// 子代理 AGY JSON settings 检查
	subAgy := SubagentLaunchCommand(agy, tmp, SubagentLaunchOptions{Model: "gemini-2.5-pro"})
	idx := slices.Index(subAgy, "--settings")
	if idx < 0 || idx+1 >= len(subAgy) {
		t.Fatalf("AGY 子代理缺少 --settings: %v", subAgy)
	}
	var parsed map[string]any
	if err := json.Unmarshal([]byte(subAgy[idx+1]), &parsed); err != nil {
		t.Fatalf("AGY --settings 非合法 JSON: %v", err)
	}
	if _, ok := parsed["trustedWorkspaces"]; !ok {
		t.Fatalf("AGY 子代理 --settings 缺少 trustedWorkspaces: %+v", parsed)
	}
}

func TestLaunchCommandSessionIDPlaceholders(t *testing.T) {
	builtins := protocol.BuiltinAgents()
	claude, codex, agy, pi := builtins[0], builtins[1], builtins[2], builtins[3]
	helpers := Helpers{LulubotPath: "/usr/local/bin/lulubot"}

	effectiveID := "11111111-2222-3333-4444-555555555555"
	bot := protocol.Bot{ID: "bot-id", Name: "Alpha", WorkspacePath: t.TempDir()}
	makeThread := func(integration protocol.AgentIntegration, state, externalID string) protocol.Thread {
		return protocol.Thread{
			ID:         "th-1",
			BotID:      bot.ID,
			Title:      "话题",
			Kind:       protocol.ThreadKindUser,
			Status:     protocol.ThreadStatusOpen,
			RunDir:     filepath.Join(bot.WorkspacePath, "threads", "th-1"),
			LaunchMode: protocol.ThreadLaunchModeHosted,
			Session:    protocol.ThreadSession{Integration: string(integration), ExternalID: externalID, State: state},
		}
	}
	noPlaceholder := func(name string, cmd []string) {
		t.Helper()
		for _, arg := range cmd {
			if strings.Contains(arg, "{session_id}") {
				t.Fatalf("%s 命令残留占位符: %v", name, cmd)
			}
		}
	}

	// Claude Code：首次启动用 --session-id；已绑定且非新会话用 --resume
	claudeFresh := LaunchCommand(makeThread(protocol.IntegrationClaudeCode, protocol.ThreadSessionBound, effectiveID), bot, claude, helpers, LaunchOptions{NewSession: true})
	noPlaceholder("Claude 首次启动", claudeFresh)
	if !containsPair(claudeFresh, "--session-id", effectiveID) {
		t.Fatalf("Claude 首次启动应使用预分配会话 ID: %v", claudeFresh)
	}
	claudeResume := LaunchCommand(makeThread(protocol.IntegrationClaudeCode, protocol.ThreadSessionBound, effectiveID), bot, claude, helpers, LaunchOptions{})
	noPlaceholder("Claude 恢复", claudeResume)
	if !containsPair(claudeResume, "--resume", effectiveID) {
		t.Fatalf("Claude 恢复应使用绑定的会话 ID: %v", claudeResume)
	}

	// Codex：未绑定冷启动不带恢复参数；已绑定恢复指定 ID；绝不出现 --last
	codexFresh := LaunchCommand(makeThread(protocol.IntegrationCodex, protocol.ThreadSessionNone, ""), bot, codex, helpers, LaunchOptions{})
	noPlaceholder("Codex 首次启动", codexFresh)
	if slices.Contains(codexFresh, "resume") || slices.Contains(codexFresh, "--last") {
		t.Fatalf("Codex 首次启动不应带恢复参数: %v", codexFresh)
	}
	if !containsPair(codexFresh, "--enable", "hooks") || strings.Contains(strings.Join(codexFresh, " "), "features.codex_hooks") {
		t.Fatalf("Codex 首次启动应带 --enable hooks 且不含 features.codex_hooks: %v", codexFresh)
	}
	codexResume := LaunchCommand(makeThread(protocol.IntegrationCodex, protocol.ThreadSessionBound, "cx-42"), bot, codex, helpers, LaunchOptions{})
	noPlaceholder("Codex 恢复", codexResume)
	if !containsPair(codexResume, "resume", "cx-42") || slices.Contains(codexResume, "--last") {
		t.Fatalf("Codex 恢复应使用记录的会话 ID: %v", codexResume)
	}
	if !containsPair(codexResume, "--enable", "hooks") || strings.Contains(strings.Join(codexResume, " "), "features.codex_hooks") {
		t.Fatalf("Codex 恢复应带 --enable hooks 且不含 features.codex_hooks: %v", codexResume)
	}

	// AGY：未绑定冷启动不带恢复参数且不含 --continue；已绑定用 --conversation
	agyFresh := LaunchCommand(makeThread(protocol.IntegrationAgy, protocol.ThreadSessionNone, ""), bot, agy, helpers, LaunchOptions{})
	noPlaceholder("AGY 首次启动", agyFresh)
	if slices.Contains(agyFresh, "--conversation") || slices.Contains(agyFresh, "--continue") {
		t.Fatalf("AGY 首次启动不应带恢复参数: %v", agyFresh)
	}
	agyResume := LaunchCommand(makeThread(protocol.IntegrationAgy, protocol.ThreadSessionBound, "agy-77"), bot, agy, helpers, LaunchOptions{})
	noPlaceholder("AGY 恢复", agyResume)
	if !containsPair(agyResume, "--conversation", "agy-77") || slices.Contains(agyResume, "--continue") {
		t.Fatalf("AGY 恢复应使用记录的会话 ID: %v", agyResume)
	}

	// Pi：首次启动与恢复都使用预分配会话 ID
	piFresh := LaunchCommand(makeThread(protocol.IntegrationPi, protocol.ThreadSessionBound, effectiveID), bot, pi, helpers, LaunchOptions{NewSession: true})
	noPlaceholder("Pi 首次启动", piFresh)
	if !containsPair(piFresh, "--session-id", effectiveID) {
		t.Fatalf("Pi 启动应使用预分配会话 ID: %v", piFresh)
	}
	piResume := LaunchCommand(makeThread(protocol.IntegrationPi, protocol.ThreadSessionBound, effectiveID), bot, pi, helpers, LaunchOptions{})
	noPlaceholder("Pi 恢复", piResume)
	if !containsPair(piResume, "--session", effectiveID) {
		t.Fatalf("Pi 恢复应使用 --session 恢复绑定会话 ID: %v", piResume)
	}

	// 子代理：剥离所有会话绑定参数
	stripped := StripSessionBindingArguments([]string{
		"claude", "--permission-mode", "auto",
		"--session-id", "{session_id}",
		"--resume", "{session_id}",
		"--conversation", "{session_id}",
		"--extra", "x-{session_id}",
	})
	if want := []string{"claude", "--permission-mode", "auto", "--extra"}; !slices.Equal(stripped, want) {
		t.Fatalf("StripSessionBindingArguments=%v want=%v", stripped, want)
	}
}

func TestCodexTrustArgumentsUseInlineProjectsTable(t *testing.T) {
	// 路径中含点号（如 ~/.lulubot/bots/...）时，新版 codex-cli（0.178+）按点号拆分 -c 键路径会拒绝 projects."...".trust_level，
	// 必须使用 projects={"<path>"={trust_level="trusted"}} 内联表格式。
	ws := filepath.Join(t.TempDir(), ".lulubot", "bots", "bot-demo")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	shared := filepath.Join(t.TempDir(), ".lulubot", "bots", "shared")
	if err := os.MkdirAll(shared, 0o755); err != nil {
		t.Fatal(err)
	}

	check := func(label string, args []string) {
		t.Helper()
		var projectsArg string
		for i := 0; i < len(args)-1; i++ {
			if args[i] != "-c" {
				continue
			}
			val := args[i+1]
			if strings.HasPrefix(val, "projects.") {
				t.Fatalf("%s 不应使用点分键路径 projects.\"...\": %s", label, val)
			}
			if strings.HasPrefix(val, "projects={") {
				projectsArg = val
			}
		}
		if projectsArg == "" {
			t.Fatalf("%s 缺少 projects={...} 内联表参数: %v", label, args)
		}
		for _, p := range trustPaths(ws) {
			wantEntry := tomlQuoted(p) + `={trust_level="trusted"}`
			if !strings.Contains(projectsArg, wantEntry) {
				t.Fatalf("%s 缺少路径信任项 %s: %s", label, wantEntry, projectsArg)
			}
		}
	}

	thread := protocol.Thread{ID: "th-codex", RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted}
	check("话题启动", threadTrustArguments(protocol.IntegrationCodex, thread, ws, shared))
	check("子代理启动", subagentTrustArguments(protocol.IntegrationCodex, ws))
}

func TestClaudeThreadTrustUsesSettingsPermissions(t *testing.T) {
	tmp := t.TempDir()
	var claude protocol.ExternalAgent
	for _, agent := range protocol.BuiltinAgents() {
		if agent.Integration == protocol.IntegrationClaudeCode {
			claude = agent
			break
		}
	}
	if claude.Integration != protocol.IntegrationClaudeCode {
		t.Fatal("未找到内置 Claude Code Agent")
	}
	helpers := Helpers{
		LulubotPath: "/usr/local/bin/lulubot",
		MCPHTTP:     &mcp.MCPHTTPAccess{Port: 7789, Token: "secret"},
	}
	bot := protocol.Bot{
		ID:              "b-claude",
		Name:            "ClaudeBot",
		AgentID:         "claude-code",
		WorkspacePath:   filepath.Join(tmp, "bot"),
		MemoryNamespace: "bot-claude",
	}
	shared := filepath.Join(tmp, "shared", "bots")
	target := filepath.Join(tmp, "target-repo")
	directTarget := filepath.Join(tmp, "direct-target")
	for _, dir := range []string{shared, target, directTarget} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	hostedRunDir := filepath.Join(tmp, "threads", "hosted")
	directRunDir := filepath.Join(tmp, "threads", "direct")
	// 预置用户已有权限，验证合并时保留且不重复
	if err := writeJSONPretty(claudeThreadSettingsPath(directRunDir), map[string]any{
		"permissions": map[string]any{
			"allow":                 []string{"Bash(ls)"},
			"additionalDirectories": []string{"/opt/user-dir"},
		},
	}); err != nil {
		t.Fatal(err)
	}

	hosted := protocol.Thread{ID: "th-hosted", BotID: bot.ID, RunDir: hostedRunDir, TargetDir: &target, LaunchMode: protocol.ThreadLaunchModeHosted}
	direct := protocol.Thread{ID: "th-direct", BotID: bot.ID, RunDir: directRunDir, TargetDir: &directTarget, LaunchMode: protocol.ThreadLaunchModeDirect}
	prepare := func(thread protocol.Thread) {
		t.Helper()
		if err := PrepareThreadWorkspace(ThreadPrepareOptions{
			Thread:              thread,
			Bot:                 bot,
			Agent:               claude,
			Helpers:             helpers,
			SharedWorkspacePath: shared,
			HomeDir:             tmp,
		}); err != nil {
			t.Fatalf("PrepareThreadWorkspace(%s) 失败: %v", thread.LaunchMode, err)
		}
	}
	prepare(hosted)
	prepare(hosted)
	prepare(direct)
	prepare(direct)

	assertPermissions := func(label, runDir string, wantDirs []string, mustContain []string, mustContainAllow []string) {
		t.Helper()
		settings, err := readJSONObject(claudeThreadSettingsPath(runDir))
		if err != nil {
			t.Fatal(err)
		}
		perms, ok := settings["permissions"].(map[string]any)
		if !ok {
			t.Fatalf("%s 缺少 permissions: %+v", label, settings)
		}
		dirs := jsonStringList(perms["additionalDirectories"])
		allowed := jsonStringList(perms["allow"])
		for _, dir := range wantDirs {
			if !slices.Contains(dirs, dir) {
				t.Fatalf("%s additionalDirectories=%v 缺少 %s", label, dirs, dir)
			}
			pattern := claudePermissionPattern(dir)
			for _, tool := range []string{"Read", "Edit", "Write"} {
				rule := tool + "(" + pattern + ")"
				if !slices.Contains(allowed, rule) {
					t.Fatalf("%s allow=%v 缺少 %s", label, allowed, rule)
				}
			}
		}
		for _, item := range mustContain {
			if !slices.Contains(dirs, item) {
				t.Fatalf("%s additionalDirectories=%v 未保留 %s", label, dirs, item)
			}
		}
		for _, item := range mustContainAllow {
			if !slices.Contains(allowed, item) {
				t.Fatalf("%s allow=%v 未保留 %s", label, allowed, item)
			}
		}
		if len(dirs) != len(uniqueSorted(dirs)) {
			t.Fatalf("%s additionalDirectories 出现重复: %v", label, dirs)
		}
		if len(allowed) != len(uniqueSorted(allowed)) {
			t.Fatalf("%s allow 出现重复: %v", label, allowed)
		}
	}

	hostedWanted := uniqueSorted(append(append(append([]string(nil), trustPaths(shared)...), trustPaths(target)...), filepath.Join(hostedRunDir, "target")))
	assertPermissions("hosted", hostedRunDir, hostedWanted, nil, nil)
	directWanted := uniqueSorted(append(append([]string(nil), trustPaths(shared)...), trustPaths(directTarget)...))
	assertPermissions("direct", directRunDir, directWanted, []string{"/opt/user-dir"}, []string{"Bash(ls)"})

	for _, tc := range []struct {
		label        string
		thread       protocol.Thread
		wantSettings bool
	}{
		{label: "hosted", thread: hosted, wantSettings: false},
		{label: "direct", thread: direct, wantSettings: true},
	} {
		argv := LaunchCommand(tc.thread, bot, claude, helpers, LaunchOptions{SharedWorkspacePath: shared})
		if slices.Contains(argv, "--add-dir") {
			t.Fatalf("%s 启动命令不应包含 --add-dir: %v", tc.label, argv)
		}
		settingsCount := 0
		settingsPath := ""
		for i, arg := range argv {
			if arg == "--settings" {
				settingsCount++
				if i+1 < len(argv) {
					settingsPath = argv[i+1]
				}
			}
		}
		if tc.wantSettings {
			if settingsCount != 1 {
				t.Fatalf("%s 启动命令应恰好包含一个 --settings: %v", tc.label, argv)
			}
			if settingsPath != claudeThreadSettingsPath(tc.thread.RunDir) {
				t.Fatalf("%s --settings 应指向 RunDir 本地设置: %v", tc.label, argv)
			}
		} else if settingsCount != 0 {
			t.Fatalf("%s hosted 模式不应在命令行传 --settings: %v", tc.label, argv)
		}
	}
}

func TestRenderProjectInstructionsConventionPointers(t *testing.T) {
	base := ProjectContext{ID: "prj-ctx-test", Name: "规范项目", LeadName: "Lead", BoardPath: "/tmp/board.jsonl"}

	// 只有 AGENTS.md：只输出 AGENTS.md 指针
	agentsOnly := t.TempDir()
	agentsPath := filepath.Join(agentsOnly, DefaultInstructionsFileName)
	if err := os.WriteFile(agentsPath, []byte("# 规范\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	out := RenderProjectInstructions(ProjectContext{ID: base.ID, Name: base.Name, LeadName: base.LeadName, Dir: agentsOnly})
	if !strings.Contains(out, "开工前请先阅读以下项目约定") || !strings.Contains(out, agentsPath) {
		t.Fatalf("存在 AGENTS.md 时应输出其指针:\n%s", out)
	}
	if strings.Contains(out, ProjectContextFileName) {
		t.Fatalf("不存在 CONTEXT.md 时不应输出死链:\n%s", out)
	}
	if !strings.Contains(out, "namespace=\"project\"") {
		t.Fatalf("项目上下文应包含项目记忆归属指引:\n%s", out)
	}

	// 只有 CONTEXT.md：只输出 CONTEXT.md 指针
	contextOnly := t.TempDir()
	contextPath := filepath.Join(contextOnly, ProjectContextFileName)
	if err := os.WriteFile(contextPath, []byte("# 上下文\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	out = RenderProjectInstructions(ProjectContext{ID: base.ID, Name: base.Name, LeadName: base.LeadName, Dir: contextOnly})
	if !strings.Contains(out, contextPath) {
		t.Fatalf("存在 CONTEXT.md 时应输出其指针:\n%s", out)
	}
	if strings.Contains(out, DefaultInstructionsFileName) {
		t.Fatalf("不存在 AGENTS.md 时不应输出死链:\n%s", out)
	}

	// 两者都不存在（或 CONTEXT.md 是目录）：省略整个项目约定条目
	emptyDir := t.TempDir()
	if err := os.Mkdir(filepath.Join(emptyDir, ProjectContextFileName), 0o755); err != nil {
		t.Fatal(err)
	}
	out = RenderProjectInstructions(ProjectContext{ID: base.ID, Name: base.Name, LeadName: base.LeadName, Dir: emptyDir})
	if strings.Contains(out, "开工前请先阅读以下项目约定") || strings.Contains(out, DefaultInstructionsFileName) || strings.Contains(out, ProjectContextFileName) {
		t.Fatalf("规范文件均不存在时不应输出约定指针条目:\n%s", out)
	}
	if !strings.Contains(out, "记忆归属") {
		t.Fatalf("即使没有规范文件也应保留记忆归属指引:\n%s", out)
	}
	if !strings.Contains(out, "bot_memory_update") || !strings.Contains(out, "删除对应记忆") {
		t.Fatalf("记忆归属应要求同主题原地更新、落文档后删除记忆:\n%s", out)
	}

	// 两者都存在：都输出
	bothDir := t.TempDir()
	bothAgents := filepath.Join(bothDir, DefaultInstructionsFileName)
	bothContext := filepath.Join(bothDir, ProjectContextFileName)
	for _, p := range []string{bothAgents, bothContext} {
		if err := os.WriteFile(p, []byte("内容\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	out = RenderProjectInstructions(ProjectContext{ID: base.ID, Name: base.Name, LeadName: base.LeadName, Dir: bothDir})
	if !strings.Contains(out, bothAgents) || !strings.Contains(out, bothContext) {
		t.Fatalf("AGENTS.md 与 CONTEXT.md 都存在时应都输出:\n%s", out)
	}
}

func TestAgyThreadWorkspaceHTTPAndStdioFallback(t *testing.T) {
	tmp := t.TempDir()
	builtins := protocol.BuiltinAgents()
	agy := builtins[2]
	bot := protocol.Bot{
		ID:              "b-agy-thread",
		Name:            "AgyThreadBot",
		AgentID:         agy.ID,
		WorkspacePath:   filepath.Join(tmp, "ws-bot"),
		MemoryNamespace: "bot-agy-thread",
		EnabledMCPs:     []string{"custom-mcp"},
	}
	sharedMCPs := []protocol.SharedMCPServer{
		{Name: "custom-mcp", Command: "/usr/bin/mcp", Args: []string{"--x"}, Env: map[string]string{"K": "V"}},
	}
	thread := protocol.Thread{
		ID:         "th-agy-1",
		BotID:      bot.ID,
		Title:      "会话",
		Kind:       protocol.ThreadKindUser,
		Status:     protocol.ThreadStatusOpen,
		RunDir:     filepath.Join(tmp, "threads", "th-agy-1"),
		LaunchMode: protocol.ThreadLaunchModeHosted,
		Generation: 2,
		Run: &protocol.ThreadRun{
			Generation:   2,
			TerminalName: protocol.ThreadTerminalName("th-agy-1", 2),
			State:        protocol.ThreadRunStarting,
		},
	}

	// HTTP 模式：写入 url + Authorization + X-LuluBot-Session，并保留共享 stdio MCP
	helpers := Helpers{
		LulubotPath: filepath.Join(tmp, "lulubot"),
		MCPHTTP:     &mcp.MCPHTTPAccess{Port: mcp.DefaultHTTPPort, Token: "tok-456"},
	}
	if err := PrepareThreadWorkspace(ThreadPrepareOptions{
		Thread:     thread,
		Bot:        bot,
		Agent:      agy,
		Helpers:    helpers,
		SharedMCPs: sharedMCPs,
		HomeDir:    tmp,
	}); err != nil {
		t.Fatalf("PrepareThreadWorkspace(agy) 失败: %v", err)
	}
	cfg, err := readJSONObject(filepath.Join(thread.RunDir, ".agents", "plugins", AgyPluginName, "mcp_config.json"))
	if err != nil {
		t.Fatal(err)
	}
	servers := cfg["mcpServers"].(map[string]any)
	lulu := servers[ManagedMCPServerName].(map[string]any)
	if lulu["url"] != "http://127.0.0.1:7789/mcp/"+bot.ID || lulu["command"] != nil {
		t.Fatalf("AGY 会话 lulubot 应使用 HTTP url，实际 %+v", lulu)
	}
	headers, _ := lulu["headers"].(map[string]any)
	if headers["Authorization"] != "Bearer tok-456" || headers[mcp.SessionHeaderName] != thread.Run.TerminalName {
		t.Fatalf("AGY 会话请求头不符，实际 %+v", lulu)
	}
	custom, ok := servers["custom-mcp"].(map[string]any)
	if !ok || custom["command"] != "/usr/bin/mcp" {
		t.Fatalf("AGY 会话应保留共享 stdio MCP，实际 %+v", servers["custom-mcp"])
	}

	// MCPHTTP 缺失时自动回退 stdio
	fallbackThread := thread
	fallbackThread.ID = "th-agy-2"
	fallbackThread.RunDir = filepath.Join(tmp, "threads", "th-agy-2")
	fallbackThread.Run = nil
	fallbackThread.Generation = 0
	fallbackHelpers := Helpers{LulubotPath: filepath.Join(tmp, "lulubot")}
	if err := PrepareThreadWorkspace(ThreadPrepareOptions{
		Thread:  fallbackThread,
		Bot:     bot,
		Agent:   agy,
		Helpers: fallbackHelpers,
		HomeDir: tmp,
	}); err != nil {
		t.Fatalf("PrepareThreadWorkspace(agy fallback) 失败: %v", err)
	}
	fallbackCfg, err := readJSONObject(filepath.Join(fallbackThread.RunDir, ".agents", "plugins", AgyPluginName, "mcp_config.json"))
	if err != nil {
		t.Fatal(err)
	}
	fallbackLulu := fallbackCfg["mcpServers"].(map[string]any)[ManagedMCPServerName].(map[string]any)
	if fallbackLulu["command"] != fallbackHelpers.LulubotPath || fallbackLulu["url"] != nil {
		t.Fatalf("MCPHTTP 缺失时 AGY 应回退 stdio，实际 %+v", fallbackLulu)
	}
	fallbackArgs, _ := fallbackLulu["args"].([]any)
	if len(fallbackArgs) != 2 || fallbackArgs[0] != "mcp" || fallbackArgs[1] != "serve" {
		t.Fatalf("AGY stdio 参数不符，实际 %+v", fallbackLulu)
	}
}

func TestThreadSessionKey(t *testing.T) {
	withRun := protocol.Thread{
		ID:         "th-key",
		Generation: 3,
		Run:        &protocol.ThreadRun{Generation: 3, TerminalName: "explicit-term"},
	}
	if got := threadSessionKey(withRun); got != "explicit-term" {
		t.Fatalf("应优先使用 Run.TerminalName，实际 %q", got)
	}
	withoutRun := protocol.Thread{ID: "th-key", Generation: 3}
	if got := threadSessionKey(withoutRun); got != protocol.ThreadTerminalName("th-key", 3) {
		t.Fatalf("缺少 Run 时应按 Generation 推导，实际 %q", got)
	}
	zeroGen := protocol.Thread{ID: "th-key", Generation: 0}
	if got := threadSessionKey(zeroGen); got != protocol.ThreadTerminalName("th-key", 1) {
		t.Fatalf("Generation 为 0 时应按第 1 代推导，实际 %q", got)
	}
}
