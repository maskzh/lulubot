package engine

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// MCP 头像相关常量。
const (
	// maxAvatarBytes Bot 自定义图片头像允许的最大字节数（2 MiB）。
	maxAvatarBytes int64 = 2 * 1024 * 1024
	// maxEmojiRunes Bot 单个 emoji 头像允许的最大码点数量上限（兼容组合 emoji）。
	maxEmojiRunes = 8
	// avatarDirPerm 创建头像目录使用的默认权限。
	avatarDirPerm os.FileMode = 0o755
	// avatarFilePerm 复制头像文件使用的默认权限。
	avatarFilePerm os.FileMode = 0o644
)

var allowedAvatarExts = map[string]struct{}{
	".png": {}, ".jpg": {}, ".jpeg": {}, ".heic": {}, ".webp": {}, ".gif": {},
}

// UpdateProfile 更新调用方 Bot 自身的名称、简介、头像或角色设定。
func (b *engineMCPBackend) UpdateProfile(_ context.Context, caller protocol.Bot, params mcp.ProfileUpdateParams) (string, error) {
	bots := b.eng.store.LoadBots()
	var target protocol.Bot
	found := false
	for _, bot := range bots {
		if bot.ID == caller.ID {
			target = bot
			found = true
			break
		}
	}
	if !found {
		return "", mcp.ToolError{Message: fmt.Sprintf("没有名为「%s」的 Bot", caller.Name)}
	}
	if params.Name != nil {
		trimmed := strings.TrimSpace(*params.Name)
		if trimmed != "" {
			for _, other := range bots {
				if other.ID != target.ID && other.Name == trimmed {
					return "", mcp.ToolError{Message: fmt.Sprintf("已有 Bot 叫「%s」", trimmed)}
				}
			}
			target.Name = trimmed
		}
	}
	if params.Summary != nil {
		trimmed := strings.TrimSpace(*params.Summary)
		if trimmed == "" {
			target.Summary = nil
		} else {
			target.Summary = &trimmed
		}
	}
	if params.Avatar != nil {
		trimmed := strings.TrimSpace(*params.Avatar)
		if trimmed != "" {
			av, err := b.storeAvatar(trimmed, target)
			if err != nil {
				return "", err
			}
			target.Avatar = &av
		}
	}
	if err := b.eng.store.UpsertBot(target); err != nil {
		return "", err
	}
	if params.Instructions != nil {
		if err := adapter.WriteCustomInstructions(*params.Instructions, target); err != nil {
			return "", err
		}
	}
	if err := b.eng.prepareWorkspace(target); err != nil {
		return "", err
	}
	b.notifyStoreChanged()
	if target.Summary != nil && *target.Summary != "" {
		return fmt.Sprintf("已更新：%s — %s", target.Name, *target.Summary), nil
	}
	return fmt.Sprintf("已更新：%s", target.Name), nil
}

// ListBots 列出已开启协作能力的 Bot 列表。
func (b *engineMCPBackend) ListBots(ctx context.Context, caller protocol.Bot) (string, error) {
	bots := b.eng.store.LoadBots()
	var lines []string
	for _, bot := range bots {
		if !mcp.IsToolGroupEnabled(bot, protocol.ToolGroupCollaboration) {
			continue
		}
		agentName := bot.AgentID
		if ag, ok := b.eng.findAgent(bot.AgentID); ok {
			agentName = ag.Name
		}
		stateTitle := "未启动"
		if b.eng.runtime != nil && b.eng.runtime.IsAvailable() {
			stateTitle = botStateTitle(b.eng.runtime.QueryTerminalStatus(ctx, bot.HerdrSessionName).State)
		}
		tags := []string{agentName, stateTitle}
		if bot.IsLead {
			tags = append(tags, "lead")
		}
		if bot.ID == caller.ID {
			tags = append(tags, "你自己")
		}
		summary := "暂无简介"
		if bot.Summary != nil && strings.TrimSpace(*bot.Summary) != "" {
			summary = *bot.Summary
		}
		lines = append(lines, fmt.Sprintf("- %s（%s）：%s", bot.Name, strings.Join(tags, " · "), summary))
	}
	if len(lines) == 0 {
		return "还没有 Bot", nil
	}
	return strings.Join(lines, "\n"), nil
}

