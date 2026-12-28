package adapter

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 工作区准备与 Agent 接入常量。
const (
	// RenderCardTimeoutSeconds blocking 交互卡片的 MCP 工具超时秒数（30 分钟）。
	RenderCardTimeoutSeconds = 30 * 60
	// claudeInstructionFilesMode Claude Code 无 CLAUDE.md 时自动加载 AGENTS.md 的配置值。
	claudeInstructionFilesMode = "claude-md-or-agents-md"
	// AgyPluginName agy 工作区插件目录名。
	AgyPluginName = "lulubot"
	// ManagedMCPServerName LuluBot 注入给各 Agent 的内置 MCP 服务名。
	ManagedMCPServerName = "lulubot"
	// retiredMemoryMCPName 早期独立 memory MCP 服务名，重新准备时自动清理。
	retiredMemoryMCPName = "memory"
	// claudeSessionHeaderValue Claude Code .mcp.json 中展开会话终端名的模板值。
	claudeSessionHeaderValue = "${" + SessionKeyEnvName + ":-}"
	// piSessionHeaderValue Pi .pi/mcp.json 中展开会话终端名的模板值。
	piSessionHeaderValue = "${" + SessionKeyEnvName + "}"
)

var (
	// nonInteractiveEnvironment 无人值守 Bot 终端的环境变量（防止 git 弹出交互提示卡死）。
	nonInteractiveEnvironment = []string{"GIT_TERMINAL_PROMPT=0", "GIT_EDITOR=true"}
	// claudeSharedDirectoryTools Claude Code 对共享协作目录预放行的文件工具。
	claudeSharedDirectoryTools = []string{"Read", "Edit", "Write"}
)

// Helpers 描述服务端托管的辅助程序路径与本机 MCP 接入信息。
type Helpers struct {
	// LulubotPath 单二进制 lulubot 路径（提供 mcp / hook / statusline 子命令）。
	LulubotPath string
	// MemoryPath 内置 ai-memory 路径（为空时跳过记忆召回钩子）。
	MemoryPath string
	// MCPHTTP 本机共享 HTTP MCP 入口（为空时退回 stdio 进程模式）。
	MCPHTTP *mcp.MCPHTTPAccess
}

// BuildID 返回当前 lulubot 可执行文件的构建标识（大小 + 修改时间戳）。
func (h Helpers) BuildID() string {
	if strings.TrimSpace(h.LulubotPath) == "" {
		return ""
	}
	info, err := os.Stat(h.LulubotPath)
	if err != nil {
		return ""
	}
	return fmt.Sprintf("%d-%d", info.Size(), info.ModTime().Unix())
}

// MCPServerSpec 表示单个 MCP 服务的接入配置（stdio 或 HTTP）。
type MCPServerSpec struct {
	Command string
	Args    []string
	Env     map[string]string
	URL     string
	Headers map[string]string
}

// JSONObject 编码为 Claude Code / Pi 使用的 mcpServers 条目。
func (s MCPServerSpec) JSONObject() map[string]any {
	if s.URL != "" {
		entry := map[string]any{"type": "http", "url": s.URL}
		if len(s.Headers) > 0 {
			entry["headers"] = s.Headers
		}
		return entry
	}
	args := s.Args
	if args == nil {
		args = []string{}
	}
	entry := map[string]any{"command": s.Command, "args": args}
	if len(s.Env) > 0 {
		entry["env"] = s.Env
	}
	return entry
}

// AgyJSONObject 编码为 agy mcp_config.json 条目（HTTP 字段名为 url）。
func (s MCPServerSpec) AgyJSONObject() map[string]any {
	if s.URL == "" {
		return s.JSONObject()
	}
	entry := map[string]any{"url": s.URL}
	if len(s.Headers) > 0 {
		entry["headers"] = s.Headers
	}
	return entry
}

// StdioMCPServers 返回 stdio 模式下的 lulubot MCP 服务配置。
func (h Helpers) StdioMCPServers(botID, homeDir string) map[string]MCPServerSpec {
	env := map[string]string{}
	if botID != "" {
		env["LULUBOT_BOT_ID"] = botID
	}
	if strings.TrimSpace(homeDir) != "" {
		env[store.HomeEnvName] = homeDir
	}
	return map[string]MCPServerSpec{
		ManagedMCPServerName: {
			Command: h.LulubotPath,
			Args:    []string{"mcp", "serve"},
			Env:     env,
		},
	}
}

// MCPServers 返回优先 HTTP、缺失时回退 stdio 的 lulubot MCP 服务配置。
func (h Helpers) MCPServers(botID, sessionKey, homeDir string) map[string]MCPServerSpec {
	servers := h.StdioMCPServers(botID, homeDir)
	if h.MCPHTTP != nil && botID != "" {
		headers := map[string]string{
			"Authorization": h.MCPHTTP.Authorization(),
		}
		if sessionKey != "" {
			headers[mcp.SessionHeaderName] = sessionKey
		}
		servers[ManagedMCPServerName] = MCPServerSpec{
			URL:     h.MCPHTTP.URL(botID),
			Headers: headers,
		}
	}
	return servers
}

