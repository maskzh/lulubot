package engine_test

import (
	"slices"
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