// SendBotMessage 异步向另一个 Bot 派发协作任务，并按需懒建共享协作板与继承任务链。
func (b *engineMCPBackend) SendBotMessage(ctx context.Context, caller protocol.Bot, targetBot, message, parentTaskID string) (string, error) {
	if !mcp.IsToolGroupEnabled(caller, protocol.ToolGroupCollaboration) {
		return "", mcp.ToolError{Message: "当前 Bot 未开启协作能力"}
	}
	target, err := b.findBotByNameOrID(targetBot)
	if err != nil {
		return "", err
	}
	if target.ID == caller.ID {
		return "", mcp.ToolError{Message: "不能给自己发消息"}
	}
	if !mcp.IsToolGroupEnabled(target, protocol.ToolGroupCollaboration) {
		return "", mcp.ToolError{Message: fmt.Sprintf("Bot「%s」未开启协作能力", target.Name)}
	}
	body := strings.TrimSpace(message)
	if body == "" {
		return "", mcp.ToolError{Message: "消息不能为空"}
	}

	now := b.eng.clock().UTC()
	taskID := makeTaskID(now)
	parent := b.eng.resolveParentTaskForBotSend(caller.ID, parentTaskID)
	rootID := taskID
	var parentPtr *string
	parentIDStr := ""
	relayDepth := 0
	if parent != nil {
		parentIDStr = parent.ID
		p := parent.ID
		parentPtr = &p
		relayDepth = parent.RelayDepth + 1
		if parent.RootTaskID != nil && strings.TrimSpace(*parent.RootTaskID) != "" {
			rootID = *parent.RootTaskID
		} else {
			rootID = parent.ID
			b.eng.mutateTask(parent.ID, func(tk *protocol.DispatchTask) {
				if tk.RootTaskID == nil || strings.TrimSpace(*tk.RootTaskID) == "" {
					r := rootID
					tk.RootTaskID = &r
				}
			})
		}
	}

	fromID := caller.ID
	senderID := caller.ID
	dp := body
	rootCopy := rootID
	task := protocol.DispatchTask{
		ID:            taskID,
		BotID:         target.ID,
		BotName:       target.Name,
		Prompt:        body,
		DisplayPrompt: &dp,
		FromBotID:     &fromID,
		SenderBotID:   &senderID,
		RootTaskID:    &rootCopy,
		ParentTaskID:  parentPtr,
		RelayDepth:    relayDepth,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusRunning,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if parent != nil {
		if err := b.eng.ensureRootBoardSeeded(*parent, rootID); err != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("初始化共享协作板失败：%v", err)}
		}
	}
	if _, _, err := b.eng.store.AppendBoardEntry(rootID, store.BoardEntry{
		Timestamp:    protocol.NewTimestamp(now),
		Kind:         store.BoardEntryKindDispatch,
		TaskID:       task.ID,
		ParentTaskID: parentIDStr,
		FromBotID:    caller.ID,
		FromName:     caller.Name,
		TargetBotID:  target.ID,
		TargetName:   target.Name,
		Mentions:     []string{target.Name},
		Text:         body,
		Depth:        relayDepth,
		DedupKey:     "dispatch:" + task.ID,
	}); err != nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("写入共享协作板失败：%v", err)}
	}
	b.eng.ensureBoardCoordinator(rootID, caller.ID)

	// 在单写者循环内原子检查目标 Bot 是否忙碌：忙时只登记 pendingWake，待空闲后合并拉取，不并发打断
	var queuedForBusy bool
	var upsertErr error
	b.eng.doSync(func() {
		b.eng.reloadTasksLocked(false)
		if b.eng.isBotBusySingleChatLocked(target.ID) {
			b.eng.markBoardPendingWakeLocked(rootID, target.ID, caller.ID)
			queuedForBusy = true
			return
		}
		if err := b.eng.store.UpsertTask(task); err != nil {
			upsertErr = err
			return
		}
		b.eng.reloadTasksLocked(true)
	})
	if upsertErr != nil {
		return "", upsertErr
	}
	if queuedForBusy {
		return fmt.Sprintf("「%s」正在处理其他任务，已加入协作队列，待它当前任务结束后会自动处理并同步结果。", target.Name), nil
	}

	if err := b.eng.deliverTaskToRuntime(ctx, task, target); err != nil {
		nowTS := protocol.NewTimestamp(b.eng.clock().UTC())
		errMsg := err.Error()
		b.eng.mutateTask(task.ID, func(tk *protocol.DispatchTask) {
			tk.Status = protocol.TaskStatusFailed
			tk.CompletedAt = &nowTS
			tk.ErrorMessage = &errMsg
		})
		_, _, _ = b.eng.store.AppendBoardEntry(rootID, store.BoardEntry{
			Timestamp:    nowTS,
			Kind:         store.BoardEntryKindSystem,
			TaskID:       task.ID,
			ParentTaskID: parentIDStr,
			FromName:     boardSystemSenderName,
			TargetBotID:  caller.ID,
			TargetName:   caller.Name,
			Text:         formatBoardFailureNotice(target.Name, false, errMsg),
			Depth:        relayDepth,
			DedupKey:     "task-failed:" + task.ID,
		})
		b.notifyStoreChanged()
		return "", err
	}
	b.notifyStoreChanged()
	return fmt.Sprintf("已发给「%s」。它完成后，结论会作为新消息转交给你。", target.Name), nil
}

