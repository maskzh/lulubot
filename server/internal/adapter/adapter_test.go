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
		ID:               "b-claude",
		Name:             "ClaudeBot",
		AgentID:          "claude-code",
		WorkspacePath:    claudeWS,
		HerdrSessionName: "bot-claudebot",
		MemoryNamespace:  "bot-claudebot",
		EnabledMCPs:      []string{"custom-mcp"},
		EnabledSkills:    []string{"skill-a"},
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
		Bot:             protocol.Bot{ID: "b-codex", Name: "CodexBot", AgentID: "codex", WorkspacePath: codexWS, HerdrSessionName: "bot-codex", MemoryNamespace: "bot-codex"},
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
		Bot:             protocol.Bot{ID: "b-agy", Name: "AgyBot", AgentID: "agy", WorkspacePath: agyWS, HerdrSessionName: "bot-agy", MemoryNamespace: "bot-agy"},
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
	if agyLulu["command"] != helpers.LulubotPath {
		t.Fatalf("AGY 插件应使用 stdio command，实际 %+v", agyLulu)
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
		Bot:             protocol.Bot{ID: "b-pi", Name: "PiBot", AgentID: "pi", WorkspacePath: piWS, HerdrSessionName: "bot-pi", MemoryNamespace: "bot-pi"},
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
		ID:               "uuid-1",
		Name:             "Alpha",
		WorkspacePath:    tmp,
		HerdrSessionName: "bot-alpha",
		HasConversation:  true,
	}

	// Claude 恢复指定 conversationId
	claudeCmd := LaunchCommand(bot, claude, helpers, LaunchOptions{
		ConversationID:      "conv-99",
		SharedWorkspacePath: filepath.Join(tmp, "shared"),
	})
	joined := strings.Join(claudeCmd, " ")
	if !strings.Contains(joined, "--resume conv-99") || !strings.Contains(joined, "MCP_TOOL_TIMEOUT=1800000") {
		t.Fatalf("Claude 恢复命令异常: %s", joined)
	}

	// Codex 恢复指定 conversationId 并带 HTTP MCP 参数与 codex_hooks
	codexCmd := LaunchCommand(bot, codex, helpers, LaunchOptions{ConversationID: "cx-42"})
	codexJoined := strings.Join(codexCmd, " ")
	if !strings.Contains(codexJoined, "codex resume cx-42") || !strings.Contains(codexJoined, "features.codex_hooks=true") || !strings.Contains(codexJoined, `mcp_servers.lulubot.url="http://127.0.0.1:7789/mcp/uuid-1"`) {
		t.Fatalf("Codex 恢复命令异常: %s", codexJoined)
	}

	// AGY 恢复使用 --conversation 加记录的会话 ID
	agyCmd := LaunchCommand(bot, agy, helpers, LaunchOptions{ConversationID: "agy-77"})
	if !containsPair(agyCmd, "--conversation", "agy-77") || slices.Contains(agyCmd, "--continue") {
		t.Fatalf("AGY 恢复命令替换失败: %v", agyCmd)
	}

	// Pi 带 PI_PROGRAM_STATUS=1 与 --approve
	piCmd := LaunchCommand(bot, pi, helpers, LaunchOptions{})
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

	// ScheduleSession 派生检查
	sched := protocol.BotSchedule{ID: "sched-abc", BotID: bot.ID, SessionEpoch: 2}
	schedBot := ScheduleSession(bot, sched, false)
	if !IsScheduleSessionName(schedBot.HerdrSessionName, bot.HerdrSessionName) {
		t.Fatalf("定时任务终端名格式异常: %s", schedBot.HerdrSessionName)
	}
	if schedBot.SessionID == nil || len(*schedBot.SessionID) != 36 {
		t.Fatalf("定时任务派生 UUID 异常: %v", schedBot.SessionID)
	}
}

