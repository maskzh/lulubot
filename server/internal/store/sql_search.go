// 说明：`topics/` 为历史目录名，内容按会话归档。

package store

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"hash/fnv"
	"os"
	"path/filepath"
	"strings"
)

type searchTopicEntry struct {
	TS       protocol.Timestamp `json:"ts"`
	Role     string             `json:"role"`
	Kind     string             `json:"kind"`
	Text     string             `json:"text"`
	TaskID   string             `json:"taskId"`
	Bot      string             `json:"bot"`
	ThreadID string             `json:"threadId"`
}

func (s *SQLStore) LoadSearchableMessages() []SearchableMessage {
	s.checkReadGuard()
	messages := make([]SearchableMessage, 0)
	seen := make(map[string]struct{})
	appendMessage := func(msg SearchableMessage) {
		if strings.TrimSpace(msg.Text) == "" || msg.ConversationID == "" {
			return
		}
		key := searchMessageKeySQL(msg)
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		messages = append(messages, msg)
	}
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return messages
	}
	defer func() { _ = tx.Rollback() }()
	active, err := queryBodies[protocol.DispatchTask](tx, `SELECT body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err == nil {
		for _, task := range active {
			appendTaskMessagesSQL(task, appendMessage)
		}
	}
	if threads, err := loadThreadsFromQuery(tx); err == nil {
		for _, th := range threads {
			archived, err := queryBodies[protocol.DispatchTask](tx, `SELECT body FROM tasks WHERE archived=1 AND thread_id=? ORDER BY seq ASC`, th.ID)
			if err != nil {
				continue
			}
			for _, task := range archived {
				if task.ThreadID == "" {
					task.ThreadID = th.ID
				}
				appendTaskMessagesSQL(task, appendMessage)
			}
		}
	}
	if bots, err := loadBotsFromQuery(tx); err == nil {
		for _, bot := range bots {
			sqlAppendTopicMessages(bot, appendMessage)
		}
	}
	return messages
}
func sqlAppendTopicMessages(bot protocol.Bot, appendMessage func(SearchableMessage)) {
	if strings.TrimSpace(bot.WorkspacePath) == "" {
		return
	}
	dir := filepath.Join(bot.WorkspacePath, "topics")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".jsonl") {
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
			if json.Unmarshal(trimmed, &item) != nil {
				continue
			}
			role, kind := item.Role, item.Kind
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
			threadID := item.ThreadID
			if threadID == "" {
				threadID = bot.ID
			}
			appendMessage(SearchableMessage{
				ConversationID: threadID, TaskID: item.TaskID, Role: role, Kind: kind,
				Sender: sender, Text: item.Text, CreatedAt: item.TS,
			})
		}
	}
}
func appendTaskMessagesSQL(task protocol.DispatchTask, appendMessage func(SearchableMessage)) {
	if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() {
		return
	}
	conversationID := task.ConversationID()
	if conversationID == "" {
		return
	}
	if task.Label == nil {
		if prompt := task.UserFacingPrompt(); !task.IsSubagentWake() && strings.TrimSpace(prompt) != "" {
			appendMessage(SearchableMessage{
				ConversationID: conversationID, TaskID: task.ID, Role: protocol.MessageRoleUser,
				Kind: protocol.MessageKindPrompt, Text: prompt, CreatedAt: task.CreatedAt,
			})
		}
		for _, followUp := range task.FollowUps {
			text := followUp.Prompt
			if followUp.DisplayPrompt != nil {
				text = *followUp.DisplayPrompt
			}
			id := followUp.ID
			appendMessage(SearchableMessage{
				ConversationID: conversationID, TaskID: task.ID, FollowUpID: &id, Role: protocol.MessageRoleUser,
				Kind: protocol.MessageKindFollowUp, Text: text, CreatedAt: followUp.CreatedAt,
			})
		}
	}
	for index, post := range task.PostReplies {
		postIndex := index
		appendMessage(SearchableMessage{
			ConversationID: conversationID, TaskID: task.ID, PostIndex: &postIndex, Role: protocol.MessageRoleBot,
			Kind: protocol.MessageKindPost, Sender: task.BotName, Text: post.Text, CreatedAt: post.CreatedAt,
		})
	}
	if task.Reply != nil {
		appendMessage(SearchableMessage{
			ConversationID: conversationID, TaskID: task.ID, Role: protocol.MessageRoleBot,
			Kind: protocol.MessageKindReply, Sender: task.BotName, Text: task.Reply.Text, CreatedAt: task.Reply.CreatedAt,
		})
	}
}
func searchMessageKeySQL(msg SearchableMessage) string {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(msg.Text))
	return fmt.Sprintf("%s|%s|%s|%s|%d|%x", msg.ConversationID, msg.TaskID, msg.Role, msg.Kind, msg.CreatedAt.Time.UnixNano(), hash.Sum32())
}
