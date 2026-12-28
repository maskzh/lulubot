package engine_test

import (
	"slices"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestBotToolGroupsDefaultWhitelist(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]

	reply := c.call(protocol.MethodCreateBot, map[string]any{"agent": claude})
	if reply.Kind != protocol.ReplyKindBot || reply.Bot == nil {
		t.Fatalf("createBot 失败: %+v", reply)
	}
	enabled := map[string]struct{}{
		protocol.ToolGroupMemory:        {},
		protocol.ToolGroupCollaboration: {},
		protocol.ToolGroupCards:         {},
	}
	for _, group := range protocol.AllOptionalToolGroups() {
		disabled := slices.Contains(reply.Bot.DisabledToolGroups, group)
		_, shouldEnable := enabled[group]
		if shouldEnable && disabled {
			t.Fatalf("新建 Bot 应默认启用 %s，实际 disabledToolGroups=%v", group, reply.Bot.DisabledToolGroups)
		}
		if !shouldEnable && !disabled {
			t.Fatalf("新建 Bot 应默认关闭 %s，实际 disabledToolGroups=%v", group, reply.Bot.DisabledToolGroups)
		}
	}
	if slices.Contains(reply.Bot.DisabledToolGroups, protocol.ToolGroupCore) {
		t.Fatalf("core 工具组不应出现在 disabledToolGroups: %v", reply.Bot.DisabledToolGroups)
	}
}

func TestBotToolGroupsRejectUnknownOnUpdateRPC(t *testing.T) {
	h := newArtifactsTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	created := c.call(protocol.MethodCreateBot, map[string]any{"agent": claude})
	if created.Kind != protocol.ReplyKindBot || created.Bot == nil {
		t.Fatalf("createBot 失败: %+v", created)
	}
	bot := created.Bot
	before := slices.Clone(bot.DisabledToolGroups)
	for _, bad := range []string{"magpieImage", "magpieVideo", "artifactImage", "artifactVideo", "future_group"} {
		reply := c.call(protocol.MethodUpdateBot, map[string]any{"bot": map[string]any{
			"id":                 bot.ID,
			"name":               bot.Name,
			"agentId":            bot.AgentID,
			"workspacePath":      bot.WorkspacePath,
			"memoryNamespace":    bot.MemoryNamespace,
			"createdAt":          bot.CreatedAt,
			"disabledToolGroups": []string{bad},
		}})
		if reply.Kind == protocol.ReplyKindOK {
			t.Fatalf("updateBot 遇未知工具组 %q 应 fail-closed 拒绝: %+v", bad, reply)
		}
		if reply.Error == nil || !strings.Contains(reply.Error.Message, "未知工具组") {
			t.Fatalf("updateBot 遇未知工具组 %q 错误信息不符: %+v", bad, reply)
		}
	}
	got := h.store.LoadBots()
	if len(got) != 1 || !slices.Equal(got[0].DisabledToolGroups, before) {
		t.Fatalf("拒绝更新后原 Bot 工具组不应被改动: before=%v bots=%+v", before, got)
	}
}