// StartupTrustPrompt 描述 Agent 启动时上报的目录信任弹窗及自动确认按键序列。
type StartupTrustPrompt struct {
	Message string
	Keys    []string
}

// StartupTrustPromptFor 返回指定接入方式的启动目录信任自动确认策略。
func StartupTrustPromptFor(integration protocol.AgentIntegration) *StartupTrustPrompt {
	if integration == protocol.IntegrationClaudeCode {
		return &StartupTrustPrompt{
			Message: "trust this folder",
			Keys:    []string{"down", "enter"},
		}
	}
	return nil
}

// SkillsRelativePath 返回不同接入方式在 Bot 工作区内的 skills 相对目录。
func SkillsRelativePath(integration protocol.AgentIntegration) string {
	if integration == protocol.IntegrationClaudeCode {
		return ".claude/skills"
	}
	return ".agents/skills"
}

// PrepareOptions 准备工作区所需的上下文参数。
type PrepareOptions struct {
	Bot                  protocol.Bot
	Agent                protocol.ExternalAgent
	Helpers              Helpers
	SharedMCPs           []protocol.SharedMCPServer
	SharedSkillsDir      string
	MemoryLocation       *memory.Location
	SharedWorkspacePath  string
	HomeDir              string
	InstructionsTemplate string
	Project              *ProjectContext
	MemoryNamespaces     []string
	// SessionKey 会话当前代次终端名（写入 agy 等不支持环境变量展开的 MCP 请求头）。
	SessionKey string
}

// threadSessionKey 返回会话当前代次终端名：优先运行意图中的终端名，缺失时按代次推导。
func threadSessionKey(thread protocol.Thread) string {
	if thread.Run != nil && thread.Run.TerminalName != "" {
		return thread.Run.TerminalName
	}
	return protocol.ThreadTerminalName(thread.ID, max(thread.Generation, 1))
}

// PrepareWorkspace 幂等准备 Bot 工作区：MCP 注入、过程与记忆钩子、共享 Skills 软链、指令托管块。
func PrepareWorkspace(opts PrepareOptions) error {
	return prepareWorkspaceCore(opts.Bot.WorkspacePath, opts.Bot, opts.Agent, opts, nil)
}

// ThreadPrepareOptions 准备单个会话托管运行目录所需的上下文参数。
type ThreadPrepareOptions struct {
	Thread               protocol.Thread
	Bot                  protocol.Bot
	Agent                protocol.ExternalAgent
	Helpers              Helpers
	SharedMCPs           []protocol.SharedMCPServer
	SharedSkillsDir      string
	MemoryLocation       *memory.Location
	SharedWorkspacePath  string
	HomeDir              string
	InstructionsTemplate string
	Project              *ProjectContext
	MemoryNamespaces     []string
}

// ResolveLaunchMode 按引擎能力与是否有目标目录决定新会话的启动模式。
func ResolveLaunchMode(integration protocol.AgentIntegration, targetDir *string) string {
	if targetDir != nil && strings.TrimSpace(*targetDir) != "" && integration == protocol.IntegrationClaudeCode {
		return protocol.ThreadLaunchModeDirect
	}
	return protocol.ThreadLaunchModeHosted
}

// ThreadCWD 返回会话启动时的实际工作目录（direct 模式为授权目标目录，其余为托管运行目录）。
func ThreadCWD(thread protocol.Thread, integration protocol.AgentIntegration) string {
	if thread.LaunchMode == protocol.ThreadLaunchModeDirect && integration == protocol.IntegrationClaudeCode &&
		thread.TargetDir != nil && strings.TrimSpace(*thread.TargetDir) != "" {
		return *thread.TargetDir
	}
	return thread.RunDir
}

