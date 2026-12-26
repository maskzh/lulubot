package adapter

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 钩子脚本路径与运行参数常量。
const (
	// ProgressScriptRelPath 实时过程钩子脚本在工作区内的相对路径。
	ProgressScriptRelPath = ".lulubot/progress-hook.sh"
	// StatusLineScriptRelPath Claude Code statusLine 用量上报脚本在工作区内的相对路径。
	StatusLineScriptRelPath = ".lulubot/statusline-hook.sh"
	// legacyStatusLineScriptRelPath 兼容 Swift 版旧工作区的 statusLine 脚本相对路径。
	legacyStatusLineScriptRelPath = ".lulubot/statusline.sh"
	// MemoryBootScriptRelPath 会话启动记忆召回脚本在工作区内的相对路径。
	MemoryBootScriptRelPath = ".lulubot/memory-boot-hook.sh"
	// legacyMemoryBootScriptRelPath 兼容 Swift 版旧工作区的记忆召回脚本相对路径。
	legacyMemoryBootScriptRelPath = ".lulubot/memory-boot.sh"
	// PiExtensionRelPath Pi 项目过程扩展在工作区内的相对路径。
	PiExtensionRelPath = ".pi/extensions/lulubot-progress.ts"
	// AgyHookName agy 插件 hooks.json 中的钩子名称。
	AgyHookName = "lulubot-progress"
	// HookTimeoutSeconds 单个钩子执行的兜底超时秒数。
	HookTimeoutSeconds = 5
	// MemoryRecallLimit 会话启动召回本 Bot 与共享记忆各自的最大条数。
	MemoryRecallLimit = 10
	// SessionKeyEnvName 启动 Agent 时注入当前话题终端名的环境变量名。
	SessionKeyEnvName = "LULUBOT_SESSION_KEY"
	// ThreadKindEnvName 启动 Agent 时注入当前话题种类的环境变量名（供记忆召回脚本识别定时任务话题）。
	ThreadKindEnvName = "LULUBOT_THREAD_KIND"
	// scriptFilePerm 生成可执行钩子脚本的默认权限。
	scriptFilePerm os.FileMode = 0o755
)

// ProgressReplyType 定义实时过程钩子脚本向 Agent 回写放行内容的类型。
type ProgressReplyType string

// 实时过程钩子回写模式常量。
const (
	// ProgressReplyAllow agy PreToolUse 显式放行 JSON。
	ProgressReplyAllow ProgressReplyType = "allow"
	// ProgressReplyEmpty agy 其余事件回写空 JSON 对象。
	ProgressReplyEmpty ProgressReplyType = "empty"
	// ProgressReplyNone Claude Code / Codex 退出码 0 且无输出即放行。
	ProgressReplyNone ProgressReplyType = "none"
)

// ProgressHookScriptPath 返回工作区实时过程钩子脚本的绝对路径。
func ProgressHookScriptPath(workspace string) string {
	return filepath.Join(workspace, ProgressScriptRelPath)
}

// StatusLineScriptPath 返回工作区 statusLine 用量上报脚本的绝对路径。
func StatusLineScriptPath(workspace string) string {
	return filepath.Join(workspace, StatusLineScriptRelPath)
}

// MemoryBootScriptPath 返回工作区记忆召回脚本的绝对路径。
func MemoryBootScriptPath(workspace string) string {
	return filepath.Join(workspace, MemoryBootScriptRelPath)
}

// ProgressHookCommand 生成带放行模式的实时过程钩子执行命令字符串。
func ProgressHookCommand(workspace string, reply ProgressReplyType) string {
	return shellQuoted(ProgressHookScriptPath(workspace)) + " " + string(reply)
}

// WriteProgressHookScript 写入（或幂等更新）实时过程钩子脚本，调用单二进制 `lulubot hook`。
func WriteProgressHookScript(botID, lulubotBin, workspace, homeDir string) error {
	reportArgs := "hook --bot-id " + shellQuoted(botID)
	if strings.TrimSpace(homeDir) != "" {
		reportArgs += " --home " + shellQuoted(homeDir)
	}
	script := fmt.Sprintf(`#!/bin/sh
# Lulu Bot 自动生成：Agent 实时过程状态钩子。请勿手动修改，Lulu Bot 启动时会重新生成。
# 始终立即放行并退出；状态上报在后台异步执行，任何异常（如 Lulu Bot 已移动或卸载）都不会影响 Agent。
bin=%s
payload=$(cat 2>/dev/null)
if [ -x "$bin" ]; then
  printf '%%s' "$payload" | "$bin" %s >/dev/null 2>&1 &
fi
case "$1" in
  allow) printf '%%s\n' '{"decision":"allow"}' ;;
  empty) printf '%%s\n' '{}' ;;
esac
exit 0
`, shellQuoted(lulubotBin), reportArgs)

	return writeScriptIfChanged(ProgressHookScriptPath(workspace), script)
}