func TestLaunchCommandSessionIDPlaceholders(t *testing.T) {
	builtins := protocol.BuiltinAgents()
	claude, codex, agy, pi := builtins[0], builtins[1], builtins[2], builtins[3]
	helpers := Helpers{LulubotPath: "/usr/local/bin/lulubot"}

	effectiveID := "11111111-2222-3333-4444-555555555555"
	fresh := protocol.Bot{ID: "bot-id", Name: "Alpha", WorkspacePath: t.TempDir(), HerdrSessionName: "bot-alpha", SessionID: &effectiveID}
	withSession := fresh
	withSession.HasConversation = true

	noPlaceholder := func(name string, cmd []string) {
		t.Helper()
		for _, arg := range cmd {
			if strings.Contains(arg, "{session_id}") {
				t.Fatalf("%s 命令残留占位符: %v", name, cmd)
			}
		}
	}

	// Claude Code：首次启动用有效会话 ID；有记录用记录 ID；无记录回退有效会话 ID
	claudeFresh := LaunchCommand(fresh, claude, helpers, LaunchOptions{})
	noPlaceholder("Claude 首次启动", claudeFresh)
	if !containsPair(claudeFresh, "--session-id", effectiveID) {
		t.Fatalf("Claude 首次启动应使用有效会话 ID: %v", claudeFresh)
	}
	claudeResume := LaunchCommand(withSession, claude, helpers, LaunchOptions{ConversationID: "conv-99"})
	noPlaceholder("Claude 恢复", claudeResume)
	if !containsPair(claudeResume, "--resume", "conv-99") {
		t.Fatalf("Claude 恢复应使用记录的会话 ID: %v", claudeResume)
	}
	claudeFallback := LaunchCommand(withSession, claude, helpers, LaunchOptions{})
	noPlaceholder("Claude 无记录恢复", claudeFallback)
	if !containsPair(claudeFallback, "--resume", effectiveID) {
		t.Fatalf("Claude 无记录恢复应使用有效会话 ID: %v", claudeFallback)
	}

	// Codex：首次启动不带恢复参数；有记录恢复指定 ID；无记录冷启动且不出现 --last
	codexFresh := LaunchCommand(fresh, codex, helpers, LaunchOptions{})
	noPlaceholder("Codex 首次启动", codexFresh)
	if slices.Contains(codexFresh, "resume") || slices.Contains(codexFresh, "--last") {
		t.Fatalf("Codex 首次启动不应带恢复参数: %v", codexFresh)
	}
	codexResume := LaunchCommand(withSession, codex, helpers, LaunchOptions{ConversationID: "cx-42"})
	noPlaceholder("Codex 恢复", codexResume)
	if !containsPair(codexResume, "resume", "cx-42") || slices.Contains(codexResume, "--last") {
		t.Fatalf("Codex 恢复应使用记录的会话 ID: %v", codexResume)
	}
	codexFallback := LaunchCommand(withSession, codex, helpers, LaunchOptions{})
	noPlaceholder("Codex 无记录冷启动", codexFallback)
	if slices.Contains(codexFallback, "resume") || slices.Contains(codexFallback, "--last") {
		t.Fatalf("Codex 无记录时应冷启动且不含 --last: %v", codexFallback)
	}

	// AGY：首次启动不带恢复参数；有记录用 --conversation；无记录冷启动且不出现 --continue
	agyFresh := LaunchCommand(fresh, agy, helpers, LaunchOptions{})
	noPlaceholder("AGY 首次启动", agyFresh)
	if slices.Contains(agyFresh, "--conversation") || slices.Contains(agyFresh, "--continue") {
		t.Fatalf("AGY 首次启动不应带恢复参数: %v", agyFresh)
	}
	agyResume := LaunchCommand(withSession, agy, helpers, LaunchOptions{ConversationID: "agy-77"})
	noPlaceholder("AGY 恢复", agyResume)
	if !containsPair(agyResume, "--conversation", "agy-77") || slices.Contains(agyResume, "--continue") {
		t.Fatalf("AGY 恢复应使用记录的会话 ID: %v", agyResume)
	}
	agyFallback := LaunchCommand(withSession, agy, helpers, LaunchOptions{})
	noPlaceholder("AGY 无记录冷启动", agyFallback)
	if slices.Contains(agyFallback, "--conversation") || slices.Contains(agyFallback, "--continue") {
		t.Fatalf("AGY 无记录时应冷启动且不含 --continue: %v", agyFallback)
	}

	// Pi：启动与恢复都使用有效会话 ID
	piFresh := LaunchCommand(fresh, pi, helpers, LaunchOptions{})
	noPlaceholder("Pi 首次启动", piFresh)
	if !containsPair(piFresh, "--session-id", effectiveID) {
		t.Fatalf("Pi 启动应使用有效会话 ID: %v", piFresh)
	}
	piResume := LaunchCommand(withSession, pi, helpers, LaunchOptions{ConversationID: "pi-conv"})
	noPlaceholder("Pi 恢复", piResume)
	if !containsPair(piResume, "--session-id", effectiveID) || slices.Contains(piResume, "pi-conv") {
		t.Fatalf("Pi 恢复应忽略钩子记录并沿用有效会话 ID: %v", piResume)
	}

	// 编码子代理：剥离所有会话绑定参数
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

	check("Bot 启动", trustArguments(protocol.IntegrationCodex, ws, shared))
	check("子代理启动", subagentTrustArguments(protocol.IntegrationCodex, ws))
}