// PrepareThreadWorkspace 幂等准备会话托管运行目录：生成指令、引擎配置与目标目录软链，绝不写入外部目标目录。
func PrepareThreadWorkspace(opts ThreadPrepareOptions) error {
	runDir := strings.TrimSpace(opts.Thread.RunDir)
	if runDir == "" {
		return fmt.Errorf("会话 %s 缺少运行目录", opts.Thread.ID)
	}
	targetDir := ""
	if opts.Thread.TargetDir != nil {
		targetDir = strings.TrimSpace(*opts.Thread.TargetDir)
	}
	if targetDir != "" && opts.Thread.LaunchMode != protocol.ThreadLaunchModeDirect {
		if err := os.MkdirAll(runDir, 0o755); err != nil {
			return err
		}
		if err := ensureTargetSymlink(runDir, targetDir); err != nil {
			return err
		}
	}
	base := PrepareOptions{
		Bot:                  opts.Bot,
		Agent:                opts.Agent,
		Helpers:              opts.Helpers,
		SharedMCPs:           opts.SharedMCPs,
		SharedSkillsDir:      opts.SharedSkillsDir,
		MemoryLocation:       opts.MemoryLocation,
		SharedWorkspacePath:  opts.SharedWorkspacePath,
		HomeDir:              opts.HomeDir,
		InstructionsTemplate: opts.InstructionsTemplate,
		Project:              opts.Project,
		MemoryNamespaces:     opts.MemoryNamespaces,
		SessionKey:           threadSessionKey(opts.Thread),
	}
	var content *string
	if filepath.Clean(runDir) != filepath.Clean(opts.Bot.WorkspacePath) {
		if data, err := os.ReadFile(filepath.Join(opts.Bot.WorkspacePath, DefaultInstructionsFileName)); err == nil {
			text := string(data)
			content = &text
		}
	}
	if err := prepareWorkspaceCore(runDir, opts.Bot, opts.Agent, base, content); err != nil {
		return err
	}
	// Claude Code 通过 RunDir 内的本地设置授予共享目录与目标目录权限，避免启动时弹出目录信任确认
	if opts.Agent.Integration == protocol.IntegrationClaudeCode {
		return mergeClaudeThreadPermissions(runDir, opts.Thread, opts.SharedWorkspacePath)
	}
	return nil
}

// ensureTargetSymlink 在托管运行目录内创建指向授权目标目录的 target 软链。
func ensureTargetSymlink(runDir, targetDir string) error {
	linkPath := filepath.Join(runDir, "target")
	if info, err := os.Lstat(linkPath); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			if existing, readErr := os.Readlink(linkPath); readErr == nil && existing == targetDir {
				return nil
			}
			if err := os.Remove(linkPath); err != nil {
				return err
			}
		} else {
			return nil
		}
	}
	return os.Symlink(targetDir, linkPath)
}

func prepareWorkspaceCore(workspace string, bot protocol.Bot, agent protocol.ExternalAgent, opts PrepareOptions, seedInstructions *string) error {
	if err := os.MkdirAll(workspace, 0o755); err != nil {
		return err
	}
	homeDir := opts.HomeDir
	if homeDir == "" {
		homeDir = os.Getenv(store.HomeEnvName)
	}

	servers := opts.Helpers.MCPServers(bot.ID, "", homeDir)
	enabledMCPs := toSet(bot.EnabledMCPs)
	managedNames := map[string]struct{}{
		ManagedMCPServerName: {},
		retiredMemoryMCPName: {},
	}
	for _, s := range opts.SharedMCPs {
		managedNames[s.Name] = struct{}{}
		if _, ok := enabledMCPs[s.Name]; ok {
			servers[s.Name] = MCPServerSpec{Command: s.Command, Args: s.Args, Env: s.Env}
		}
	}

	// 实时过程钩子：失败不影响主流程
	_ = WriteProgressHookScript(bot.ID, opts.Helpers.LulubotPath, workspace, homeDir)

	// 会话启动记忆召回钩子：有内置 ai-memory 且记忆工具组开启时写入
	recallsMemory := false
	if opts.Helpers.MemoryPath != "" && opts.MemoryLocation != nil && IsBotToolGroupEnabled(bot, protocol.ToolGroupMemory) {
		memNamespaces := opts.MemoryNamespaces
		if len(memNamespaces) == 0 {
			memNamespaces = []string{bot.MemoryNamespace}
		}
		if err := WriteMemoryBootScript(memNamespaces, opts.Helpers.MemoryPath, *opts.MemoryLocation, workspace); err == nil {
			recallsMemory = true
		}
	}

	switch agent.Integration {
	case protocol.IntegrationClaudeCode:
		claudeServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.MCPServers(bot.ID, claudeSessionHeaderValue, homeDir) {
			claudeServers[k] = v
		}
		if err := mergeMCPServers(claudeServers, managedNames, filepath.Join(workspace, ".mcp.json"), nil); err != nil {
			return err
		}
		localSettings := filepath.Join(workspace, ".claude", "settings.local.json")
		if err := mergeJSONDefaults(map[string]any{
			"enableAllProjectMcpServers": true,
			"instructionFiles":           claudeInstructionFilesMode,
		}, localSettings); err != nil {
			return err
		}
		statusLineCmd, _ := WriteStatusLineScript(workspace, bot.ID, opts.Helpers.LulubotPath, homeDir)
		mergeProgressHooks(localSettings, workspace, recallsMemory, statusLineCmd)

	case protocol.IntegrationCodex:
		mergeProgressHooks(filepath.Join(workspace, ".codex", "hooks.json"), workspace, recallsMemory, "")

	case protocol.IntegrationAgy:
		agyServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.MCPServers(bot.ID, opts.SessionKey, homeDir) {
			agyServers[k] = v
		}
		if err := installAgyPlugin(agyServers, workspace, recallsMemory, filepath.Join(workspace, ".agents", "plugins")); err != nil {
			return err
		}

	case protocol.IntegrationPi:
		piServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.MCPServers(bot.ID, piSessionHeaderValue, homeDir) {
			piServers[k] = v
		}
		if err := mergeMCPServers(piServers, managedNames, filepath.Join(workspace, ".pi", "mcp.json"), func(name string, spec MCPServerSpec) map[string]any {
			entry := spec.JSONObject()
			if name == ManagedMCPServerName {
				entry["exposure"] = "direct"
				entry["timeout"] = RenderCardTimeoutSeconds
			}
			return entry
		}); err != nil {
			return err
		}
		if err := os.MkdirAll(filepath.Join(workspace, "sessions"), 0o755); err != nil {
			return err
		}
		if err := WritePiExtension(workspace); err != nil {
			return err
		}
	}

	if opts.SharedSkillsDir != "" {
		targetSkillsDir := filepath.Join(workspace, SkillsRelativePath(agent.Integration))
		if err := linkSharedSkills(bot, opts.SharedSkillsDir, targetSkillsDir); err != nil {
			return err
		}
	}

	if seedInstructions != nil {
		if err := util.WriteFileAtomic(filepath.Join(workspace, DefaultInstructionsFileName), []byte(*seedInstructions), 0o644); err != nil {
			return err
		}
	}
	tmpl := opts.InstructionsTemplate
	if strings.TrimSpace(tmpl) == "" {
		tmpl = DefaultInstructionsTemplate
	}
	body := RenderInstructions(tmpl, bot, opts.SharedWorkspacePath)
	if opts.Project != nil {
		if projectBlock := RenderProjectInstructions(*opts.Project); projectBlock != "" {
			body = strings.TrimSpace(body) + "\n\n" + projectBlock
		}
	}
	if err := UpsertInstructionsFile(filepath.Join(workspace, DefaultInstructionsFileName), body); err != nil {
		return err
	}
	return ensureClaudeInstructionsLink(workspace)
}