// WriteStatusLineScript 写入（或幂等更新）Claude Code statusLine 用量上报脚本，调用单二进制 `lulubot statusline`。
func WriteStatusLineScript(workspace, botID, lulubotBin, homeDir string) (string, error) {
	reportArgs := "statusline --bot-id " + shellQuoted(botID)
	if strings.TrimSpace(homeDir) != "" {
		reportArgs += " --home " + shellQuoted(homeDir)
	}
	script := fmt.Sprintf(`#!/bin/sh
# Lulu Bot 自动生成：Claude Code statusLine 用量上报脚本。请勿手动修改，Lulu Bot 启动时会重新生成。
# 始终立即退出不阻塞 Claude TUI；用量上报在后台异步执行。
bin=%s
payload=$(cat 2>/dev/null)
if [ -x "$bin" ]; then
  printf '%%s' "$payload" | "$bin" %s >/dev/null 2>&1 &
fi
exit 0
`, shellQuoted(lulubotBin), reportArgs)

	scriptPath := StatusLineScriptPath(workspace)
	if err := writeScriptIfChanged(scriptPath, script); err != nil {
		return "", err
	}
	return shellQuoted(scriptPath), nil
}

// WriteMemoryBootScript 写入（或幂等更新）会话开始记忆召回脚本，支持按顺序召回多个命名空间，任何异常均静默空输出。
func WriteMemoryBootScript(namespace, memoryBin string, loc memory.Location, workspace string, extraNamespaces ...string) error {
	if loc.Home != "" {
		if err := os.MkdirAll(loc.Home, 0o755); err != nil {
			return err
		}
	}
	namespaces := make([]string, 0, 1+len(extraNamespaces))
	seen := map[string]struct{}{}
	for _, raw := range append([]string{namespace}, extraNamespaces...) {
		ns := strings.TrimSpace(raw)
		if ns == "" || ns == memory.SharedNamespace {
			continue
		}
		if _, ok := seen[ns]; ok {
			continue
		}
		seen[ns] = struct{}{}
		namespaces = append(namespaces, ns)
	}
	var recallTail strings.Builder
	recallTail.WriteString(`combined=""` + "\n")
	for i, ns := range namespaces {
		varName := fmt.Sprintf("recall_%d", i)
		recallTail.WriteString(fmt.Sprintf(`%s=$(recall %s %d)
if [ -n "$%s" ]; then
  if [ -n "$combined" ]; then
    combined="$combined
$%s"
  else
    combined="$%s"
  fi
fi`, varName, shellQuoted(ns), MemoryRecallLimit, varName, varName, varName) + "\n")
	}
	recallTail.WriteString(`shared=$(recall ` + shellQuoted(memory.SharedNamespace) + fmt.Sprintf(` %d)
if [ -n "$shared" ]; then
  if [ -n "$combined" ]; then
    combined="$combined
$shared"
  else
    combined="$shared"
  fi
fi
emit "$combined"
`, MemoryRecallLimit))
	script := fmt.Sprintf(`#!/bin/sh
# Lulu Bot 自动生成：会话开始时召回本 Bot 与项目的记忆。请勿手动修改，Lulu Bot 启动时会重新生成。
# 任何异常（如 Lulu Bot 已移动或卸载、记忆库缺失）都静默空输出，不影响会话启动。
mode="$1"
emit() {
  if [ "$mode" = agy ]; then
    if [ -n "$1" ]; then
      escaped=$(printf '%%s' "$1" | awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, ""); if (NR > 1) printf "%%s", "\\n"; print }')
      printf '{"injectSteps":[{"systemMessage":{"systemMessage":"%%s"}}]}\n' "$escaped"
    else
      printf '{}\n'
    fi
  elif [ -n "$1" ]; then
    printf '%%s\n' "$1"
  fi
  exit 0
}
# 定时任务话题只做定时任务，不召回记忆
case "$%s" in schedule) emit "" ;; esac
memory=%s
db=%s
[ -x "$memory" ] && [ -f "$db" ] || emit ""
recall() {
  out=$(HOME=%s "$memory" boot --quiet --namespace "$1" --limit "$2" --db "$db" 2>/dev/null) || return 0
  # namespace 没有记忆时 boot 会回退加载全局记忆（所有 Bot 共用一个库，会串到别的 Bot），库不可用时也只有警告头：都丢弃
  case "$out" in
    *"(fallback:"*|*"db unavailable"*) ;;
    *) printf '%%s' "$out" ;;
  esac
}
%s`,
		ThreadKindEnvName,
		shellQuoted(memoryBin),
		shellQuoted(loc.Database),
		shellQuoted(loc.Home),
		recallTail.String(),
	)

	return writeScriptIfChanged(MemoryBootScriptPath(workspace), script)
}