// CreateBot Lead 专属创建新 Bot。
func (b *engineMCPBackend) CreateBot(_ context.Context, caller protocol.Bot, params mcp.CreateBotParams) (string, error) {
	if err := b.requireLead(caller); err != nil {
		return "", err
	}
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return "", mcp.ToolError{Message: "名字不能为空"}
	}
	for _, existing := range b.eng.store.LoadBots() {
		if existing.Name == name {
			return "", mcp.ToolError{Message: "已存在同名 Bot"}
		}
	}
	bot, err := b.eng.createBotRecord(name, params.Summary, params.AgentID, params.Instructions, "")
	if err != nil {
		return "", err
	}
	b.eng.doSync(func() {
		b.eng.reloadLocked(true)
		b.eng.initializeReadCursorLocked(bot.ID, b.eng.clock().UTC())
	})
	return fmt.Sprintf("已创建「%s」，工作目录 %s", bot.Name, bot.WorkspacePath), nil
}

// UpdateBot Lead 专属更新指定 Bot。
func (b *engineMCPBackend) UpdateBot(_ context.Context, caller protocol.Bot, params mcp.UpdateBotParams) (string, error) {
	if err := b.requireLead(caller); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(params.BotName)
	if err != nil {
		return "", err
	}
	if params.NewName != nil && strings.TrimSpace(*params.NewName) != "" {
		bot.Name = strings.TrimSpace(*params.NewName)
	}
	if params.Summary != nil {
		trimmed := strings.TrimSpace(*params.Summary)
		if trimmed == "" {
			bot.Summary = nil
		} else {
			bot.Summary = &trimmed
		}
	}
	if err := b.eng.store.UpsertBot(bot); err != nil {
		return "", err
	}
	if params.Instructions != nil {
		if err := adapter.WriteCustomInstructions(*params.Instructions, bot); err != nil {
			return "", err
		}
	}
	if err := b.eng.prepareWorkspace(bot); err != nil {
		return "", err
	}
	b.notifyStoreChanged()
	return fmt.Sprintf("已更新「%s」", bot.Name), nil
}

// DeleteBot Lead 专属删除指定 Bot（不可删除自己）。
func (b *engineMCPBackend) DeleteBot(_ context.Context, caller protocol.Bot, botName string, purgeData bool) (string, error) {
	if err := b.requireLead(caller); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(botName)
	if err != nil {
		return "", err
	}
	if bot.ID == caller.ID {
		return "", mcp.ToolError{Message: "lead 不能删除自己"}
	}
	if err := b.eng.deleteBot(bot, purgeData); err != nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("删除 Bot 失败：%v", err)}
	}
	if purgeData {
		return fmt.Sprintf("已彻底删除「%s」（已一并清理工作目录与专属长期记忆）", bot.Name), nil
	}
	return fmt.Sprintf("已删除「%s」（工作目录与长期记忆保留）", bot.Name), nil
}

func (b *engineMCPBackend) forwardBotSupplement(caller, requester protocol.Bot, origTask protocol.DispatchTask, body string) error {
	now := b.eng.clock().UTC()
	senderID := caller.ID
	dp := body
	var rootTaskID *string
	if origTask.RootTaskID != nil && strings.TrimSpace(*origTask.RootTaskID) != "" {
		r := *origTask.RootTaskID
		rootTaskID = &r
	}
	parentID := origTask.ID
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         requester.ID,
		BotName:       requester.Name,
		Prompt:        body,
		DisplayPrompt: &dp,
		SenderBotID:   &senderID,
		RootTaskID:    rootTaskID,
		ParentTaskID:  &parentID,
		RelayDepth:    origTask.RelayDepth + 1,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusRunning,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if rootTaskID != nil {
		_, _, _ = b.eng.store.AppendBoardEntry(*rootTaskID, store.BoardEntry{
			Timestamp:    protocol.NewTimestamp(now),
			Kind:         store.BoardEntryKindReply,
			TaskID:       task.ID,
			ParentTaskID: origTask.ID,
			FromBotID:    caller.ID,
			FromName:     caller.Name,
			TargetBotID:  requester.ID,
			TargetName:   requester.Name,
			Text:         body,
			Depth:        origTask.RelayDepth,
			DedupKey:     "supplement:" + task.ID,
		})
		var queuedForBusy bool
		var upsertErr error
		b.eng.doSync(func() {
			b.eng.reloadTasksLocked(false)
			if b.eng.isBotBusySingleChatLocked(requester.ID) {
				state, _ := b.eng.store.LoadBoardState(*rootTaskID)
				reqID := ""
				if ptr := b.eng.resolveUpstreamRequesterLocked(origTask, requester.ID, state.CoordinatorBotID); ptr != nil {
					reqID = *ptr
				}
				b.eng.markBoardPendingWakeLocked(*rootTaskID, requester.ID, reqID)
				queuedForBusy = true
				return
			}
			if err := b.eng.store.UpsertTask(task); err != nil {
				upsertErr = err
				return
			}
			b.eng.reloadTasksLocked(true)
		})
		if upsertErr != nil {
			return upsertErr
		}
		if queuedForBusy {
			return nil
		}
	} else {
		if err := b.eng.store.UpsertTask(task); err != nil {
			return err
		}
		b.notifyStoreChanged()
	}
	if err := b.eng.deliverTaskToRuntime(b.eng.ctx, task, requester); err != nil {
		return err
	}
	b.notifyStoreChanged()
	return nil
}

