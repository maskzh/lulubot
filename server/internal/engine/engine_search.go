package engine

import (
	"sort"
	"strings"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"golang.org/x/text/unicode/norm"
	"golang.org/x/text/width"
)

// handleSearchMessages 处理会话消息搜索请求：读取全量可搜索消息后按关键词过滤并按会话聚合。
func (e *Engine) handleSearchMessages(params protocol.SearchMessagesParams) protocol.EngineReply {
	messages := e.store.LoadSearchableMessages()
	names := make(map[string]string)
	excluded := make(map[string]struct{})
	e.doSync(func() {
		bots := make(map[string]protocol.Bot, len(e.bots))
		for _, bot := range e.bots {
			bots[bot.ID] = bot
			// 项目角色默认话题不进入对话页搜索
			if ptrValue(bot.ProjectID) != "" {
				excluded[bot.ID] = struct{}{}
			}
		}
		for _, th := range e.threads {
			if ptrValue(th.ProjectID) != "" {
				excluded[th.ID] = struct{}{}
			}
			// 系统后台话题（定时任务、非项目 dispatch）不进入单聊搜索，避免调度噪声
			if th.IsSystemBackground() {
				excluded[th.ID] = struct{}{}
			}
			if th.Kind == protocol.ThreadKindDefault {
				if bot, ok := bots[th.BotID]; ok {
					names[th.ID] = bot.Name
					continue
				}
			}
			if th.Title != "" {
				names[th.ID] = th.Title
			}
		}
	})
	return protocol.SearchMessagesReply(searchMessagesInScope(messages, names, params, excluded))
}

// searchMessages 纯检索逻辑：空白拆分关键词做归一化子串 AND 匹配，结果按会话聚合、时间倒序并截断。
func searchMessages(
	messages []store.SearchableMessage,
	names map[string]string,
	params protocol.SearchMessagesParams,
) protocol.SearchMessagesPage {
	return searchMessagesInScope(messages, names, params, nil)
}

// searchMessagesInScope 在分页前按服务端已知归属剔除项目角色与项目话题（excluded 为会话 ID 集合；按话题检索时不剔除）
func searchMessagesInScope(
	messages []store.SearchableMessage,
	names map[string]string,
	params protocol.SearchMessagesParams,
	excluded map[string]struct{},
) protocol.SearchMessagesPage {
	empty := protocol.SearchMessagesPage{Conversations: []protocol.SearchConversationGroup{}, TotalHits: 0, HasMore: false}
	tokens := searchTokens(params.Query)
	if len(tokens) == 0 {
		return empty
	}
	limit := params.Limit
	if limit <= 0 {
		limit = protocol.SearchMessagesDefaultLimit
	}
	if limit > protocol.SearchMessagesMaxLimit {
		limit = protocol.SearchMessagesMaxLimit
	}

	matched := make([]store.SearchableMessage, 0)
	for _, msg := range messages {
		if params.ThreadID != "" && msg.ConversationID != params.ThreadID {
			continue
		}
		if params.ThreadID == "" {
			if _, skip := excluded[msg.ConversationID]; skip {
				continue
			}
		}
		if !matchesSearchTokens(tokens, normalizeSearchText(msg.Text)) {
			continue
		}
		matched = append(matched, msg)
	}
	if len(matched) == 0 {
		return empty
	}

	sort.SliceStable(matched, func(i, j int) bool {
		a, b := matched[i], matched[j]
		if !a.CreatedAt.Equal(b.CreatedAt) {
			return a.CreatedAt.After(b.CreatedAt.Time)
		}
		if a.ConversationID != b.ConversationID {
			return a.ConversationID < b.ConversationID
		}
		if a.TaskID != b.TaskID {
			return a.TaskID < b.TaskID
		}
		if a.Kind != b.Kind {
			return a.Kind < b.Kind
		}
		return a.Text < b.Text
	})

	totalByConversation := make(map[string]int)
	for _, msg := range matched {
		totalByConversation[msg.ConversationID]++
	}
	totalHits := len(matched)
	if len(matched) > limit {
		matched = matched[:limit]
	}

	groupIndex := make(map[string]int)
	conversations := make([]protocol.SearchConversationGroup, 0)
	for _, msg := range matched {
		idx, exists := groupIndex[msg.ConversationID]
		if !exists {
			name := names[msg.ConversationID]
			if name == "" {
				name = msg.ConversationID
			}
			idx = len(conversations)
			groupIndex[msg.ConversationID] = idx
			conversations = append(conversations, protocol.SearchConversationGroup{
				ConversationID: msg.ConversationID,
				Name:           name,
				TotalHits:      totalByConversation[msg.ConversationID],
				Hits:           []protocol.SearchMessageHit{},
			})
		}
		conversations[idx].Hits = append(conversations[idx].Hits, protocol.SearchMessageHit{
			TaskID:     msg.TaskID,
			FollowUpID: msg.FollowUpID,
			PostIndex:  msg.PostIndex,
			Role:       msg.Role,
			Kind:       msg.Kind,
			Sender:     msg.Sender,
			Text:       msg.Text,
			CreatedAt:  msg.CreatedAt,
		})
	}
	return protocol.SearchMessagesPage{
		Conversations: conversations,
		TotalHits:     totalHits,
		HasMore:       totalHits > len(matched),
	}
}

// searchTokens 将查询按空白拆分为归一化关键词。
func searchTokens(query string) []string {
	fields := strings.Fields(query)
	tokens := make([]string, 0, len(fields))
	for _, field := range fields {
		normalized := normalizeSearchText(field)
		if normalized != "" {
			tokens = append(tokens, normalized)
		}
	}
	return tokens
}

// matchesSearchTokens 判断归一化文本是否包含全部关键词。
func matchesSearchTokens(tokens []string, normalizedText string) bool {
	for _, token := range tokens {
		if !strings.Contains(normalizedText, token) {
			return false
		}
	}
	return true
}

// normalizeSearchText 归一化文本：全半角折叠、去掉变音符号并转为小写（与客户端 ConversationSearch 口径一致）。
func normalizeSearchText(text string) string {
	folded := width.Fold.String(text)
	decomposed := norm.NFD.String(folded)
	var builder strings.Builder
	builder.Grow(len(decomposed))
	for _, r := range decomposed {
		if unicode.Is(unicode.Mn, r) {
			continue
		}
		builder.WriteRune(unicode.ToLower(r))
	}
	return builder.String()
}