func WritePiExtension(workspace string) error {
	quotedScript, err := json.Marshal(ProgressHookScriptPath(workspace))
	if err != nil {
		return err
	}
	source := fmt.Sprintf(`// Lulu Bot 自动生成：把 Pi 的生命周期事件转给过程钩子脚本。请勿手动修改，Lulu Bot 启动时会重新生成。
import { spawn } from "node:child_process";

const SCRIPT = %s;
const TOOL_NAMES: Record<string, string> = { read: "Read", edit: "Edit", write: "Write", bash: "Bash", grep: "Grep", find: "Glob", ls: "LS" };

export default function (pi: any) {
  const args = new Map<string, unknown>();
  const modelId = (model: any) => (typeof model?.id === "string" && model.id.trim() ? model.id.trim() : undefined);
  const report = (payload: Record<string, unknown>, ctx: any) => {
    try {
      const model = modelId(ctx?.model);
      const child = spawn(SCRIPT, [], { stdio: ["pipe", "ignore", "ignore"], detached: true });
      child.on("error", () => {});
      child.stdin.on("error", () => {});
      child.stdin.end(JSON.stringify({ session_id: ctx?.sessionManager?.getSessionId?.(), ...(model ? { model } : {}), ...payload }));
      child.unref();
    } catch {}
  };
  const tool = (name: string) => TOOL_NAMES[name] ?? name;
  pi.on("session_start", (_event: any, ctx: any) => { report({ hook_event_name: "SessionStart" }, ctx); });
  pi.on("model_select", (event: any, ctx: any) => {
    const selected = modelId(event?.model);
    report({ hook_event_name: "ModelSelect", ...(selected ? { model: selected } : {}) }, ctx);
  });
  pi.on("before_agent_start", (_event: any, ctx: any) => { report({ hook_event_name: "UserPromptSubmit" }, ctx); });
  pi.on("tool_execution_start", (event: any, ctx: any) => {
    args.set(event.toolCallId, event.args ?? {});
    report({ hook_event_name: "PreToolUse", tool_name: tool(event.toolName), tool_input: event.args ?? {} }, ctx);
  });
  pi.on("tool_execution_end", (event: any, ctx: any) => {
    const input = args.get(event.toolCallId) ?? {};
    args.delete(event.toolCallId);
    report({ hook_event_name: "PostToolUse", tool_name: tool(event.toolName), tool_input: input }, ctx);
  });
  pi.on("agent_settled", (_event: any, ctx: any) => { report({ hook_event_name: "Stop" }, ctx); });
}
`, string(quotedScript))

	target := filepath.Join(workspace, PiExtensionRelPath)
	if existing, err := os.ReadFile(target); err == nil && string(existing) == source {
		return nil
	}
	return util.WriteFileAtomic(target, []byte(source), 0o644)
}

// AgyHooksConfig 生成 agy 工作区插件 hooks.json 的初始结构。
func AgyHooksConfig(workspace string, recallsMemory bool) map[string]any {
	handler := func(reply ProgressReplyType) map[string]any {
		return map[string]any{
			"type":    "command",
			"command": ProgressHookCommand(workspace, reply),
			"timeout": HookTimeoutSeconds,
		}
	}
	sessionStart := []any{handler(ProgressReplyEmpty)}
	if recallsMemory {
		sessionStart = append(sessionStart, AgyMemoryBootHandler(workspace))
	}
	return map[string]any{
		AgyHookName: map[string]any{
			"enabled":       true,
			"SessionStart":  sessionStart,
			"PreInvocation": []any{handler(ProgressReplyEmpty)},
			"PreToolUse":    []any{map[string]any{"matcher": "*", "hooks": []any{handler(ProgressReplyAllow)}}},
			"PostToolUse":   []any{map[string]any{"matcher": "*", "hooks": []any{handler(ProgressReplyEmpty)}}},
			"Stop":          []any{handler(ProgressReplyEmpty)},
		},
	}
}

// AgyMemoryBootHandler 返回 agy hooks.json 中的 SessionStart 记忆召回处理器。
func AgyMemoryBootHandler(workspace string) map[string]any {
	return map[string]any{
		"type":    "command",
		"command": shellQuoted(MemoryBootScriptPath(workspace)) + " agy",
		"timeout": HookTimeoutSeconds,
	}
}

