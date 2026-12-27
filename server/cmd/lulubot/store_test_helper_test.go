package main

import (
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"

	"github.com/maskzh/lulubot/server/internal/store"
)

func mustOpenTestStore(t testing.TB, root string) *store.SQLStore {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开测试存储失败: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func seedDefaultThreadForBot(t testing.TB, st *store.SQLStore, bot protocol.Bot) {
	t.Helper()
	now := bot.CreatedAt
	if now.IsZero() {
		now = protocol.NowTimestamp()
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: bot.WorkspacePath, AgentID: bot.AgentID, LaunchMode: protocol.ThreadLaunchModeHosted,
		CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
	}); err != nil {
		t.Fatalf("写入默认话题 %s 失败: %v", bot.ID, err)
	}
}
