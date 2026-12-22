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
		{ConversationID: "grp-1", TaskID: "t-3", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "群里再问一次归档", CreatedAt: protocol.NewTimestamp(base.Add(3 * time.Minute))},
		{ConversationID: "bot-2", TaskID: "t-4", Role: protocol.MessageRoleUser, Kind: protocol.MessageKindPrompt, Text: "Ｃｌａｕｄｅ 归档", CreatedAt: protocol.NewTimestamp(base.Add(4 * time.Minute))},
	}
}

func fixtureNames() (map[string]string, map[string]bool) {
	return map[string]string{"bot-1": "Lumi", "grp-1": "测试群", "bot-2": "Coder"}, map[string]bool{"grp-1": true}
}

func TestSearchMessagesGroupsOrdersAndLimits(t *testing.T) {
	names, groups := fixtureNames()
	page := searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "归档"})
	if page.TotalHits != 3 || page.HasMore {
		t.Fatalf("应命中 3 条且未截断: total=%d hasMore=%v", page.TotalHits, page.HasMore)
	}
	if len(page.Conversations) != 3 {
		t.Fatalf("应按 3 个会话聚合，实际 %d", len(page.Conversations))
	}
	// 会话按最近命中时间倒序：bot-2(10:04) > grp-1(10:03) > bot-1(10:01)
	if page.Conversations[0].ConversationID != "bot-2" || page.Conversations[1].ConversationID != "grp-1" || page.Conversations[2].ConversationID != "bot-1" {
		t.Fatalf("会话顺序不符: %+v", page.Conversations)
	}
	if !page.Conversations[1].IsGroup || page.Conversations[1].Name != "测试群" {
		t.Fatalf("群聊标记与名称不符: %+v", page.Conversations[1])
	}
	if page.Conversations[2].Name != "Lumi" || page.Conversations[2].TotalHits != 1 {
		t.Fatalf("单聊聚合信息不符: %+v", page.Conversations[2])
	}

	limited := searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "归档", Limit: 2})
	if !limited.HasMore || limited.TotalHits != 3 {
		t.Fatalf("limit=2 时应标记 hasMore 且 totalHits 保持 3: %+v", limited)
	}
	if len(limited.Conversations) != 2 || len(limited.Conversations[0].Hits) != 1 || len(limited.Conversations[1].Hits) != 1 {
		t.Fatalf("limit=2 应只返回最近 2 条命中: %+v", limited.Conversations)
	}
}

func TestSearchMessagesTokenAndNormalization(t *testing.T) {
	names, groups := fixtureNames()
	// 多关键词需全部命中
	page := searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "cafe 归档"})
	if page.TotalHits != 1 || page.Conversations[0].Hits[0].TaskID != "t-1" {
		t.Fatalf("多关键词 AND 命中不符: %+v", page)
	}
	page = searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "cafe 不存在"})
	if page.TotalHits != 0 {
		t.Fatalf("任一关键词不命中时不应返回结果: %+v", page)
	}
	// 变音符号与大小写不敏感
	page = searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "cafe"})
	if page.TotalHits != 1 || page.Conversations[0].Hits[0].Text != "Café 归档已覆盖" {
		t.Fatalf("变音符号归一化命中不符: %+v", page)
	}
	// 全半角折叠
	page = searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "claude"})
	if page.TotalHits != 1 || page.Conversations[0].ConversationID != "bot-2" {
		t.Fatalf("全半角归一化命中不符: %+v", page)
	}
	// 按会话过滤
	page = searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "归档", ConversationID: "grp-1"})
	if page.TotalHits != 1 || len(page.Conversations) != 1 || page.Conversations[0].ConversationID != "grp-1" {
		t.Fatalf("按会话过滤不符: %+v", page)
	}
	// 空查询返回空结果
	page = searchMessages(searchFixtureMessages(), names, groups, protocol.SearchMessagesParams{Query: "  "})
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
	names, groups := fixtureNames()
	page := searchMessages(messages, names, groups, protocol.SearchMessagesParams{Query: "归档"})
	if page.TotalHits != 1 || len(page.Conversations) != 1 || len(page.Conversations[0].Hits) != 1 {
		t.Fatalf("应命中 1 条过程消息: %+v", page)
	}
	hit := page.Conversations[0].Hits[0]
	if hit.PostIndex == nil || *hit.PostIndex != postIndex {
		t.Fatalf("过程消息命中应携带 postIndex=%d，实际 %v", postIndex, hit.PostIndex)
	}
}