func (b *engineMCPBackend) storeAvatar(raw string, bot protocol.Bot) (string, error) {
	expanded := expandHomePath(raw)
	if !strings.HasPrefix(expanded, "/") {
		if !isValidEmojiAvatar(raw) {
			return "", mcp.ToolError{Message: "头像需要是一个 emoji，或图片文件的绝对路径"}
		}
		return raw, nil
	}
	ext := strings.ToLower(filepath.Ext(expanded))
	if _, ok := allowedAvatarExts[ext]; !ok {
		return "", mcp.ToolError{Message: "头像图片需要是 png / jpg / heic / webp / gif"}
	}
	info, err := os.Stat(expanded)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > maxAvatarBytes {
		return "", mcp.ToolError{Message: "头像图片不存在或超过 2 MB"}
	}
	if err := os.MkdirAll(b.eng.store.AvatarsDir(), avatarDirPerm); err != nil {
		return "", err
	}
	dst := filepath.Join(b.eng.store.AvatarsDir(), fmt.Sprintf("%s-%d%s", bot.ID, b.eng.clock().Unix(), ext))
	srcFile, err := os.Open(expanded)
	if err != nil {
		return "", err
	}
	defer srcFile.Close()
	dstFile, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, avatarFilePerm)
	if err != nil {
		return "", err
	}
	if _, err := io.Copy(dstFile, srcFile); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(dst)
		return "", err
	}
	if err := dstFile.Close(); err != nil {
		return "", err
	}
	return dst, nil
}

func botStateTitle(state string) string {
	switch state {
	case protocol.BotStateIdle:
		return "空闲"
	case protocol.BotStateWorking:
		return "工作中"
	case protocol.BotStateBlocked:
		return "等待确认"
	case protocol.BotStateRunning:
		return "运行中"
	default:
		return "未启动"
	}
}

func isValidEmojiAvatar(raw string) bool {
	runes := []rune(strings.TrimSpace(raw))
	if len(runes) == 0 || len(runes) > maxEmojiRunes {
		return false
	}
	hasEmoji := false
	for _, r := range runes {
		if isEmojiScalar(r) {
			hasEmoji = true
		} else if r != '\u200d' && r != '\ufe0f' && r != '\ufe0e' && r != '\u20e3' && !(r >= 0x1F3FB && r <= 0x1F3FF) {
			return false
		}
	}
	return hasEmoji
}

func isEmojiScalar(r rune) bool {
	switch {
	case r >= 0x1F300 && r <= 0x1FAFF:
		return true
	case r >= 0x2600 && r <= 0x27BF:
		return true
	case r >= 0x2300 && r <= 0x23FF:
		return true
	case r >= 0x1F1E6 && r <= 0x1F1FF:
		return true
	case r == 0x203C || r == 0x2049 || r == 0x2122 || r == 0x2139 ||
		(r >= 0x2194 && r <= 0x21AA) || (r >= 0x25AA && r <= 0x25FE) ||
		r == 0x2B05 || r == 0x2B06 || r == 0x2B07 || r == 0x2B1B || r == 0x2B1C || r == 0x2B50 || r == 0x2B55 ||
		r == 0x3030 || r == 0x303D || r == 0x3297 || r == 0x3299:
		return true
	default:
		return false
	}
}

func expandHomePath(raw string) string {
	if raw == "~" || strings.HasPrefix(raw, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if raw == "~" {
				return home
			}
			return filepath.Join(home, raw[2:])
		}
	}
	return raw
}
