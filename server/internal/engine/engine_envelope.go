package engine

import (
	"fmt"
	"reflect"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 任务 ID、封包与回合判定相关常量。
const (
	// taskIDTimeLayout 生成任务 ID 使用的时间前缀格式。
	taskIDTimeLayout = "20060102-150405"
	// taskIDSuffixLength 任务 ID 尾部随机十六进制字符长度。
	taskIDSuffixLength = 6
	// maxStepsPerTask 单条任务最多保留的过程步骤数。
	maxStepsPerTask = 200
	// replyReminderText 本轮结束未调用 reply 时的标准提醒正文。
	replyReminderText = "你结束了本轮工作，但没有调用 reply，对方看不到你的任何回复。"
	// agyDeliverReplyHint 实验观察项：AGY 常规任务投递信封正文末尾附加的 reply 提醒。
	agyDeliverReplyHint = "完成后必须调用 reply 工具交付结论。"
	// turnProgressInProgress 本轮仍在进行中的判定状态。
	turnProgressInProgress = "inProgress"
	// turnProgressSettling 已回到空闲但仍处于确认期的判定状态。
	turnProgressSettling = "settling"
	// turnProgressEnded 本轮确认已结束的判定状态。
	turnProgressEnded = "ended"
	// turnProgressAgentExited Agent 进程已退出的判定状态。
	turnProgressAgentExited = "agentExited"
	// turnProgressFailed Agent 报错结束的判定状态。
	turnProgressFailed = "failed"
)

type turnProgressResult struct {
	Kind      string
	Remaining time.Duration
	Reason    string
}

func makeTaskID(now time.Time) string {
	hexID := strings.ReplaceAll(util.NewUUID(), "-", "")
	return fmt.Sprintf("%s-%s", now.Local().Format(taskIDTimeLayout), hexID[:taskIDSuffixLength])
}

func newProactiveTask(bot protocol.Bot, threadID, text, label string, now time.Time) protocol.DispatchTask {
	ts := protocol.NewTimestamp(now)
	trimmedLabel := strings.TrimSpace(label)
	if threadID == "" {
		threadID = bot.ID
	}
	return protocol.DispatchTask{
		ID:          "post-" + makeTaskID(now),
		BotID:       bot.ID,
		BotName:     bot.Name,
		ThreadID:    threadID,
		Prompt:      "",
		CreatedAt:   ts,
		Status:      protocol.TaskStatusRunning,
		Reply:       &protocol.TaskReply{Text: text, CreatedAt: ts},
		Label:       &trimmedLabel,
		FollowUps:   []protocol.TaskFollowUp{},
		PostReplies: []protocol.TaskReply{},
		Steps:       []protocol.TaskStep{},
	}
}

func evaluateTurnProgress(task protocol.DispatchTask, status protocol.BotRuntimeStatus, now time.Time, settleDur time.Duration) turnProgressResult {
	if task.AwaitTurnAfter == nil {
		return turnProgressResult{Kind: turnProgressInProgress}
	}
	if status.State == protocol.BotStateOffline && (status.ExitCode != nil || status.ExitReason != nil) {
		return turnProgressResult{Kind: turnProgressAgentExited}
	}
	if status.State != protocol.BotStateIdle || status.Turn == nil || *status.Turn <= *task.AwaitTurnAfter {
		return turnProgressResult{Kind: turnProgressInProgress}
	}
	if status.ErrorMessage != nil && strings.TrimSpace(*status.ErrorMessage) != "" {
		return turnProgressResult{Kind: turnProgressFailed, Reason: *status.ErrorMessage}
	}
	if status.StatusSince == nil {
		return turnProgressResult{Kind: turnProgressEnded}
	}
	remaining := settleDur - now.Sub(status.StatusSince.Time)
	if remaining > 0 {
		return turnProgressResult{Kind: turnProgressSettling, Remaining: remaining}
	}
	return turnProgressResult{Kind: turnProgressEnded}
}

func isForwardedBotReply(task protocol.DispatchTask) bool {
	return task.FromBotID == nil && task.SenderBotID != nil && *task.SenderBotID != ""
}

// taskOriginAttrs 拼装消息来源属性（用户 / IM / 其他 Bot 派单 / 卡片系统回调）。
func taskOriginAttrs(task protocol.DispatchTask, botName func(string) string) []envelope.Attr {
	if task.IsSystemMessage() {
		return []envelope.Attr{envelope.AttrString("from", "card")}
	}
	if task.IMSource != nil {
		chat := "dm"
		if task.IMSource.ChatType == "group" {
			chat = "group"
		}
		return []envelope.Attr{envelope.AttrString("from", task.IMSource.ChannelKind), envelope.AttrString("chat", chat)}
	}
	botID := ""
	if task.FromBotID != nil && *task.FromBotID != "" {
		botID = *task.FromBotID
	} else if task.SenderBotID != nil && *task.SenderBotID != "" {
		botID = *task.SenderBotID
	}
	if botID != "" {
		name := botName(botID)
		if name == "" {
			name = botID
		}
		return []envelope.Attr{envelope.AttrString("from", "bot"), envelope.AttrString("bot", name)}
	}
	return []envelope.Attr{envelope.AttrString("from", "user")}
}

func formatDispatchEnvelope(task protocol.DispatchTask, origin []envelope.Attr) string {
	return formatDispatchEnvelopeWithBoard(task, origin, "", "", 0, "")
}

func formatDispatchEnvelopeWithBoard(task protocol.DispatchTask, origin []envelope.Attr, boardSection, sendToken string, attempt int, integration protocol.AgentIntegration) string {
	attrs := make([]envelope.Attr, 0, len(origin)+4)
	attrs = append(attrs, envelope.AttrString("task", task.ID))
	if attempt > 0 {
		attrs = append(attrs, envelope.AttrString("attempt", strconv.Itoa(attempt)))
	}
	if sendToken != "" {
		attrs = append(attrs, envelope.AttrString("send", sendToken))
	}
	attrs = append(attrs, origin...)
	if isForwardedBotReply(task) {
		attrs = append(attrs, envelope.AttrString("kind", "reply"))
	}
	body := combineAttachmentBody(task.Prompt, task.Attachments)
	if strings.TrimSpace(boardSection) != "" {
		body = boardSection + "\n" + body
	}
	if integration == protocol.IntegrationAgy && !isForwardedBotReply(task) {
		body = strings.TrimRight(body, "\n") + "\n\n" + agyDeliverReplyHint
	}
	return envelope.WrapEnvelope(attrs, body)
}

func formatFollowUpEnvelope(fu protocol.TaskFollowUp, task protocol.DispatchTask, origin []envelope.Attr, sendToken string, attempt int) string {
	attrs := make([]envelope.Attr, 0, len(origin)+4)
	attrs = append(attrs, envelope.AttrString("task", task.ID))
	if attempt > 0 {
		attrs = append(attrs, envelope.AttrString("attempt", strconv.Itoa(attempt)))
	}
	if sendToken != "" {
		attrs = append(attrs, envelope.AttrString("send", sendToken))
	}
	attrs = append(attrs, origin...)
	attrs = append(attrs, envelope.AttrString("kind", "followup"))
	return envelope.WrapEnvelope(attrs, combineAttachmentBody(fu.Prompt, fu.Attachments))
}

func formatReplyReminderEnvelope(task protocol.DispatchTask, origin []envelope.Attr, sendToken string, attempt int) string {
	attrs := make([]envelope.Attr, 0, len(origin)+4)
	attrs = append(attrs, envelope.AttrString("task", task.ID))
	if attempt > 0 {
		attrs = append(attrs, envelope.AttrString("attempt", strconv.Itoa(attempt)))
	}
	if sendToken != "" {
		attrs = append(attrs, envelope.AttrString("send", sendToken))
	}
	attrs = append(attrs, origin...)
	attrs = append(attrs, envelope.AttrString("kind", "reminder"))
	return envelope.WrapEnvelope(attrs, replyReminderText)
}

func combineAttachmentBody(prompt string, att *protocol.MessageAttachments) string {
	elements := envelope.FormatAttachmentElements(att)
	if elements == "" {
		return prompt
	}
	return elements + "\n" + prompt
}

// computeTaskDelta 对比新旧任务窗口，计算客户端可直接合并的增量变更；
// 若按客户端合并规则应用后的任务顺序与 newWindow 不一致，返回 false 通知调用方退回全量 tasks 推送。
func computeTaskDelta(oldWindow, newWindow []protocol.DispatchTask) (protocol.TaskDelta, bool) {
	oldIdx := make(map[string]int, len(oldWindow))
	for i := range oldWindow {
		oldIdx[oldWindow[i].ID] = i
	}
	newIdx := make(map[string]int, len(newWindow))
	upserted := make([]protocol.DispatchTask, 0)
	for i := range newWindow {
		tk := newWindow[i]
		newIdx[tk.ID] = i
		prev, exists := oldIdx[tk.ID]
		if !exists || !reflect.DeepEqual(oldWindow[prev], tk) {
			upserted = append(upserted, tk)
		}
	}
	removed := make([]string, 0)
	for i := range oldWindow {
		if _, exists := newIdx[oldWindow[i].ID]; !exists {
			removed = append(removed, oldWindow[i].ID)
		}
	}
	delta := protocol.TaskDelta{Upserted: upserted, RemovedIDs: removed}
	if !taskDeltaMatchesOrder(oldWindow, newWindow, delta) {
		return protocol.TaskDelta{}, false
	}
	return delta, true
}

// taskDeltaMatchesOrder 模拟 Swift 客户端 TaskDelta.applied(to:) 的合并顺序并校验是否与 newWindow 逐项一致。
func taskDeltaMatchesOrder(oldWindow, newWindow []protocol.DispatchTask, delta protocol.TaskDelta) bool {
	removed := make(map[string]struct{}, len(delta.RemovedIDs))
	for _, id := range delta.RemovedIDs {
		removed[id] = struct{}{}
	}
	pending := make(map[string]struct{}, len(delta.Upserted))
	for _, tk := range delta.Upserted {
		pending[tk.ID] = struct{}{}
	}
	keptIDs := make([]string, 0, len(oldWindow))
	for _, tk := range oldWindow {
		if _, isRemoved := removed[tk.ID]; isRemoved {
			continue
		}
		delete(pending, tk.ID)
		keptIDs = append(keptIDs, tk.ID)
	}
	appliedIDs := make([]string, 0, len(newWindow))
	for _, tk := range delta.Upserted {
		if _, stillNew := pending[tk.ID]; stillNew {
			appliedIDs = append(appliedIDs, tk.ID)
		}
	}
	appliedIDs = append(appliedIDs, keptIDs...)
	if len(appliedIDs) != len(newWindow) {
		return false
	}
	for i, tk := range newWindow {
		if appliedIDs[i] != tk.ID {
			return false
		}
	}
	return true
}