// ensureClaudeInstructionsLink 在运行目录内维护 CLAUDE.md -> AGENTS.md 软链（保留用户已有普通文件）。
func ensureClaudeInstructionsLink(workspace string) error {
	linkPath := filepath.Join(workspace, ClaudeInstructionsFileName)
	if info, err := os.Lstat(linkPath); err == nil {
		if info.Mode()&os.ModeSymlink == 0 {
			return nil
		}
		if target, readErr := os.Readlink(linkPath); readErr == nil && target == DefaultInstructionsFileName {
			return nil
		}
		if err := os.Remove(linkPath); err != nil {
			return err
		}
	}
	return os.Symlink(DefaultInstructionsFileName, linkPath)
}

// LaunchOptions 生成会话启动命令的可选参数。
type LaunchOptions struct {
	SharedWorkspacePath string
	HomeDir             string
	// NewSession 首次启动 claude-code / pi 时使用 --session-id 创建预分配会话，否则按已绑定会话恢复。
	NewSession bool
}

// SessionIDPlaceholder 外部 Agent 启动 / 恢复命令模板中的会话 ID 占位符。
const SessionIDPlaceholder = "{session_id}"

// LaunchCommand 为指定会话生成启动命令（按 LaunchMode 与引擎能力矩阵拼装参数）。
func LaunchCommand(thread protocol.Thread, bot protocol.Bot, agent protocol.ExternalAgent, helpers Helpers, opts LaunchOptions) []string {
	integration := agent.Integration
	terminalName := threadSessionKey(thread)
	sessionID := thread.Session.ExternalID
	template := agent.Command
	switch integration {
	case protocol.IntegrationClaudeCode, protocol.IntegrationPi:
		if !opts.NewSession && thread.Session.State == protocol.ThreadSessionBound && sessionID != "" && len(agent.ResumeCommand) > 0 {
			template = agent.ResumeCommand
		}
	case protocol.IntegrationCodex, protocol.IntegrationAgy:
		// 只在已绑定真实外部会话 ID 时恢复，未绑定冷启动新会话，避免串到最近一次会话
		if thread.Session.State == protocol.ThreadSessionBound && sessionID != "" && len(agent.ResumeCommand) > 0 {
			template = agent.ResumeCommand
		}
	default:
		if thread.Session.State == protocol.ThreadSessionBound && sessionID != "" && len(agent.ResumeCommand) > 0 {
			template = agent.ResumeCommand
		}
	}
	argv := ResumingTemplate(template, sessionID)
	if len(argv) == 0 {
		return nil
	}
	runDir := thread.RunDir
	cwd := ThreadCWD(thread, integration)
	argv = append(argv, threadTrustArguments(integration, thread, cwd, opts.SharedWorkspacePath)...)
	argv = append(argv, ModelAndEffortArguments(integration, derefTrimmed(bot.Model), derefTrimmed(bot.Effort))...)
	homeDir := opts.HomeDir
	if homeDir == "" {
		homeDir = os.Getenv(store.HomeEnvName)
	}

	switch integration {
	case protocol.IntegrationClaudeCode:
		if thread.LaunchMode == protocol.ThreadLaunchModeDirect && thread.TargetDir != nil && strings.TrimSpace(*thread.TargetDir) != "" {
			argv = append(argv,
				"--append-system-prompt-file", filepath.Join(runDir, DefaultInstructionsFileName),
				"--mcp-config", filepath.Join(runDir, ".mcp.json"),
				"--settings", filepath.Join(runDir, ".claude", "settings.local.json"),
			)
		}
	case protocol.IntegrationPi:
		argv = append(argv,
			"--append-system-prompt", filepath.Join(runDir, DefaultInstructionsFileName),
			"--session-dir", filepath.Join(runDir, "sessions"),
		)
	case protocol.IntegrationCodex:
		argv = append(argv, codexMCPArguments(helpers.MCPServers(bot.ID, terminalName, homeDir))...)
	}

	extraEnv := append([]string(nil), nonInteractiveEnvironment...)
	extraEnv = append(extraEnv, SessionKeyEnvName+"="+terminalName)
	extraEnv = append(extraEnv, ThreadKindEnvName+"="+thread.Kind)
	switch integration {
	case protocol.IntegrationCodex:
		argv = append(argv,
			"-c", fmt.Sprintf("mcp_servers.%s.tool_timeout_sec=%d", ManagedMCPServerName, RenderCardTimeoutSeconds),
			"-c", "features.codex_hooks=true",
		)
	case protocol.IntegrationClaudeCode:
		extraEnv = append(extraEnv, "MCP_TOOL_TIMEOUT="+strconv.Itoa(RenderCardTimeoutSeconds*1000))
	case protocol.IntegrationPi:
		extraEnv = append(extraEnv, "PI_PROGRAM_STATUS=1")
	}

	out := make([]string, 0, 1+len(extraEnv)+len(argv))
	out = append(out, envBinaryPath)
	out = append(out, extraEnv...)
	out = append(out, argv...)
	return out
}

