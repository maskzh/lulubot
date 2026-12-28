package main

import (
	"bytes"
	"strings"
	"testing"
)

// TestGuard_CLIHelpTerminology 守卫 CLI 帮助文本不再出现旧术语「话题」。
func TestGuard_CLIHelpTerminology(t *testing.T) {
	texts := map[string]string{
		"cliUsage":         cliUsage,
		"cliSkillManifest": cliSkillManifest,
	}
	for _, cmd := range []string{
		"status", "tasks", "send", "settings", "bot", "agent", "task", "chat", "surface",
		"subagent", "schedule", "tailnet", "artifact", "project", "thread", "reload", "refresh",
		"stop", "transcribe", "mcp", "hook", "statusline", "",
	} {
		texts["usage:"+cmd] = cliUsageFor(cmd)
	}
	for _, args := range [][]string{
		{"--help"},
		{"--skill"},
		{"thread", "--help"},
		{"thread", "create", "--help"},
		{"schedule", "create", "--help"},
		{"schedule", "update", "--help"},
	} {
		var out, errBuf bytes.Buffer
		runWithIO(args, strings.NewReader(""), &out, &errBuf)
		texts[strings.Join(args, " ")] = out.String() + errBuf.String()
	}
	for name, text := range texts {
		if strings.Contains(text, "话题") {
			t.Errorf("%s 帮助文本仍含旧术语「话题」:\n%s", name, text)
		}
	}
}
