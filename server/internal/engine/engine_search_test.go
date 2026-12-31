package engine

import (
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func searchFixtureMessages() []store.SearchableMessage {
	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	return []store.SearchableMessage{
		{ConversationID: "bot-1", TaskID: "t-1", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "帮我搜索历史话题", CreatedAt: protocol.NewTimestamp(base)},
		{ConversationID: "bot-1", TaskID: "t-1", Role: protocol.MessageRoleBot, Kind: protocol.MessageKindReply, Text: "Café 归档已覆盖", CreatedAt: protocol.NewTimestamp(base.Add(time.Minute))},
		{ConversationID: "bot-1", TaskID: "t-2", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "第二个话题搜索", CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Minute))},
		{ConversationID: "bot-2", TaskID: "t-4", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "Ｃｌａｕｄｅ 归档", CreatedAt: protocol.NewTimestamp(base.Add(4 * time.Minute))},
	}
}

func fixtureNames() map[string]string {
	return map[string]string{"bot-1": "Lumi", "bot-2": "Coder"}
}

func TestSearchMessagesGroupsOrdersAndLimits(t *testing.T) {
	names := fixtureNames()
	page := searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "归档"})
	if page.TotalHits != 2 || page.HasMore {
		t.Fatalf("应命中 2 条且未截断: total=%d hasMore=%v", page.TotalHits, page.HasMore)
	}
	if len(page.Conversations) != 2 {
		t.Fatalf("应按 2 个话题聚合，实际 %d", len(page.Conversations))
	}
	// 话题按最近命中时间倒序：bot-2(10:04) > bot-1(10:01)
	if page.Conversations[0].ConversationID != "bot-2" || page.Conversations[1].ConversationID != "bot-1" {
		t.Fatalf("会话顺序不符: %+v", page.Conversations)
	}
	if page.Conversations[1].Name != "Lumi" || page.Conversations[1].TotalHits != 1 {
		t.Fatalf("单聊聚合信息不符: %+v", page.Conversations[1])
	}

	limited := searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "归档", Limit: 1})
	if !limited.HasMore || limited.TotalHits != 2 {
		t.Fatalf("limit=1 时应标记 hasMore 且 totalHits 保持 2: %+v", limited)
	}
	if len(limited.Conversations) != 1 || len(limited.Conversations[0].Hits) != 1 {
		t.Fatalf("limit=1 应只返回最近 1 条命中: %+v", limited.Conversations)
	}
}

func TestSearchMessagesTokenAndNormalization(t *testing.T) {
	names := fixtureNames()
	// 多关键词需全部命中
	page := searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "cafe 归档"})
	if page.TotalHits != 1 || page.Conversations[0].Hits[0].TaskID != "t-1" {
		t.Fatalf("多关键词 AND 命中不符: %+v", page)
	}
	page = searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "cafe 不存在"})
	if page.TotalHits != 0 {
		t.Fatalf("任一关键词不命中时不应返回结果: %+v", page)
	}
	// 变音符号与大小写不敏感
	page = searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "cafe"})
	if page.TotalHits != 1 || page.Conversations[0].Hits[0].Text != "Café 归档已覆盖" {
		t.Fatalf("变音符号归一化命中不符: %+v", page)
	}
	// 全半角折叠
	page = searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "claude"})
	if page.TotalHits != 1 || page.Conversations[0].ConversationID != "bot-2" {
		t.Fatalf("全半角归一化命中不符: %+v", page)
	}
	// 按会话过滤
	page = searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "归档", ThreadID: "bot-1"})
	if page.TotalHits != 1 || len(page.Conversations) != 1 || page.Conversations[0].ConversationID != "bot-1" {
		t.Fatalf("按会话过滤不符: %+v", page)
	}
	// 空查询返回空结果
	page = searchMessages(searchFixtureMessages(), names, protocol.SearchMessagesParams{Query: "  "})
	if len(page.Conversations) != 0 || page.TotalHits != 0 {
		t.Fatalf("空查询应返回空结果: %+v", page)
	}
}

func TestSearchMessagesCarriesPostIndex(t *testing.T) {
	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	postIndex := 1
	messages := []store.SearchableMessage{
		{ConversationID: "bot-1", TaskID: "t-1", PostIndex: &postIndex, Role: protocol.MessageRoleBot, Kind: protocol.MessageKindPost, Text: "过程说明归档", CreatedAt: protocol.NewTimestamp(base)},
	}
	names := fixtureNames()
	page := searchMessages(messages, names, protocol.SearchMessagesParams{Query: "归档"})
	if page.TotalHits != 1 || len(page.Conversations) != 1 || len(page.Conversations[0].Hits) != 1 {
		t.Fatalf("应命中 1 条过程消息: %+v", page)
	}
	hit := page.Conversations[0].Hits[0]
	if hit.PostIndex == nil || *hit.PostIndex != postIndex {
		t.Fatalf("过程消息命中应携带 postIndex=%d，实际 %v", postIndex, hit.PostIndex)
	}
}

func TestSearchMessagesExcludesProjectConversationsBeforePaging(t *testing.T) {
	messages := []store.SearchableMessage{
		{ConversationID: "bot-private", TaskID: "t1", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "共享关键词 私聊", CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC))},
		{ConversationID: "bot-role", TaskID: "t2", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "共享关键词 项目角色", CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 20, 10, 1, 0, 0, time.UTC))},
		{ConversationID: "t-project", TaskID: "t3", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "共享关键词 项目话题", CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 20, 10, 2, 0, 0, time.UTC))},
	}
	names := map[string]string{"bot-private": "Lulu", "bot-role": "Role", "t-project": "项目话题"}
	scope := searchConversationScope{
		excluded: map[string]struct{}{"bot-role": {}, "t-project": {}},
		projects: map[string]struct{}{"bot-role": {}, "t-project": {}},
	}

	page := searchMessagesInScope(messages, names, protocol.SearchMessagesParams{Query: "共享关键词", Limit: 1}, scope)
	if page.TotalHits != 1 || page.HasMore || len(page.Conversations) != 1 || page.Conversations[0].ConversationID != "bot-private" {
		t.Fatalf("对话搜索应先排除项目角色与项目话题再分页: %+v", page)
	}
	// 按具体话题检索不受归属排除影响（项目话题内搜索仍可命中）
	inThread := searchMessagesInScope(messages, names, protocol.SearchMessagesParams{Query: "共享关键词", ThreadID: "t-project"}, scope)
	if inThread.TotalHits != 1 || len(inThread.Conversations) != 1 || inThread.Conversations[0].ConversationID != "t-project" {
		t.Fatalf("按话题检索应保留该话题命中: %+v", inThread)
	}
	// 项目范围只返回项目角色与项目话题，排除私聊
	inProjects := searchMessagesInScope(messages, names, protocol.SearchMessagesParams{Query: "共享关键词", ProjectsOnly: true}, scope)
	if inProjects.TotalHits != 2 || len(inProjects.Conversations) != 2 ||
		inProjects.Conversations[0].ConversationID != "t-project" || inProjects.Conversations[1].ConversationID != "bot-role" {
		t.Fatalf("项目范围应只返回项目会话命中: %+v", inProjects)
	}
}