// SubagentLaunchOptions 编码子代理启动命令的可选参数（支持透传 model 与 effort）。
type SubagentLaunchOptions struct {
	// Model 可选模型 ID；非空时为对应 Agent 透传 --model 参数。
	Model string
	// Effort 可选思考等级；非空且目标 Agent 支持时按其 CLI 规范透传。
	Effort string
}

// SubagentLaunchCommand 为编码子代理生成启动命令：去掉主会话绑定参数、仅追加目录信任与可选模型/思考等级参数。
func SubagentLaunchCommand(agent protocol.ExternalAgent, cwd string, opts SubagentLaunchOptions) []string {
	argv := StripSessionBindingArguments(agent.Command)
	if len(argv) == 0 {
		return nil
	}
	argv = append(argv, subagentTrustArguments(agent.Integration, cwd)...)
	argv = append(argv, ModelAndEffortArguments(agent.Integration, opts.Model, opts.Effort)...)
	return argv
}

// ResumingTemplate 将模板中的 {session_id} 占位符替换为 sessionID。
func ResumingTemplate(template []string, sessionID string) []string {
	out := make([]string, len(template))
	for i, arg := range template {
		out[i] = strings.ReplaceAll(arg, SessionIDPlaceholder, sessionID)
	}
	return out
}

// StripSessionBindingArguments 去除主 Bot 会话绑定参数（--session-id / --resume / --conversation {session_id} 等）。
func StripSessionBindingArguments(command []string) []string {
	out := make([]string, 0, len(command))
	for i := 0; i < len(command); {
		arg := command[i]
		if (arg == "--session-id" || arg == "--resume" || arg == "--conversation") && i+1 < len(command) && strings.Contains(command[i+1], SessionIDPlaceholder) {
			i += 2
			continue
		}
		if strings.Contains(arg, SessionIDPlaceholder) {
			i++
			continue
		}
		out = append(out, arg)
		i++
	}
	return out
}

func codexTrustProjectsArg(paths []string) string {
	entries := make([]string, len(paths))
	for i, p := range paths {
		entries[i] = fmt.Sprintf(`%s={trust_level="trusted"}`, tomlQuoted(p))
	}
	return "projects={" + strings.Join(entries, ",") + "}"
}

