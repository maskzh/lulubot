package group

import (
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// groupMessage 从群任务记录推导出的一条群聊消息（用户发言的 SenderBotID 为 nil，成员发言为其 Bot ID）。
type groupMessage struct {
	ID          string
	SenderBotID *string
	Text        string
	CreatedAt   time.Time
}

// messagesFromTasks 从全量任务列表中提取指定群的消息并按 (CreatedAt, ID) 升序排列。
func messagesFromTasks(tasks []protocol.DispatchTask, groupID string) []groupMessage {
	messages := make([]groupMessage, 0)
	for _, task := range tasks {
		if task.GroupID == nil || *task.GroupID != groupID {
			continue
		}
		if isGroupPost(task) {
			messages = append(messages, groupMessage{
				ID:          task.ID,
				SenderBotID: nil,
				Text:        task.UserFacingPrompt(),
				CreatedAt:   task.CreatedAt.Time,
			})
			continue
		}
		if task.Reply == nil {
			continue
		}
		senderID := task.BotID
		messages = append(messages, groupMessage{
			ID:          task.ID,
			SenderBotID: &senderID,
			Text:        task.Reply.Text,
			CreatedAt:   task.Reply.CreatedAt.Time,
		})
	}
	sort.Slice(messages, func(i, j int) bool {
		if !messages[i].CreatedAt.Equal(messages[j].CreatedAt) {
			return messages[i].CreatedAt.Before(messages[j].CreatedAt)
		}
		return messages[i].ID < messages[j].ID
	})
	return messages
}

// DeliveryKind 群聊投递类型：新开任务或对进行中任务追加补充。
type DeliveryKind string

// 群聊投递类型常量。
const (
	// DeliveryKindTask 为空闲成员新建群任务。
	DeliveryKindTask DeliveryKind = "task"
	// DeliveryKindFollowUp 为处理中且未回复的成员追加补充消息。
	DeliveryKindFollowUp DeliveryKind = "followUp"
)

// Delivery 一次待执行的群聊成员投递指令。
type Delivery struct {
	Kind      DeliveryKind
	Task      protocol.DispatchTask
	FollowUp  *protocol.TaskFollowUp
	Bot       protocol.Bot
	GroupName string
}

// mentionsBot 判断消息文本是否包含对指定 Bot 的 @ 提及。
func mentionsBot(text string, bot protocol.Bot) bool {
	return bot.Name != "" && strings.Contains(text, "@"+bot.Name)
}

// triggers 判断一条群消息是否应触发指定成员回应：
// 1. 接收方或发送方 Bot 未开启协作时均不触发；
// 2. 过滤自发消息不回环；
// 3. 显式 @ 了该成员时触发；
// 4. 未显式 @ 任何 Bot 的用户发言触发全体开启协作的成员。
func triggers(msg groupMessage, bot protocol.Bot, bots []protocol.Bot) bool {
	if !isCollaborationEnabled(bot) {
		return false
	}
	if msg.SenderBotID != nil {
		if *msg.SenderBotID == bot.ID {
			return false
		}
		for _, candidate := range bots {
			if candidate.ID == *msg.SenderBotID && !isCollaborationEnabled(candidate) {
				return false
			}
		}
	}
	if mentionsBot(msg.Text, bot) {
		return true
	}
	if msg.SenderBotID != nil {
		return false
	}
	for _, candidate := range bots {
		if mentionsBot(msg.Text, candidate) {
			return false
		}
	}
	return true
}

// findMentionedOutsideBots 提取消息中被 @ 且已开启协作的群外 Bot ID 列表（不超过群成员上限）。
func findMentionedOutsideBots(text string, group protocol.BotGroup, bots []protocol.Bot) []string {
	existing := make(map[string]struct{}, len(group.MemberIDs))
	for _, id := range group.MemberIDs {
		existing[id] = struct{}{}
	}
	remaining := maxMembers - len(group.MemberIDs)
	if remaining <= 0 {
		return nil
	}
	var invited []string
	for _, bot := range bots {
		if len(invited) >= remaining {
			break
		}
		if !isCollaborationEnabled(bot) || !mentionsBot(text, bot) {
			continue
		}
		if _, inGroup := existing[bot.ID]; inGroup {
			continue
		}
		existing[bot.ID] = struct{}{}
		invited = append(invited, bot.ID)
	}
	return invited
}

// defaultName 生成未命名群聊的默认名称（成员名用顿号拼接）。
func defaultName(memberIDs []string, bots []protocol.Bot) string {
	botByID := make(map[string]protocol.Bot, len(bots))
	for _, b := range bots {
		botByID[b.ID] = b
	}
	names := make([]string, 0, len(memberIDs))
	for _, id := range memberIDs {
		if b, ok := botByID[id]; ok {
			names = append(names, b.Name)
		}
	}
	return strings.Join(names, "、")
}

// Service 群聊编排服务：负责成员管理、发言落盘、自动拉群与上下文增量投递准备。
type Service struct {
	store store.Store
	mu    sync.Mutex
}

// NewService 创建绑定指定持久化存储的群聊编排服务。
func NewService(st store.Store) *Service {
	return &Service{store: st}
}

// CreateGroup 创建群聊：成员去重保序且必须存在并开启协作；名称为空时自动拼接成员名。
func (s *Service) CreateGroup(name string, memberIDs []string) (protocol.BotGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	bots := s.store.LoadBots()
	botByID := make(map[string]protocol.Bot, len(bots))
	for _, b := range bots {
		botByID[b.ID] = b
	}

	seen := make(map[string]struct{}, len(memberIDs))
	members := make([]string, 0, len(memberIDs))
	for _, id := range memberIDs {
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		members = append(members, id)
	}
	if len(members) < minMembers || len(members) > maxMembers {
		return protocol.BotGroup{}, ErrInvalidMembers
	}
	for _, id := range members {
		bot, ok := botByID[id]
		if !ok {
			return protocol.BotGroup{}, ErrInvalidMembers
		}
		if !isCollaborationEnabled(bot) {
			return protocol.BotGroup{}, &collaborationDisabledError{BotName: bot.Name}
		}
	}

	trimmed := strings.TrimSpace(name)
	if trimmed == "" {
		trimmed = defaultName(members, bots)
	}
	grp := protocol.BotGroup{
		ID:        util.NewUUID(),
		Name:      trimmed,
		MemberIDs: members,
		CreatedAt: protocol.NowTimestamp(),
		SeenIDs:   map[string][]string{},
	}
	if err := s.store.UpsertGroup(grp); err != nil {
		return protocol.BotGroup{}, err
	}
	return grp, nil
}

// RenameGroup 重命名指定群聊。
func (s *Service) RenameGroup(groupID, name string) (protocol.BotGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	grp, ok := s.findGroupLocked(groupID)
	if !ok {
		return protocol.BotGroup{}, ErrGroupNotFound
	}
	grp.Name = strings.TrimSpace(name)
	if err := s.store.UpsertGroup(grp); err != nil {
		return protocol.BotGroup{}, err
	}
	return grp, nil
}

// RemoveMember 移出群聊成员并清理其已读记录（成员数不低于下限）。
func (s *Service) RemoveMember(groupID, botID string) (protocol.BotGroup, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	grp, ok := s.findGroupLocked(groupID)
	if !ok {
		return protocol.BotGroup{}, false, ErrGroupNotFound
	}
	if len(grp.MemberIDs) <= minMembers {
		return grp, false, nil
	}
	kept := make([]string, 0, len(grp.MemberIDs))
	removed := false
	for _, id := range grp.MemberIDs {
		if id == botID {
			removed = true
			continue
		}
		kept = append(kept, id)
	}
	if !removed {
		return grp, false, nil
	}
	grp.MemberIDs = kept
	delete(grp.SeenIDs, botID)
	if err := s.store.UpsertGroup(grp); err != nil {
		return protocol.BotGroup{}, false, err
	}
	return grp, true, nil
}

// PostUserMessage 用户在群里发言：以 botId == groupId 的已完成任务落盘（附件归档至群目录），并将被 @ 的群外 Bot 拉入群。
func (s *Service) PostUserMessage(
	groupID string,
	prompt string,
	segments []protocol.MessageSegment,
	attachments *protocol.MessageAttachments,
) (protocol.DispatchTask, []string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	grp, ok := s.findGroupLocked(groupID)
	if !ok {
		return protocol.DispatchTask{}, nil, ErrGroupNotFound
	}

	taskID := util.NewUUID()
	archived, persistedSegments, err := ArchiveAttachments(attachments, taskID, dataDir(s.store.RootDir(), grp.ID), segments)
	if err != nil {
		return protocol.DispatchTask{}, nil, err
	}
	now := protocol.NowTimestamp()
	displayPrompt := prompt
	gid := grp.ID
	post := protocol.DispatchTask{
		ID:            taskID,
		BotID:         grp.ID,
		BotName:       grp.Name,
		Prompt:        prompt,
		DisplayPrompt: &displayPrompt,
		Segments:      persistedSegments,
		GroupID:       &gid,
		Attachments:   archived,
		CreatedAt:     now,
		CompletedAt:   &now,
		Status:        protocol.TaskStatusCompleted,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := s.store.UpsertTask(post); err != nil {
		return protocol.DispatchTask{}, nil, err
	}

	invited, err := s.inviteMentionedBotsLocked(prompt, grp.ID)
	if err != nil {
		return post, nil, err
	}
	return post, invited, nil
}

// RecordCompletion 群成员任务结束后，将其回复中 @ 到的开启协作的群外 Bot 拉入群（发言方关闭协作时忽略）。
func (s *Service) RecordCompletion(task protocol.DispatchTask) ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if !IsGroupMemberTask(task) || task.GroupID == nil || task.Reply == nil {
		return nil, nil
	}
	bots := s.store.LoadBots()
	var sender *protocol.Bot
	for i := range bots {
		if bots[i].ID == task.BotID {
			b := bots[i]
			sender = &b
			break
		}
	}
	if sender == nil || !isCollaborationEnabled(*sender) {
		return nil, nil
	}
	return s.inviteMentionedBotsLocked(task.Reply.Text, *task.GroupID)
}

// RemoveBotFromAllGroups 在群服务写锁下从所有群聊中移除指定 Bot（深拷贝 SeenIDs 避免共享 map 竞态）。
func (s *Service) RemoveBotFromAllGroups(botID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	for _, grp := range s.store.LoadGroups() {
		if !slices.Contains(grp.MemberIDs, botID) {
			continue
		}
		updated := grp
		kept := make([]string, 0, len(grp.MemberIDs))
		for _, mid := range grp.MemberIDs {
			if mid != botID {
				kept = append(kept, mid)
			}
		}
		updated.MemberIDs = kept
		if grp.SeenIDs != nil {
			cloned := make(map[string][]string, len(grp.SeenIDs))
			for k, v := range grp.SeenIDs {
				if k == botID {
					continue
				}
				cloned[k] = append([]string(nil), v...)
			}
			updated.SeenIDs = cloned
		}
		if err := s.store.UpsertGroup(updated); err != nil {
			return err
		}
	}
	return nil
}

// PrepareDeliveries 为群中被触发的成员写好任务或补充投递并更新 seenIds，返回待发送投递列表。
func (s *Service) PrepareDeliveries(groupID string) ([]Delivery, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	grp, ok := s.findGroupLocked(groupID)
	if !ok {
		return nil, nil
	}
	tasks := s.store.LoadTasks()
	messages := messagesFromTasks(tasks, groupID)
	if len(messages) == 0 {
		return nil, nil
	}

	// 计算用户上次发言后的连续 Bot 发言数，达到上限停止自动投递防止无限接力
	lastUserIdx := -1
	for i := len(messages) - 1; i >= 0; i-- {
		if messages[i].SenderBotID == nil {
			lastUserIdx = i
			break
		}
	}
	botStreak := len(messages) - 1 - lastUserIdx
	if botStreak >= maxBotMessagesPerUserMessage {
		return nil, nil
	}

	pendingByBot := make(map[string]protocol.DispatchTask)
	postByID := make(map[string]protocol.DispatchTask)
	for _, tk := range tasks {
		if tk.GroupID == nil || *tk.GroupID != groupID {
			continue
		}
		if isGroupPost(tk) {
			postByID[tk.ID] = tk
		}
		if IsGroupMemberTask(tk) && protocol.IsPendingTaskStatus(tk.Status) {
			if _, exists := pendingByBot[tk.BotID]; !exists {
				pendingByBot[tk.BotID] = tk
			}
		}
	}

	bots := s.store.LoadBots()
	botByID := make(map[string]protocol.Bot, len(bots))
	for _, b := range bots {
		botByID[b.ID] = b
	}

	liveIDs := make(map[string]struct{}, len(messages))
	for _, m := range messages {
		liveIDs[m.ID] = struct{}{}
	}

	var deliveries []Delivery
	if grp.SeenIDs == nil {
		grp.SeenIDs = map[string][]string{}
	}

	for _, memberID := range grp.MemberIDs {
		bot, exists := botByID[memberID]
		if !exists || !isCollaborationEnabled(bot) {
			continue
		}
		running, hasPending := pendingByBot[memberID]
		// 已回复但本轮未结束、或尚在排队的成员先不投递，等本轮结束后再合并补投
		if hasPending && (running.Status != protocol.TaskStatusRunning || running.Reply != nil) {
			continue
		}

		seenSet := make(map[string]struct{}, len(grp.SeenIDs[memberID]))
		for _, id := range grp.SeenIDs[memberID] {
			seenSet[id] = struct{}{}
		}
		unseen := make([]groupMessage, 0)
		for _, m := range messages {
			if m.SenderBotID != nil && *m.SenderBotID == memberID {
				continue
			}
			if _, seen := seenSet[m.ID]; !seen {
				unseen = append(unseen, m)
			}
		}
		// 没被触发时不记已看过：这些消息留到下次触发时作为上下文一起投递
		triggered := false
		for _, m := range unseen {
			if triggers(m, bot, bots) {
				triggered = true
				break
			}
		}
		if !triggered {
			continue
		}

		// 取未看过消息中最近一条带附件的用户发言附件一并转给成员
		var latestAttachments *protocol.MessageAttachments
		for i := len(unseen) - 1; i >= 0; i-- {
			if post, isPost := postByID[unseen[i].ID]; isPost && hasAttachments(post.Attachments) {
				latestAttachments = post.Attachments
				break
			}
		}

		prompt := buildPrompt(grp, bot, unseen, bots, hasPending)
		if hasPending {
			followUpID := util.NewUUID()
			archived, _, err := ArchiveAttachments(latestAttachments, followUpID, bot.WorkspacePath, nil)
			if err != nil {
				return nil, err
			}
			fu := protocol.TaskFollowUp{
				ID:          followUpID,
				Prompt:      prompt,
				Attachments: archived,
				CreatedAt:   protocol.NowTimestamp(),
				SendNow:     false,
			}
			updated, merged, err := s.store.UpdateTask(running.ID, func(tk *protocol.DispatchTask) bool {
				if tk.Status != protocol.TaskStatusRunning || tk.Reply != nil {
					return false
				}
				tk.FollowUps = append(append([]protocol.TaskFollowUp(nil), tk.FollowUps...), fu)
				return true
			})
			if err != nil {
				_ = os.RemoveAll(filepath.Join(bot.WorkspacePath, "inbox", followUpID))
				return nil, err
			}
			if !merged {
				// 并发窗口内成员已回复或结束本轮：清理归档目录并跳过本次 seenIds 推进，留待本轮结束后作为新任务补投
				_ = os.RemoveAll(filepath.Join(bot.WorkspacePath, "inbox", followUpID))
				continue
			}
			deliveries = append(deliveries, Delivery{
				Kind:      DeliveryKindFollowUp,
				Task:      updated,
				FollowUp:  &fu,
				Bot:       bot,
				GroupName: grp.Name,
			})
		} else {
			taskID := util.NewUUID()
			archived, _, err := ArchiveAttachments(latestAttachments, taskID, bot.WorkspacePath, nil)
			if err != nil {
				return nil, err
			}
			gid := groupID
			task := protocol.DispatchTask{
				ID:          taskID,
				BotID:       bot.ID,
				BotName:     bot.Name,
				Prompt:      prompt,
				GroupID:     &gid,
				Attachments: archived,
				CreatedAt:   protocol.NowTimestamp(),
				Status:      protocol.TaskStatusQueued,
				FollowUps:   []protocol.TaskFollowUp{},
				PostReplies: []protocol.TaskReply{},
				Steps:       []protocol.TaskStep{},
			}
			if err := s.store.UpsertTask(task); err != nil {
				return nil, err
			}
			deliveries = append(deliveries, Delivery{
				Kind:      DeliveryKindTask,
				Task:      task,
				Bot:       bot,
				GroupName: grp.Name,
			})
		}

		// 已看过记录只保留仍存在的消息 ID，防止无限增长
		nextSeen := make([]string, 0, len(grp.SeenIDs[memberID])+len(unseen))
		for _, id := range grp.SeenIDs[memberID] {
			if _, alive := liveIDs[id]; alive {
				nextSeen = append(nextSeen, id)
			}
		}
		for _, m := range unseen {
			nextSeen = append(nextSeen, m.ID)
		}
		grp.SeenIDs[memberID] = nextSeen
		if err := s.store.UpsertGroup(grp); err != nil {
			return nil, err
		}
	}

	return deliveries, nil
}

func (s *Service) findGroupLocked(groupID string) (protocol.BotGroup, bool) {
	for _, g := range s.store.LoadGroups() {
		if g.ID == groupID {
			return g, true
		}
	}
	return protocol.BotGroup{}, false
}

func (s *Service) inviteMentionedBotsLocked(text, groupID string) ([]string, error) {
	grp, ok := s.findGroupLocked(groupID)
	if !ok {
		return nil, nil
	}
	invited := findMentionedOutsideBots(text, grp, s.store.LoadBots())
	if len(invited) == 0 {
		return nil, nil
	}
	grp.MemberIDs = append(grp.MemberIDs, invited...)
	if err := s.store.UpsertGroup(grp); err != nil {
		return nil, err
	}
	return invited, nil
}