// MergeClaudeHooks 将 LuluBot 实时过程钩子合并进 Claude Code / Codex 钩子配置，保留用户自定义钩子。
func MergeClaudeHooks(existing map[string]any, workspace string) map[string]any {
	settings := shallowCloneMap(existing)
	hooks := cloneHooksSection(settings["hooks"])
	ours := map[string]any{
		"type":    "command",
		"command": ProgressHookCommand(workspace, ProgressReplyNone),
		"timeout": HookTimeoutSeconds,
	}
	events := []struct {
		name        string
		usesMatcher bool
	}{
		{"SessionStart", false},
		{"UserPromptSubmit", false},
		{"PreToolUse", true},
		{"PostToolUse", true},
		{"Stop", false},
	}
	for _, ev := range events {
		groups := filterHookGroups(hooks[ev.name], isProgressHookGroup)
		group := map[string]any{"hooks": []any{ours}}
		if ev.usesMatcher {
			group["matcher"] = "*"
		}
		hooks[ev.name] = append(groups, group)
	}
	settings["hooks"] = hooks
	return settings
}

// MergeMemoryBootHook 将记忆召回钩子合并进 Claude Code / Codex 的 SessionStart，保留用户钩子。
func MergeMemoryBootHook(existing map[string]any, workspace string, enabled bool) map[string]any {
	settings := shallowCloneMap(existing)
	hooks := cloneHooksSection(settings["hooks"])
	groups := filterHookGroups(hooks["SessionStart"], isMemoryBootHookGroup)
	if enabled {
		groups = append(groups, map[string]any{
			"hooks": []any{
				map[string]any{
					"type":    "command",
					"command": shellQuoted(MemoryBootScriptPath(workspace)),
					"timeout": HookTimeoutSeconds,
				},
			},
		})
	}
	if len(groups) == 0 {
		delete(hooks, "SessionStart")
	} else {
		hooks["SessionStart"] = groups
	}
	settings["hooks"] = hooks
	return settings
}

// MergeClaudeStatusLine 将托管 statusLine 合并进 Claude Code 本地设置，保留用户自定义配置。
func MergeClaudeStatusLine(settings map[string]any, command string) {
	if existing, ok := settings["statusLine"]; ok && existing != nil {
		m, isMap := existing.(map[string]any)
		if !isMap {
			return
		}
		cmd, _ := m["command"].(string)
		if !strings.Contains(cmd, StatusLineScriptRelPath) && !strings.Contains(cmd, legacyStatusLineScriptRelPath) {
			return
		}
	}
	settings["statusLine"] = map[string]any{
		"type":    "command",
		"command": command,
	}
}

func writeScriptIfChanged(path, script string) error {
	existing, err := os.ReadFile(path)
	if err != nil || string(existing) != script {
		if err := util.WriteFileAtomic(path, []byte(script), scriptFilePerm); err != nil {
			return err
		}
	}
	return os.Chmod(path, scriptFilePerm)
}

func shellQuoted(value string) string {
	return "'" + strings.ReplaceAll(value, "'", `'\''`) + "'"
}

func shallowCloneMap(src map[string]any) map[string]any {
	out := make(map[string]any, len(src))
	for k, v := range src {
		out[k] = v
	}
	return out
}

func cloneHooksSection(raw any) map[string]any {
	m, ok := raw.(map[string]any)
	if !ok {
		return map[string]any{}
	}
	return shallowCloneMap(m)
}

func filterHookGroups(raw any, shouldDrop func(map[string]any) bool) []any {
	list, ok := raw.([]any)
	if !ok {
		return []any{}
	}
	out := make([]any, 0, len(list))
	for _, item := range list {
		if group, ok := item.(map[string]any); ok && shouldDrop(group) {
			continue
		}
		out = append(out, item)
	}
	return out
}

func isProgressHookGroup(group map[string]any) bool {
	return hookGroupMatches(group, ProgressScriptRelPath)
}

func isMemoryBootHookGroup(group map[string]any) bool {
	return hookGroupMatches(group, MemoryBootScriptRelPath) || hookGroupMatches(group, legacyMemoryBootScriptRelPath)
}

func hookGroupMatches(group map[string]any, marker string) bool {
	handlers, ok := group["hooks"].([]any)
	if !ok {
		return false
	}
	for _, h := range handlers {
		m, ok := h.(map[string]any)
		if !ok {
			continue
		}
		if cmd, ok := m["command"].(string); ok && strings.Contains(cmd, marker) {
			return true
		}
	}
	return false
}