func subagentTrustArguments(integration protocol.AgentIntegration, workspace string) []string {
	paths := trustPaths(workspace)
	switch integration {
	case protocol.IntegrationCodex:
		if len(paths) == 0 {
			return nil
		}
		return []string{"-c", codexTrustProjectsArg(paths)}
	case protocol.IntegrationAgy:
		return []string{"--settings", mustCompactJSON(map[string]any{"trustedWorkspaces": paths})}
	case protocol.IntegrationPi:
		return []string{"--approve"}
	default:
		return nil
	}
}

// threadExtraTrustPaths 返回会话需要额外授权（非 cwd）的目录：sharedPaths 为跨 Bot 共享目录，
// targetPaths 为目标目录（hosted 模式额外包含 RunDir/target 软链）。
func threadExtraTrustPaths(thread protocol.Thread, sharedWorkspacePath string) (sharedPaths, targetPaths []string) {
	runDir := thread.RunDir
	targetDir := ""
	if thread.TargetDir != nil {
		targetDir = strings.TrimSpace(*thread.TargetDir)
	}
	if targetDir != "" {
		targetPaths = trustPaths(targetDir)
		if thread.LaunchMode != protocol.ThreadLaunchModeDirect {
			targetPaths = append(targetPaths, filepath.Join(runDir, "target"))
		}
	}
	if strings.TrimSpace(sharedWorkspacePath) != "" {
		sharedPaths = trustPaths(sharedWorkspacePath)
	}
	return sharedPaths, targetPaths
}

// threadTrustArguments 生成会话启动时的目录信任与授权参数（兼容 hosted 与 direct 模式）。
func threadTrustArguments(integration protocol.AgentIntegration, thread protocol.Thread, cwd, sharedWorkspacePath string) []string {
	basePaths := trustPaths(cwd)
	sharedPaths, targetPaths := threadExtraTrustPaths(thread, sharedWorkspacePath)
	switch integration {
	case protocol.IntegrationCodex:
		args := make([]string, 0, 6)
		paths := uniqueSorted(append(append([]string(nil), basePaths...), targetPaths...))
		if len(paths) > 0 {
			args = append(args, "-c", codexTrustProjectsArg(paths))
		}
		writable := uniqueSorted(append(append([]string(nil), sharedPaths...), targetPaths...))
		if len(writable) > 0 {
			quoted := make([]string, len(writable))
			for i, p := range writable {
				quoted[i] = tomlQuoted(p)
			}
			args = append(args, "-c", "sandbox_workspace_write.writable_roots=["+strings.Join(quoted, ",")+"]")
		}
		return args
	case protocol.IntegrationAgy:
		allow := []string{fmt.Sprintf("mcp(%s_%s/*)", AgyPluginName, ManagedMCPServerName)}
		trusted := uniqueSorted(append(append(append([]string(nil), basePaths...), targetPaths...), sharedPaths...))
		settings := map[string]any{
			"trustedWorkspaces": trusted,
			"permissions":       map[string]any{"allow": allow},
		}
		return []string{"--settings", mustCompactJSON(settings)}
	case protocol.IntegrationClaudeCode:
		// Claude Code 不使用 --add-dir（会弹出交互式目录信任确认），
		// 共享目录与目标目录通过 RunDir/.claude/settings.local.json 的 permissions 授权
		return []string{
			"--allowedTools", "mcp__" + ManagedMCPServerName,
			"--disallowedTools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode",
		}
	case protocol.IntegrationPi:
		return []string{"--approve"}
	default:
		return nil
	}
}

// claudeThreadSettingsPath 返回会话 RunDir 内的 Claude Code 本地设置路径。
func claudeThreadSettingsPath(runDir string) string {
	return filepath.Join(runDir, ".claude", "settings.local.json")
}

// claudePermissionPattern 生成 Claude Code 绝对路径权限模式（如 //Users/name/dir/**）。
func claudePermissionPattern(dir string) string {
	if !filepath.IsAbs(dir) {
		if abs, err := filepath.Abs(dir); err == nil {
			dir = abs
		}
	}
	return "//" + strings.TrimPrefix(filepath.ToSlash(filepath.Clean(dir)), "/") + "/**"
}

