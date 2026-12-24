package store

import (
	"bytes"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 话题归档搜索相关常量。
const (
	// searchTopicDirName Bot 工作区下的话题归档子目录名。
	searchTopicDirName = "topics"
	// searchTopicExt 话题归档文件扩展名。
	searchTopicExt = ".jsonl"
)

// SearchableMessage 可被会话消息搜索命中的单条消息（由活跃任务、历史归档与话题归档展开）。
type SearchableMessage struct {
	ConversationID string
	TaskID         string
	FollowUpID     *string
	PostIndex      *int
	Role           string
	Kind           string
	Sender         string
	Text           string
	CreatedAt      protocol.Timestamp
}

// searchTopicEntry 话题 JSONL 归档中用于搜索的字段子集。
type searchTopicEntry struct {
	TS     protocol.Timestamp `json:"ts"`
	Role   string             `json:"role"`
	Kind   string             `json:"kind"`
	Text   string             `json:"text"`
	TaskID string             `json:"taskId"`
	Bot    string             `json:"bot"`
}

// LoadSearchableMessages 读取全部可搜索消息：活跃任务、history.jsonl 归档与 topics/*.jsonl 话题归档。
// 同一任务的消息按 会话 + 任务 + 角色 + 类型 + 时间 + 文本摘要 去重，活跃任务优先。
func (s *FileStore) LoadSearchableMessages() []SearchableMessage {
	messages := make([]SearchableMessage, 0)
	seen := make(map[string]struct{})
	appendMessage := func(msg SearchableMessage) {
		if strings.TrimSpace(msg.Text) == "" || msg.ConversationID == "" {
			return
		}
		key := searchMessageKey(msg)
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		messages = append(messages, msg)
	}
	appendTask := func(task protocol.DispatchTask) {
		appendTaskMessages(task, appendMessage)
	}

	for _, task := range s.LoadTasks() {
		appendTask(task)
	}

	groups := s.LoadGroups()
	for _, group := range groups {
		for _, rec := range s.loadHistoryRecords(group.ID) {
			task := rec.Task
			if task.GroupID == nil || *task.GroupID == "" {
				gid := group.ID
				task.GroupID = &gid
			}
			appendTask(task)
		}
	}

	for _, bot := range s.LoadBots() {
		for _, rec := range s.loadHistoryRecords(bot.ID) {
			task := rec.Task
			if task.ConversationID() == "" {
				task.BotID = bot.ID
			}
			appendTask(task)
		}
		s.appendTopicMessages(bot, appendMessage)
	}
	return messages
}

// appendTopicMessages 读取某 Bot 工作区 topics/*.jsonl 中的历史话题消息。
func (s *FileStore) appendTopicMessages(bot protocol.Bot, appendMessage func(SearchableMessage)) {
	if strings.TrimSpace(bot.WorkspacePath) == "" {
		return
	}
	dir := filepath.Join(bot.WorkspacePath, searchTopicDirName)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), searchTopicExt) {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			continue
		}
		for _, line := range bytes.Split(data, []byte{'\n'}) {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) == 0 {
				continue
			}
			var item searchTopicEntry
			if err := json.Unmarshal(trimmed, &item); err != nil {
				continue
			}
			role := item.Role
			kind := item.Kind
			if role == "" {
				if kind == protocol.MessageKindReply || kind == protocol.MessageKindPost {
					role = protocol.MessageRoleBot
				} else {
					role = protocol.MessageRoleUser
				}
			}
			if kind == "" {
				if role == protocol.MessageRoleBot {
					kind = protocol.MessageKindReply
				} else {
					kind = protocol.MessageKindPrompt
				}
			}
			if role != protocol.MessageRoleUser && role != protocol.MessageRoleBot {
				continue
			}
			sender := ""
			if role == protocol.MessageRoleBot {
				sender = item.Bot
			}
			appendMessage(SearchableMessage{
				ConversationID: bot.ID,
				TaskID:         item.TaskID,
				Role:           role,
				Kind:           kind,
				Sender:         sender,
				Text:           item.Text,
				CreatedAt:      item.TS,
			})
		}
	}
}

// appendTaskMessages 将单个任务展平为可见消息（跳过系统事件、上下文重置与群成员任务的内部派发 prompt）。
func appendTaskMessages(task protocol.DispatchTask, appendMessage func(SearchableMessage)) {
	if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() {
		return
	}
	conversationID := task.ConversationID()
	if conversationID == "" {
		return
	}
	isGroupMember := task.GroupID != nil && *task.GroupID != "" && task.BotID != *task.GroupID
	if isGroupMember {
		if task.Reply != nil {
			appendMessage(SearchableMessage{
				ConversationID: conversationID,
				TaskID:         task.ID,
				Role:           protocol.MessageRoleBot,
				Kind:           protocol.MessageKindReply,
				Sender:         task.BotName,
				Text:           task.Reply.Text,
				CreatedAt:      task.Reply.CreatedAt,
			})
		}
		return
	}
	if task.Label == nil {
		// 异步子代理内部唤醒提示不在聊天流展示，也不作为用户发言进入搜索语料
		if prompt := task.UserFacingPrompt(); !task.IsSubagentWake() && strings.TrimSpace(prompt) != "" {
			appendMessage(SearchableMessage{
				ConversationID: conversationID,
				TaskID:         task.ID,
				Role:           protocol.MessageRoleUser,
				Kind:           protocol.MessageKindPrompt,
				Text:           prompt,
				CreatedAt:      task.CreatedAt,
			})
		}
		for _, followUp := range task.FollowUps {
			text := followUp.Prompt
			if followUp.DisplayPrompt != nil {
				text = *followUp.DisplayPrompt
			}
			id := followUp.ID
			appendMessage(SearchableMessage{
				ConversationID: conversationID,
				TaskID:         task.ID,
				FollowUpID:     &id,
				Role:           protocol.MessageRoleUser,
				Kind:           protocol.MessageKindFollowUp,
				Text:           text,
				CreatedAt:      followUp.CreatedAt,
			})
		}
	}
	for index, post := range task.PostReplies {
		postIndex := index
		appendMessage(SearchableMessage{
			ConversationID: conversationID,
			TaskID:         task.ID,
			PostIndex:      &postIndex,
			Role:           protocol.MessageRoleBot,
			Kind:           protocol.MessageKindPost,
			Sender:         task.BotName,
			Text:           post.Text,
			CreatedAt:      post.CreatedAt,
		})
	}
	if task.Reply != nil {
		appendMessage(SearchableMessage{
			ConversationID: conversationID,
			TaskID:         task.ID,
			Role:           protocol.MessageRoleBot,
			Kind:           protocol.MessageKindReply,
			Sender:         task.BotName,
			Text:           task.Reply.Text,
			CreatedAt:      task.Reply.CreatedAt,
		})
	}
}

// searchMessageKey 生成消息去重键（同一任务在活跃、归档与话题文件间共用同一键）。
func searchMessageKey(msg SearchableMessage) string {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(msg.Text))
	return fmt.Sprintf("%s|%s|%s|%s|%d|%x", msg.ConversationID, msg.TaskID, msg.Role, msg.Kind, msg.CreatedAt.Time.UnixNano(), hash.Sum32())
}
