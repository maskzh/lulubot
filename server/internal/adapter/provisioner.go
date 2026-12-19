package adapter

import (
	"crypto/md5"
	"encoding/hex"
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
	// scheduleSessionHashBytes 独立定时任务终端名后缀使用的 MD5 字节数（4 字节 = 8 位十六进制）。
	scheduleSessionHashBytes = 4
	// scheduleSessionScope 派生定时任务会话 UUID 使用的作用域标识。
	scheduleSessionScope = "schedule"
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

// AgyJSONObject 编码为 agy mcp_config.json 条目（HTTP 字段名为 serverUrl）。
func (s MCPServerSpec) AgyJSONObject() map[string]any {
	if s.URL == "" {
		return s.JSONObject()
	}
	entry := map[string]any{"serverUrl": s.URL}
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
}

// PrepareWorkspace 幂等准备 Bot 工作区：MCP 注入、过程与记忆钩子、共享 Skills 软链、指令托管块。
func PrepareWorkspace(opts PrepareOptions) error {
	workspace := opts.Bot.WorkspacePath
	if err := os.MkdirAll(workspace, 0o755); err != nil {
		return err
	}
	homeDir := opts.HomeDir
	if homeDir == "" {
		homeDir = os.Getenv(store.HomeEnvName)
	}

	servers := opts.Helpers.MCPServers(opts.Bot.ID, "", homeDir)
	enabledMCPs := toSet(opts.Bot.EnabledMCPs)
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
	_ = WriteProgressHookScript(opts.Bot.ID, opts.Helpers.LulubotPath, workspace, homeDir)

	// 会话启动记忆召回钩子：有内置 ai-memory 且记忆工具组开启时写入
	recallsMemory := false
	if opts.Helpers.MemoryPath != "" && opts.MemoryLocation != nil && IsBotToolGroupEnabled(opts.Bot, protocol.ToolGroupMemory) {
		if err := WriteMemoryBootScript(opts.Bot.MemoryNamespace, opts.Helpers.MemoryPath, *opts.MemoryLocation, workspace); err == nil {
			recallsMemory = true
		}
	}

	switch opts.Agent.Integration {
	case protocol.IntegrationClaudeCode:
		claudeServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.MCPServers(opts.Bot.ID, claudeSessionHeaderValue, homeDir) {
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
		statusLineCmd, _ := WriteStatusLineScript(workspace, opts.Bot.ID, opts.Helpers.LulubotPath, homeDir)
		mergeProgressHooks(localSettings, workspace, recallsMemory, statusLineCmd)

	case protocol.IntegrationCodex:
		mergeProgressHooks(filepath.Join(workspace, ".codex", "hooks.json"), workspace, recallsMemory, "")

	case protocol.IntegrationAgy:
		agyServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.StdioMCPServers(opts.Bot.ID, homeDir) {
			agyServers[k] = v
		}
		if err := installAgyPlugin(agyServers, workspace, recallsMemory, filepath.Join(workspace, ".agents", "plugins")); err != nil {
			return err
		}

	case protocol.IntegrationPi:
		piServers := cloneSpecs(servers)
		for k, v := range opts.Helpers.MCPServers(opts.Bot.ID, piSessionHeaderValue, homeDir) {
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
		if err := WritePiExtension(workspace); err != nil {
			return err
		}
	}

	if opts.SharedSkillsDir != "" {
		targetSkillsDir := filepath.Join(workspace, SkillsRelativePath(opts.Agent.Integration))
		if err := linkSharedSkills(opts.Bot, opts.SharedSkillsDir, targetSkillsDir); err != nil {
			return err
		}
	}

	tmpl := opts.InstructionsTemplate
	if strings.TrimSpace(tmpl) == "" {
		tmpl = DefaultInstructionsTemplate
	}
	body := RenderInstructions(tmpl, opts.Bot, opts.SharedWorkspacePath)
	return UpsertInstructionsFile(filepath.Join(workspace, DefaultInstructionsFileName), body)
}

// LaunchOptions 生成 Bot 主会话或定时会话启动命令的可选参数。
type LaunchOptions struct {
	ConversationID      string
	SharedWorkspacePath string
	HomeDir             string
}

// SessionIDPlaceholder 外部 Agent 启动 / 恢复命令模板中的会话 ID 占位符。
const SessionIDPlaceholder = "{session_id}"

// codexResumeLastFlag Codex 无钩子会话记录时恢复最近一次会话的参数。
const codexResumeLastFlag = "--last"

// agyResumeContinueFlag Antigravity 无钩子会话记录时恢复最近一次会话的参数。
const agyResumeContinueFlag = "--continue"

// LaunchCommand 为 Bot 生成启动命令。
func LaunchCommand(bot protocol.Bot, agent protocol.ExternalAgent, helpers Helpers, opts LaunchOptions) []string {
	template := agent.Command
	if bot.HasConversation && len(agent.ResumeCommand) > 0 {
		template = agent.ResumeCommand
	}
	// 会话 ID 优先取钩子上报的记录；无记录时 Claude Code / Pi 用有效会话 ID，Codex / AGY 用各自 CLI 的最近会话参数
	sessionID := EffectiveSessionID(bot)
	switch agent.Integration {
	case protocol.IntegrationClaudeCode:
		if bot.HasConversation && opts.ConversationID != "" {
			sessionID = opts.ConversationID
		}
	case protocol.IntegrationCodex:
		if opts.ConversationID != "" {
			sessionID = opts.ConversationID
		} else if bot.HasConversation {
			sessionID = codexResumeLastFlag
		}
	case protocol.IntegrationAgy:
		if opts.ConversationID != "" {
			sessionID = opts.ConversationID
		} else if bot.HasConversation {
			sessionID = agyResumeContinueFlag
		}
	case protocol.IntegrationPi:
		sessionID = EffectiveSessionID(bot)
	}
	argv := ResumingTemplate(template, sessionID, agent.Integration)
	if len(argv) == 0 {
		return nil
	}
	argv = append(argv, trustArguments(agent.Integration, bot.WorkspacePath, opts.SharedWorkspacePath)...)
	argv = append(argv, ModelAndEffortArguments(agent.Integration, derefTrimmed(bot.Model), derefTrimmed(bot.Effort))...)
	if agent.Integration == protocol.IntegrationCodex {
		homeDir := opts.HomeDir
		if homeDir == "" {
			homeDir = os.Getenv(store.HomeEnvName)
		}
		argv = append(argv, codexMCPArguments(helpers.MCPServers(bot.ID, bot.HerdrSessionName, homeDir))...)
	}

	extraEnv := append([]string(nil), nonInteractiveEnvironment...)
	extraEnv = append(extraEnv, SessionKeyEnvName+"="+bot.HerdrSessionName)
	switch agent.Integration {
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

// ResumingTemplate 将模板中的 {session_id} 替换为 sessionID；AGY 无记录时把 --conversation {session_id} 整体换成 --continue。
func ResumingTemplate(template []string, sessionID string, integration protocol.AgentIntegration) []string {
	if integration == protocol.IntegrationAgy {
		out := make([]string, 0, len(template))
		for i := 0; i < len(template); i++ {
			if i+1 < len(template) && template[i] == "--conversation" && strings.Contains(template[i+1], SessionIDPlaceholder) {
				if sessionID == agyResumeContinueFlag {
					out = append(out, agyResumeContinueFlag)
				} else {
					out = append(out, "--conversation", strings.ReplaceAll(template[i+1], SessionIDPlaceholder, sessionID))
				}
				i++
				continue
			}
			out = append(out, strings.ReplaceAll(template[i], SessionIDPlaceholder, sessionID))
		}
		return out
	}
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

// EffectiveSessionID 返回 Bot 传给外部 Agent 的有效会话 UUID（旧记录未设 sessionId 时沿用 bot.ID）。
func EffectiveSessionID(bot protocol.Bot) string {
	if bot.SessionID != nil && *bot.SessionID != "" {
		return *bot.SessionID
	}
	return bot.ID
}

// ScheduleSession 派生独立定时任务后台会话所使用的 Bot 视图（保持与 Swift Bot.scheduleSession 一致）。
func ScheduleSession(bot protocol.Bot, schedule protocol.BotSchedule, hasConversation bool) protocol.Bot {
	session := bot
	if bot.ScheduleAgentID != nil && *bot.ScheduleAgentID != "" {
		session.AgentID = *bot.ScheduleAgentID
	}
	session.HerdrSessionName = ScheduleSessionName(bot.HerdrSessionName, schedule.ID)
	sid := DerivedSessionID(bot.ID, fmt.Sprintf("%s/%s/%d", scheduleSessionScope, schedule.ID, schedule.SessionEpoch))
	session.SessionID = &sid
	session.HasConversation = hasConversation
	return session
}

// ScheduleSessionName 生成独立定时任务后台会话的终端名：`<base>-sched-<md5前4字节hex>`。
func ScheduleSessionName(base, scheduleID string) string {
	sum := md5.Sum([]byte(scheduleID))
	return base + ScheduleSessionMarker + hex.EncodeToString(sum[:scheduleSessionHashBytes])
}

// IsScheduleSessionName 判断终端名是否属于指定 Bot 的独立定时任务后台会话。
func IsScheduleSessionName(name, base string) bool {
	return strings.HasPrefix(name, base+ScheduleSessionMarker)
}

// DerivedSessionID 基于 botID 与 scope 派生 RFC 4122 v3（MD5）UUID，与 Swift Bot.derivedSessionId 字节一致。
func DerivedSessionID(botID, scope string) string {
	bytes := md5.Sum([]byte(botID + "/" + scope))
	bytes[6] = (bytes[6] & 0x0F) | 0x30
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		bytes[0:4], bytes[4:6], bytes[6:8], bytes[8:10], bytes[10:16])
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

func trustArguments(integration protocol.AgentIntegration, workspace, sharedWorkspacePath string) []string {
	paths := trustPaths(workspace)
	var sharedPaths []string
	if strings.TrimSpace(sharedWorkspacePath) != "" {
		sharedPaths = trustPaths(sharedWorkspacePath)
	}
	switch integration {
	case protocol.IntegrationCodex:
		args := make([]string, 0, 4)
		if len(paths) > 0 {
			args = append(args, "-c", codexTrustProjectsArg(paths))
		}
		if len(sharedPaths) > 0 {
			quoted := make([]string, len(sharedPaths))
			for i, p := range sharedPaths {
				quoted[i] = tomlQuoted(p)
			}
			args = append(args, "-c", "sandbox_workspace_write.writable_roots=["+strings.Join(quoted, ",")+"]")
		}
		return args
	case protocol.IntegrationAgy:
		allow := []string{fmt.Sprintf("mcp(%s_%s/*)", AgyPluginName, ManagedMCPServerName)}
		trusted := uniqueSorted(append(append([]string(nil), paths...), sharedPaths...))
		settings := map[string]any{
			"trustedWorkspaces": trusted,
			"permissions":       map[string]any{"allow": allow},
		}
		return []string{"--settings", mustCompactJSON(settings)}
	case protocol.IntegrationClaudeCode:
		args := []string{
			"--allowedTools", "mcp__" + ManagedMCPServerName,
			"--disallowedTools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode",
		}
		if len(sharedPaths) > 0 {
			var allow []string
			for _, p := range sharedPaths {
				norm := p
				for len(norm) > 1 && strings.HasSuffix(norm, "/") {
					norm = norm[:len(norm)-1]
				}
				pattern := "/" + norm + "/**"
				if norm == "/" {
					pattern = "//**"
				}
				for _, tool := range claudeSharedDirectoryTools {
					allow = append(allow, fmt.Sprintf("%s(%s)", tool, pattern))
				}
			}
			settings := map[string]any{
				"permissions": map[string]any{
					"additionalDirectories": sharedPaths,
					"allow":                 allow,
				},
			}
			args = append(args, "--settings", mustCompactJSON(settings))
		}
		return args
	case protocol.IntegrationPi:
		return []string{"--approve"}
	default:
		return nil
	}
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