// mergeClaudeThreadPermissions 将共享目录与目标目录的 additionalDirectories 与 allow 权限合并写入会话本地设置，
// 供 hosted（cwd 为 RunDir，自动加载 .claude/settings.local.json）与 direct（经 --settings 显式加载）两种模式使用。
func mergeClaudeThreadPermissions(runDir string, thread protocol.Thread, sharedWorkspacePath string) error {
	if strings.TrimSpace(runDir) == "" {
		return nil
	}
	sharedPaths, targetPaths := threadExtraTrustPaths(thread, sharedWorkspacePath)
	extraDirs := uniqueSorted(append(append([]string(nil), sharedPaths...), targetPaths...))
	if len(extraDirs) == 0 {
		return nil
	}
	allow := make([]string, 0, len(extraDirs)*3)
	for _, dir := range extraDirs {
		pattern := claudePermissionPattern(dir)
		allow = append(allow, "Read("+pattern+")", "Edit("+pattern+")", "Write("+pattern+")")
	}
	allow = uniqueSorted(allow)
	settingsPath := claudeThreadSettingsPath(runDir)
	current, err := readJSONObject(settingsPath)
	if err != nil {
		return err
	}
	permissions, _ := current["permissions"].(map[string]any)
	if permissions == nil {
		permissions = map[string]any{}
	}
	existingDirs := jsonStringList(permissions["additionalDirectories"])
	existingAllow := jsonStringList(permissions["allow"])
	mergedDirs := mergeStringListPreservingOrder(existingDirs, extraDirs)
	mergedAllow := mergeStringListPreservingOrder(existingAllow, allow)
	if slices.Equal(existingDirs, mergedDirs) && slices.Equal(existingAllow, mergedAllow) {
		return nil
	}
	permissions["additionalDirectories"] = mergedDirs
	permissions["allow"] = mergedAllow
	current["permissions"] = permissions
	return writeJSONPretty(settingsPath, current)
}

// jsonStringList 读取设置 JSON 中的字符串数组。
func jsonStringList(value any) []string {
	switch v := value.(type) {
	case []any:
		out := make([]string, 0, len(v))
		for _, item := range v {
			if s, ok := item.(string); ok {
				out = append(out, s)
			}
		}
		return out
	case []string:
		return append([]string(nil), v...)
	default:
		return nil
	}
}

// mergeStringListPreservingOrder 保留已有顺序追加新增项（去重）。
func mergeStringListPreservingOrder(existing, additions []string) []string {
	out := append([]string(nil), existing...)
	for _, item := range additions {
		if item != "" && !slices.Contains(out, item) {
			out = append(out, item)
		}
	}
	return out
}

func trustPaths(workspace string) []string {
	paths := []string{workspace}
	if resolved, err := filepath.EvalSymlinks(workspace); err == nil && resolved != "" {
		paths = append(paths, resolved)
	}
	return uniqueSorted(paths)
}

func codexMCPArguments(servers map[string]MCPServerSpec) []string {
	names := make([]string, 0, len(servers))
	for name := range servers {
		names = append(names, name)
	}
	sort.Strings(names)
	var args []string
	for _, name := range names {
		spec := servers[name]
		if spec.URL != "" {
			args = append(args, "-c", fmt.Sprintf("mcp_servers.%s.url=%s", name, tomlQuoted(spec.URL)))
			if len(spec.Headers) > 0 {
				args = append(args, "-c", fmt.Sprintf("mcp_servers.%s.http_headers=%s", name, tomlInlineTable(spec.Headers, true)))
			}
			continue
		}
		quotedArgs := make([]string, len(spec.Args))
		for i, a := range spec.Args {
			quotedArgs[i] = tomlQuoted(a)
		}
		args = append(args,
			"-c", fmt.Sprintf("mcp_servers.%s.command=%s", name, tomlQuoted(spec.Command)),
			"-c", fmt.Sprintf("mcp_servers.%s.args=[%s]", name, strings.Join(quotedArgs, ",")),
		)
		if len(spec.Env) > 0 {
			args = append(args, "-c", fmt.Sprintf("mcp_servers.%s.env=%s", name, tomlInlineTable(spec.Env, false)))
		}
	}
	return args
}

func tomlQuoted(value string) string {
	escaped := strings.ReplaceAll(value, `\`, `\\`)
	escaped = strings.ReplaceAll(escaped, `"`, `\"`)
	return `"` + escaped + `"`
}

func tomlInlineTable(values map[string]string, quoteKeys bool) string {
	keys := make([]string, 0, len(values))
	for k := range values {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, len(keys))
	for i, k := range keys {
		keyPart := k
		if quoteKeys {
			keyPart = tomlQuoted(k)
		}
		parts[i] = keyPart + "=" + tomlQuoted(values[k])
	}
	return "{" + strings.Join(parts, ",") + "}"
}

func installAgyPlugin(servers map[string]MCPServerSpec, workspace string, recallsMemory bool, pluginsDir string) error {
	dir := filepath.Join(pluginsDir, AgyPluginName)
	if err := writeJSONPretty(filepath.Join(dir, "plugin.json"), map[string]any{
		"name":        AgyPluginName,
		"version":     "1.0.0",
		"description": "Lulu Bot：Bot 协作、回传结果、过程状态与 memory",
	}); err != nil {
		return err
	}
	mcpMap := make(map[string]any, len(servers))
	for name, spec := range servers {
		mcpMap[name] = spec.AgyJSONObject()
	}
	if err := writeJSONPretty(filepath.Join(dir, "mcp_config.json"), map[string]any{"mcpServers": mcpMap}); err != nil {
		return err
	}
	return writeJSONPretty(filepath.Join(dir, "hooks.json"), AgyHooksConfig(workspace, recallsMemory))
}

func mergeMCPServers(servers map[string]MCPServerSpec, managedNames map[string]struct{}, path string, entryFn func(string, MCPServerSpec) map[string]any) error {
	config, err := readJSONObject(path)
	if err != nil {
		config = map[string]any{}
	}
	merged := map[string]any{}
	if existing, ok := config["mcpServers"].(map[string]any); ok {
		for k, v := range existing {
			if _, managed := managedNames[k]; !managed {
				merged[k] = v
			}
		}
	}
	for name, spec := range servers {
		if entryFn != nil {
			merged[name] = entryFn(name, spec)
		} else {
			merged[name] = spec.JSONObject()
		}
	}
	config["mcpServers"] = merged
	return writeJSONPretty(path, config)
}

func mergeJSONDefaults(defaults map[string]any, path string) error {
	obj, err := readJSONObject(path)
	if err != nil {
		return err
	}
	changed := false
	for k, v := range defaults {
		if _, exists := obj[k]; !exists {
			obj[k] = v
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return writeJSONPretty(path, obj)
}

func mergeProgressHooks(path, workspace string, recallsMemory bool, statusLineCmd string) {
	current, err := readJSONObject(path)
	if err != nil {
		// 文件损坏时不覆盖也不报错，跳过钩子保证照常投递
		return
	}
	merged := MergeMemoryBootHook(MergeClaudeHooks(current, workspace), workspace, recallsMemory)
	if statusLineCmd != "" {
		MergeClaudeStatusLine(merged, statusLineCmd)
	}
	if !reflect.DeepEqual(current, merged) {
		_ = writeJSONPretty(path, merged)
	}
}

func linkSharedSkills(bot protocol.Bot, sharedSkillsDir, targetSkillsDir string) error {
	if err := os.MkdirAll(targetSkillsDir, 0o755); err != nil {
		return err
	}
	enabled := toSet(bot.EnabledSkills)
	sharedClean := filepath.Clean(sharedSkillsDir)
	sharedPrefix := sharedClean + string(filepath.Separator)

	isSharedLink := func(linkPath string) bool {
		target, err := os.Readlink(linkPath)
		if err != nil {
			return false
		}
		if !filepath.IsAbs(target) {
			target = filepath.Join(filepath.Dir(linkPath), target)
		}
		return strings.HasPrefix(filepath.Clean(target), sharedPrefix)
	}

	if entries, err := os.ReadDir(targetSkillsDir); err == nil {
		for _, entry := range entries {
			full := filepath.Join(targetSkillsDir, entry.Name())
			if !isSharedLink(full) {
				continue
			}
			_, statErr := os.Stat(full)
			if _, ok := enabled[entry.Name()]; !ok || statErr != nil {
				_ = os.Remove(full)
			}
		}
	}

	for _, skill := range bot.EnabledSkills {
		source := filepath.Join(sharedClean, skill)
		if _, err := os.Stat(source); err != nil {
			continue
		}
		dest := filepath.Join(targetSkillsDir, skill)
		if _, lerr := os.Lstat(dest); lerr == nil {
			// 用户自己的同名技能优先，不覆盖
			if !isSharedLink(dest) {
				continue
			}
			_ = os.Remove(dest)
		}
		if err := os.Symlink(source, dest); err != nil {
			return err
		}
	}
	return nil
}

func readJSONObject(path string) (map[string]any, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return map[string]any{}, nil
		}
		return nil, err
	}
	var obj map[string]any
	if err := json.Unmarshal(data, &obj); err != nil || obj == nil {
		return nil, fmt.Errorf("JSON 配置文件损坏：%s", path)
	}
	return obj, nil
}

func writeJSONPretty(path string, v any) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return util.WriteFileAtomic(path, data, 0o644)
}

func mustCompactJSON(v any) string {
	data, err := json.Marshal(v)
	if err != nil {
		return "{}"
	}
	return string(data)
}

func toSet(items []string) map[string]struct{} {
	m := make(map[string]struct{}, len(items))
	for _, s := range items {
		m[s] = struct{}{}
	}
	return m
}

func cloneSpecs(src map[string]MCPServerSpec) map[string]MCPServerSpec {
	out := make(map[string]MCPServerSpec, len(src))
	for k, v := range src {
		out[k] = v
	}
	return out
}

func uniqueSorted(items []string) []string {
	out := make([]string, 0, len(items))
	for _, item := range items {
		if item == "" || slices.Contains(out, item) {
			continue
		}
		out = append(out, item)
	}
	sort.Strings(out)
	return out
}
