package engine

import (
	"fmt"
	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// 共享协作板上下文注入、路由保护与标签常量。
const (
	// defaultMaxBoardRelayDepth 协作板单棵任务树允许的最大接力深度。
	defaultMaxBoardRelayDepth = 4
	// defaultMaxBoardWakes 协作板单棵任务树允许的最大自动唤醒总次数。
	defaultMaxBoardWakes = 12
	// maxBoardEnvelopeEntries 单次 envelope 最多注入的共享板增量条目数。
	maxBoardEnvelopeEntries = 10
	// maxQuotedBoardRecallEntries 用户引用历史协作板且无新增未读时，回溯展示的最近条目数上限。
	maxQuotedBoardRecallEntries = 5
	// maxBoardEntryRunes 单条板消息注入到 envelope 时的最大字符（rune）数。
	maxBoardEntryRunes = 600
	// maxBoardEnvelopeRunes 单次 envelope 注入共享板正文的总字符（rune）预算上限。
	maxBoardEnvelopeRunes = 4000
	// boardEnvelopeTag 共享板外层 XML 标签名。
	boardEnvelopeTag = "board"
	// boardEntryTag 共享板单条记录 XML 标签名。
	boardEntryTag = "entry"
	// boardOmittedTag 共享板省略计数 XML 标签名。
	boardOmittedTag = "omitted"
	// boardUserSenderName 根任务来自用户时在共享板上显示的默认发送者名称。
	boardUserSenderName = "用户"
	// boardSystemSenderName 引擎写入系统熔断条目时显示的发送者名称。
	boardSystemSenderName = "系统"
	// boardTruncateSuffix 板消息超长截断时追加的省略后缀。
	boardTruncateSuffix = "…"
	// boardAttrTruncated 共享板 XML 中标识内容存在截断或省略的属性名。
	boardAttrTruncated = "truncated"
	// boardAttrFromSeq 共享板 XML 中标识起始 seq 的属性名。
	boardAttrFromSeq = "from_seq"
	// boardAttrToSeq 共享板 XML 中标识结束 seq 的属性名。
	boardAttrToSeq = "to_seq"
	// boardAttrPending 共享板 XML 中标识尚未完成的下游成员名单的属性名。
	boardAttrPending = "pending"
	// boardMergedWakePromptFmt 忙时合并拉取多条板消息时的默认提示正文格式。
	boardMergedWakePromptFmt = "协作板有 %d 条新进展，请结合上方 <board> 记录继续处理。"
	// boardTaskFailedNoticeFmt 协作任务带原因失败时写入共享板并回流上游的提示格式。
	boardTaskFailedNoticeFmt = "协作任务失败：「%s」未能完成任务（原因：%s）。"
	// boardTaskFailedNoReasonNoticeFmt 协作任务无明确原因失败时写入共享板并回流上游的提示格式。
	boardTaskFailedNoReasonNoticeFmt = "协作任务失败：「%s」未能完成任务。"
	// boardTaskCancelledNoticeFmt 协作任务被取消时写入共享板并回流上游的提示格式。
	boardTaskCancelledNoticeFmt = "协作任务已取消：「%s」的任务被取消。"
	// boardTaskCancelledReasonNoticeFmt 协作任务带原因取消时写入共享板并回流上游的提示格式。
	boardTaskCancelledReasonNoticeFmt = "协作任务已取消：「%s」的任务被取消（原因：%s）。"
)

// resolveParentTaskForBotSend 解析 bot_message_send 对应的父任务：
// 优先采用显式传入的 parentTaskID（须归属 caller 当前话题）；缺省时仅当该话题恰好存在 1 条运行中任务时采纳，避免并发歧义串树。
func (e *Engine) resolveParentTaskForBotSend(callerID, callerThreadID, explicitParentTaskID string) *protocol.DispatchTask {
	tasks := e.store.LoadTasks()
	trimmed := strings.TrimSpace(explicitParentTaskID)
	if trimmed != "" {
		for _, tk := range tasks {
			if tk.ID == trimmed && tk.BotID == callerID && (callerThreadID == "" || tk.ThreadID == callerThreadID) {
				cp := tk
				return &cp
			}
		}
		return nil
	}
	var matched *protocol.DispatchTask
	count := 0
	for _, tk := range tasks {
		if tk.BotID == callerID && (callerThreadID == "" || tk.ThreadID == callerThreadID) && tk.Status == protocol.TaskStatusRunning {
			cp := tk
			matched = &cp
			count++
			if count > 1 {
				return nil
			}
		}
	}
	if count == 1 {
		return matched
	}
	return nil
}

// ensureRootBoardSeeded 在首次升级为协作树时将根任务原始内容补写为共享板 #1 条目（按 root:<id> 幂等去重）。
func (e *Engine) ensureRootBoardSeeded(parent protocol.DispatchTask, rootTaskID string) error {
	if strings.TrimSpace(rootTaskID) == "" {
		return nil
	}
	rootTask := parent
	if parent.ID != rootTaskID {
		for _, tk := range e.store.LoadTasks() {
			if tk.ID == rootTaskID {
				rootTask = tk
				break
			}
		}
		if rootTask.ID != rootTaskID {
			return nil
		}
	}
	text := strings.TrimSpace(rootTask.UserFacingPrompt())
	if text == "" {
		return nil
	}
	fromBotID := ""
	fromName := boardUserSenderName
	if rootTask.SenderBotID != nil && *rootTask.SenderBotID != "" {
		fromBotID = *rootTask.SenderBotID
		fromName = e.botNameByID(fromBotID)
	} else if rootTask.FromBotID != nil && *rootTask.FromBotID != "" {
		fromBotID = *rootTask.FromBotID
		fromName = e.botNameByID(fromBotID)
	}
	if _, _, err := e.appendBoardEntryRawLocked(rootTaskID, store.BoardEntry{
		Timestamp: rootTask.CreatedAt,
		Kind:      store.BoardEntryKindRoot,
		TaskID:    rootTask.ID,
		FromBotID: fromBotID,
		FromName:  fromName,
		Text:      text,
		Depth:     0,
		DedupKey:  "root:" + rootTaskID,
	}); err != nil {
		return err
	}
	e.ensureBoardCoordinator(rootTaskID, rootTask.BotID)
	return nil
}

// ensureBoardCoordinator 记录协作树的根协调者 Bot ID（仅首次设置，不覆盖已有值）。
func (e *Engine) ensureBoardCoordinator(rootTaskID, coordinatorBotID string) {
	if strings.TrimSpace(rootTaskID) == "" || strings.TrimSpace(coordinatorBotID) == "" {
		return
	}
	_, _, _ = e.store.UpdateBoardState(rootTaskID, func(state *store.BoardState) bool {
		if state.CoordinatorBotID != "" {
			return false
		}
		state.CoordinatorBotID = coordinatorBotID
		return true
	})
}

// appendBoardReply 将协作树内单聊任务的回复写入共享板并推进发言方自身的已读水位。
func (e *Engine) appendBoardReply(task protocol.DispatchTask, caller protocol.Bot, body, dedupKey string) error {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" {
		return nil
	}
	var appendErr error
	if !e.doSync(func() { appendErr = e.appendBoardReplyLocked(task, caller, trimmed, dedupKey) }) {
		return fmt.Errorf("引擎正在停止")
	}
	return appendErr
}

func (e *Engine) appendBoardReplyLocked(task protocol.DispatchTask, caller protocol.Bot, trimmed, dedupKey string) error {
	entry := store.BoardEntry{
		Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindReply, TurnID: task.TurnID,
		TaskID: task.ID, ParentTaskID: ptrValue(task.ParentTaskID), FromBotID: caller.ID, FromName: caller.Name,
		FromThreadID: task.ThreadID, TargetBotID: ptrValue(task.FromBotID), TargetThreadID: ptrValue(task.FromThreadID),
		Text: trimmed, Depth: task.RelayDepth, DedupKey: dedupKey,
	}
	if entry.TargetBotID != "" {
		entry.TargetName = e.botNameByID(entry.TargetBotID)
	}
	if project, ok := e.projectForTaskLocked(task); ok {
		// 项目看板只承载协作总线事件：无有效跨 Bot 接收方（面向用户回复）一律不写入
		if strings.TrimSpace(entry.TargetBotID) == "" {
			return nil
		}
		callerBot, exists := e.findBotLocked(caller.ID)
		if project.Status == protocol.ProjectStatusActive && exists && isBotProjectMember(project, callerBot) {
			_, _, err := e.appendBoardEntryLocked(project.ID, entry)
			return err
		}
		return nil
	}
	rootID := ptrValue(task.RootTaskID)
	if rootID == "" {
		return nil
	}
	if entry.TargetBotID != "" {
		for _, m := range parseBoardMentions(trimmed, caller, e.store.LoadBots()) {
			entry.Mentions = append(entry.Mentions, m.Name)
		}
	}
	_, _, err := e.appendBoardEntryRawLocked(rootID, entry)
	return err
}

func newTurnID(now time.Time) string {
	return fmt.Sprintf("u-%s-%s", now.Local().Format(taskIDTimeLayout), strings.ReplaceAll(util.NewUUID(), "-", "")[:4])
}

func (e *Engine) currentTurnIDForThreadLocked(threadID string) string {
	fallback := ""
	for _, tk := range e.tasks {
		if tk.ThreadID != threadID || tk.TurnID == "" {
			continue
		}
		if protocol.IsPendingTaskStatus(tk.Status) {
			return tk.TurnID
		}
		fallback = tk.TurnID
	}
	if fallback != "" {
		return fallback
	}
	return newTurnID(e.clock().UTC())
}

func (e *Engine) projectForTaskLocked(task protocol.DispatchTask) (protocol.Project, bool) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = task.BotID
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return protocol.Project{}, false
	}
	return e.projectOfThreadLocked(th)
}

func (e *Engine) boardKeyForTaskLocked(task protocol.DispatchTask) string {
	if project, ok := e.projectForTaskLocked(task); ok {
		return project.ID
	}
	return ptrValue(task.RootTaskID)
}

func (e *Engine) appendBoardEntryLocked(boardKey string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	// 卡片已停用：历史 kind=card 日志只读兼容，新写入只接受总线类条目。
	if entry.Kind == store.BoardEntryKindCard {
		return store.BoardEntry{}, false, fmt.Errorf("卡片已停用，事项请用话题承载")
	}
	project, isProject := e.findProjectLocked(boardKey)
	if isProject && project.Status != protocol.ProjectStatusActive {
		return store.BoardEntry{}, false, fmt.Errorf("项目「%s」已归档或正在归档，看板已冻结", project.Name)
	}
	res, inserted, err := e.appendBoardEntryRawLocked(boardKey, entry)
	return res, inserted, err
}

func (e *Engine) markProjectBoardReadLocked(threadID string, seq int, actorBot protocol.Bot) {
	th, _, ok := e.findThreadLocked(threadID)
	if seq <= 0 || strings.TrimSpace(threadID) == "" || !ok {
		return
	}
	project, ok := e.projectOfThreadLocked(th)
	if !ok || project.Status != protocol.ProjectStatusActive {
		return
	}
	state, err := e.store.LoadBoardState(project.ID)
	if err != nil || seq <= state.ReadSeqByThread[threadID] {
		return
	}
	_, _, _ = e.appendBoardEntryLocked(project.ID, store.BoardEntry{
		Kind: store.BoardEntryKindRead, FromBotID: actorBot.ID, FromName: actorBot.Name, FromThreadID: threadID,
		Text: fmt.Sprintf("已读至 #%d", seq), ReadSeq: seq, DedupKey: fmt.Sprintf("read:%s:%d", threadID, seq),
	})
}

// parseBoardMentions 从正文中精确解析 @Bot名（跳过 Markdown 代码块与行内代码、按名称长度降序、校验前后词边界、排除自己并尊重协作开关）。
func parseBoardMentions(text string, caller protocol.Bot, bots []protocol.Bot) []protocol.Bot {
	if !mcp.IsToolGroupEnabled(caller, protocol.ToolGroupCollaboration) {
		return nil
	}
	candidates := make([]protocol.Bot, 0, len(bots))
	for _, b := range bots {
		if b.ID == caller.ID || strings.TrimSpace(b.Name) == "" {
			continue
		}
		if !mcp.IsToolGroupEnabled(b, protocol.ToolGroupCollaboration) {
			continue
		}
		candidates = append(candidates, b)
	}
	if len(candidates) == 0 {
		return nil
	}
	// 按名称字节长度降序排列，防止短名抢占长名前缀（如 Code 误中 CodeReview）
	sort.SliceStable(candidates, func(i, j int) bool {
		return len(candidates[i].Name) > len(candidates[j].Name)
	})
	cleaned := stripMarkdownCode(text)
	seen := make(map[string]struct{})
	matched := make([]protocol.Bot, 0)
	for i := 0; i < len(cleaned); i++ {
		if cleaned[i] != '@' {
			continue
		}
		// 前置边界：禁止紧接 ASCII 字母、数字、下划线或点号（避免邮箱 foo@Bot.com / 标识符）
		if i > 0 && isMentionPrevDisallowed(cleaned[i-1]) {
			continue
		}
		rest := cleaned[i+1:]
		for _, cand := range candidates {
			if !strings.HasPrefix(rest, cand.Name) {
				continue
			}
			afterIdx := len(cand.Name)
			if afterIdx < len(rest) && isMentionNextDisallowed(rest[afterIdx]) {
				continue
			}
			if _, dup := seen[cand.ID]; !dup {
				seen[cand.ID] = struct{}{}
				matched = append(matched, cand)
			}
			i += len(cand.Name)
			break
		}
	}
	return matched
}

func isMentionPrevDisallowed(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.'
}

func isMentionNextDisallowed(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// stripMarkdownCode 移除 fenced code block（```）与 inline code（`）内容，防止示例代码中的 @ 误唤醒。
func stripMarkdownCode(text string) string {
	var b strings.Builder
	b.Grow(len(text))
	i := 0
	n := len(text)
	for i < n {
		if strings.HasPrefix(text[i:], "```") {
			end := strings.Index(text[i+3:], "```")
			if end < 0 {
				break
			}
			b.WriteByte(' ')
			i += 3 + end + 3
			continue
		}
		if text[i] == '`' {
			end := strings.IndexByte(text[i+1:], '`')
			if end < 0 {
				b.WriteByte(text[i])
				i++
				continue
			}
			b.WriteByte(' ')
			i += 1 + end + 1
			continue
		}
		b.WriteByte(text[i])
		i++
	}
	return b.String()
}

func (e *Engine) isThreadBusyLocked(threadID string) bool {
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
			return true
		}
	}
	return false
}

// threadOwnerBotIDLocked 返回话题所属 Bot ID；话题已不存在时按默认话题 ID 兜底视为 Bot ID。
func (e *Engine) threadOwnerBotIDLocked(threadID string) string {
	if th, _, ok := e.findThreadLocked(threadID); ok {
		return th.BotID
	}
	return threadID
}

// threadOwnerMapLocked 返回当前全部话题 ID 到所属 Bot ID 的映射（调用方必须位于主循环内）。
func (e *Engine) threadOwnerMapLocked() map[string]string {
	owners := make(map[string]string, len(e.threads))
	for _, th := range e.threads {
		owners[th.ID] = th.BotID
	}
	return owners
}

func (e *Engine) threadProjectMapLocked() map[string]string {
	projects := make(map[string]string)
	for _, th := range e.threads {
		if pid := ptrValue(th.ProjectID); pid != "" {
			projects[th.ID] = pid
		}
	}
	return projects
}

// threadOwnerSnapshot 在主循环内取一次不可变的话题归属快照，供后台协程安全读取。
func (e *Engine) threadOwnerSnapshot() map[string]string {
	var owners map[string]string
	if !e.doSync(func() {
		owners = e.threadOwnerMapLocked()
	}) {
		return map[string]string{}
	}
	return owners
}

// threadOwnerFromMap 从话题归属快照解析所属 Bot ID，缺失时按默认话题 ID 兜底。
func threadOwnerFromMap(threadID string, owners map[string]string) string {
	if owner, ok := owners[threadID]; ok && owner != "" {
		return owner
	}
	return threadID
}

func (e *Engine) boardWakeThreadForBotLocked(boardKey, botID, preferredThreadID string) string {
	isProject := isProjectBoardKey(boardKey)
	if preferredThreadID != "" {
		if th, _, ok := e.findThreadLocked(preferredThreadID); ok && th.BotID == botID && th.IsOpen() {
			if !isProject || ptrValue(th.ProjectID) == boardKey {
				return th.ID
			}
		}
	}
	if isProject {
		for _, th := range e.threads {
			if th.BotID == botID && th.IsOpen() && ptrValue(th.ProjectID) == boardKey {
				return th.ID
			}
		}
		if th, ok := e.defaultThreadForBotLocked(botID); ok && th.IsOpen() && ptrValue(th.ProjectID) == boardKey {
			return th.ID
		}
		return ""
	}
	for _, tk := range e.tasks {
		if tk.BotID != botID || tk.ThreadID == "" || tk.ThreadID == botID {
			continue
		}
		if tk.RootTaskID == nil || strings.TrimSpace(*tk.RootTaskID) != boardKey {
			continue
		}
		if th, _, ok := e.findThreadLocked(tk.ThreadID); ok && th.IsOpen() {
			return th.ID
		}
	}
	return botID
}

// resolveQuotedBoardRoute 根据用户消息附带的引用（QuotedMessages 或内联胶囊 SourceTaskID）解析目标协作板。
// 仅当引用的历史任务已归属某块真实存在的协作板且所有命中均指向同一 rootTaskId 时才返回；普通单聊引用或跨板歧义返回空。
func (e *Engine) resolveQuotedBoardRoute(
	conversationID string,
	attachments *protocol.MessageAttachments,
	segments []protocol.MessageSegment,
) (rootTaskID, parentTaskID string) {
	refIDs := make([]string, 0)
	if attachments != nil {
		for _, q := range attachments.QuotedMessages {
			if tid := strings.TrimSpace(q.TaskID); tid != "" {
				refIDs = append(refIDs, tid)
			}
		}
	}
	if len(refIDs) == 0 {
		for _, seg := range segments {
			if seg.Token != nil && seg.Token.SourceTaskID != nil {
				if tid := strings.TrimSpace(*seg.Token.SourceTaskID); tid != "" {
					refIDs = append(refIDs, tid)
				}
			}
		}
	}
	if len(refIDs) == 0 {
		return "", ""
	}
	resolvedRoot := ""
	resolvedParent := ""
	for _, tid := range refIDs {
		tk, ok := e.store.FindTaskByID(conversationID, tid)
		if !ok {
			continue
		}
		if tk.RootTaskID == nil || strings.TrimSpace(*tk.RootTaskID) == "" {
			continue
		}
		candRoot := strings.TrimSpace(*tk.RootTaskID)
		if !e.store.BoardExists(candRoot) {
			continue
		}
		if resolvedRoot != "" && resolvedRoot != candRoot {
			// 同时引用多块不同协作板存在歧义，不强行归入任一板
			return "", ""
		}
		resolvedRoot = candRoot
		resolvedParent = tk.ID
	}
	return resolvedRoot, resolvedParent
}

// recordUserBoardFeedback 记录用户通过引用切回原协作板的新反馈，并重置该板上一轮的熔断状态与唤醒计数。
func (e *Engine) recordUserBoardFeedback(rootID, entryTaskID, parentTaskID, text string, ts time.Time) {
	if strings.TrimSpace(rootID) == "" {
		return
	}
	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		if !state.CircuitBroken && state.WakeCount == 0 {
			return false
		}
		state.CircuitBroken = false
		state.WakeCount = 0
		return true
	})
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return
	}
	_, _, _ = e.appendBoardEntryRawLocked(rootID, store.BoardEntry{
		Timestamp:    protocol.NewTimestamp(ts),
		Kind:         store.BoardEntryKindFeedback,
		TaskID:       entryTaskID,
		ParentTaskID: parentTaskID,
		FromName:     boardUserSenderName,
		Text:         trimmed,
		Depth:        0,
		DedupKey:     "feedback:" + entryTaskID,
	})
}

// formatBoardFailureNotice 构造协作任务失败或取消时写入共享板并回流上游的提示文本。
func formatBoardFailureNotice(botName string, isCancel bool, reason string) string {
	if isCancel {
		trimmed := strings.TrimSpace(reason)
		if trimmed != "" {
			return fmt.Sprintf(boardTaskCancelledReasonNoticeFmt, botName, trimmed)
		}
		return fmt.Sprintf(boardTaskCancelledNoticeFmt, botName)
	}
	trimmed := strings.TrimSpace(reason)
	if trimmed == "" {
		return fmt.Sprintf(boardTaskFailedNoReasonNoticeFmt, botName)
	}
	return fmt.Sprintf(boardTaskFailedNoticeFmt, botName, trimmed)
}

// resolveUpstreamRequesterLocked 解析目标 Bot 醒来后应回传的上游 requester：
// 协调者返回 nil（收口给用户）；非协调者优先沿父任务回溯其真实上游，缺省兜底协调者。
func (e *Engine) resolveUpstreamRequesterLocked(task protocol.DispatchTask, targetBotID, coordinatorID string) *string {
	if targetBotID == "" || targetBotID == coordinatorID {
		return nil
	}
	if task.ParentTaskID != nil && strings.TrimSpace(*task.ParentTaskID) != "" {
		parentID := strings.TrimSpace(*task.ParentTaskID)
		for _, tk := range e.tasks {
			if tk.ID == parentID && tk.BotID == targetBotID {
				if tk.FromBotID != nil && strings.TrimSpace(*tk.FromBotID) != "" && *tk.FromBotID != targetBotID {
					u := strings.TrimSpace(*tk.FromBotID)
					return &u
				}
				break
			}
		}
	}
	if coordinatorID != "" && coordinatorID != targetBotID {
		c := coordinatorID
		return &c
	}
	return nil
}

// routeFailedOrCancelledTaskLocked 协作任务失败或取消时的异常回流：
// 在共享板记录 system 条目，并将异常结果回流唤醒给真实上游 requester（不计入熔断唤醒额度，确保协作链不静默中断）。
func (e *Engine) routeFailedOrCancelledTaskLocked(task protocol.DispatchTask, isCancel bool, reason string) {
	notice := formatBoardFailureNotice(task.BotName, isCancel, reason)
	statusTag := "failed"
	if isCancel {
		statusTag = "cancelled"
	}
	if project, ok := e.projectForTaskLocked(task); ok {
		if project.Status != protocol.ProjectStatusActive {
			return
		}
		_, _, _ = e.appendBoardEntryLocked(project.ID, store.BoardEntry{
			Kind:         store.BoardEntryKindSystem,
			TurnID:       task.TurnID,
			TaskID:       task.ID,
			ParentTaskID: ptrValue(task.ParentTaskID),
			FromBotID:    protocol.BoardUserActorID,
			FromName:     boardSystemSenderName,
			Text:         notice,
			Depth:        task.RelayDepth,
			DedupKey:     fmt.Sprintf("task-%s:%s", statusTag, task.ID),
		})
		if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
			return
		}
		requester, exists := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
		if !exists || requester.ID == task.BotID {
			return
		}
		turnID := task.TurnID
		if turnID == "" {
			turnID = newTurnID(e.clock().UTC())
		}
		_, _ = e.enqueueOrDeliverBoardWakeLocked(
			project.ID,
			requester,
			ptrValue(task.FromThreadID),
			task.BotID,
			nil,
			task.ID,
			turnID,
			task.RelayDepth+1,
			notice,
			fmt.Sprintf("wake:%s:%s:%s", statusTag, task.ID, requester.ID),
			true,
			"",
		)
		return
	}
	rootID := ""
	if task.RootTaskID != nil {
		rootID = strings.TrimSpace(*task.RootTaskID)
	}
	hasRequester := task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != ""
	if rootID == "" {
		if !hasRequester {
			return
		}
		requester, ok := e.findBotLocked(*task.FromBotID)
		if !ok {
			return
		}
		now := e.clock().UTC()
		senderID := task.BotID
		parentTaskID := task.ID
		forwarded := protocol.DispatchTask{
			ID:            makeTaskID(now),
			BotID:         requester.ID,
			BotName:       requester.Name,
			Prompt:        notice,
			DisplayPrompt: &notice,
			SenderBotID:   &senderID,
			ParentTaskID:  &parentTaskID,
			ThreadID:      e.boardWakeThreadForBotLocked(rootID, requester.ID, ptrValue(task.FromThreadID)),
			RelayDepth:    task.RelayDepth + 1,
			CreatedAt:     protocol.NewTimestamp(now),
			Status:        protocol.TaskStatusQueued,
			FollowUps:     []protocol.TaskFollowUp{},
			PostReplies:   []protocol.TaskReply{},
			Steps:         []protocol.TaskStep{},
		}
		if err := e.upsertTaskLocked(forwarded); err != nil {
			e.toastLocked(fmt.Sprintf("回流「%s」的异常状态失败：%v", task.BotName, err), forwarded.ThreadID)
			return
		}
		e.enqueueOrDeliverTaskLocked(forwarded, requester)
		return
	}
	if !hasRequester && !e.store.BoardExists(rootID) {
		return
	}
	state, _ := e.store.LoadBoardState(rootID)
	coordinatorID := state.CoordinatorBotID
	if coordinatorID == "" && hasRequester {
		coordinatorID = strings.TrimSpace(*task.FromBotID)
		e.ensureBoardCoordinator(rootID, coordinatorID)
	}
	var target protocol.Bot
	hasTarget := false
	if hasRequester {
		if req, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID)); ok && (req.ID != task.BotID || ptrValue(task.FromThreadID) != task.ThreadID) {
			target = req
			hasTarget = true
		} else if coordinatorID != "" && coordinatorID != task.BotID {
			if coord, ok := e.findBotLocked(coordinatorID); ok {
				target = coord
				hasTarget = true
			}
		}
	}
	parentID := ""
	if task.ParentTaskID != nil {
		parentID = *task.ParentTaskID
	}
	targetBotID := ""
	targetName := ""
	if hasTarget {
		targetBotID = target.ID
		targetName = target.Name
	}
	_, _, _ = e.appendBoardEntryRawLocked(rootID, store.BoardEntry{
		Timestamp:    protocol.NewTimestamp(e.clock().UTC()),
		Kind:         store.BoardEntryKindSystem,
		TaskID:       task.ID,
		ParentTaskID: parentID,
		FromName:     boardSystemSenderName,
		TargetBotID:  targetBotID,
		TargetName:   targetName,
		Text:         notice,
		Depth:        task.RelayDepth,
		DedupKey:     fmt.Sprintf("task-%s:%s", statusTag, task.ID),
	})
	if !hasTarget {
		return
	}
	fromPtr := e.resolveUpstreamRequesterLocked(task, target.ID, coordinatorID)
	wakeThreadID := e.boardWakeThreadForBotLocked(rootID, target.ID, ptrValue(task.FromThreadID))
	_, _ = e.enqueueOrDeliverBoardWakeLocked(
		rootID,
		target,
		wakeThreadID,
		task.BotID,
		fromPtr,
		task.ID,
		"",
		task.RelayDepth+1,
		notice,
		"",
		false,
		"",
	)
}

// routeCompletedTaskLocked 协作任务完成后的单一板路由：
// - 非协作任务沿用原 forwardReplyIfNeededLocked；
// - 协作任务回复若显式 @ 了其他开启协作的 Bot，则直接交棒唤醒这些 Bot（不再重复回传前驱）；
// - 若未 @ 任何人，则默认回传给 FromBotID；
// - Coordinator 收到汇总后的最终 reply（FromBotID == nil）只给用户，不触发 @ 唤醒。
func (e *Engine) routeCompletedTaskLocked(task protocol.DispatchTask) {
	if project, ok := e.projectForTaskLocked(task); ok {
		if project.Status != protocol.ProjectStatusActive || task.Reply == nil || task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
			return
		}
		caller, callerOK := e.findBotLocked(task.BotID)
		requester, requesterOK := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
		if !callerOK || !requesterOK {
			return
		}
		turnID := task.TurnID
		if turnID == "" {
			turnID = newTurnID(e.clock().UTC())
		}
		_, _ = e.enqueueOrDeliverBoardWakeLocked(
			project.ID,
			requester,
			ptrValue(task.FromThreadID),
			caller.ID,
			nil,
			task.ID,
			turnID,
			task.RelayDepth+1,
			task.Reply.Text,
			fmt.Sprintf("wake:reply:%s:%s", task.ID, requester.ID),
			true,
			"",
		)
		return
	}
	if task.RootTaskID == nil || strings.TrimSpace(*task.RootTaskID) == "" {
		e.forwardReplyIfNeededLocked(task)
		return
	}
	if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" || task.Reply == nil {
		return
	}
	rootID := *task.RootTaskID
	caller, ok := e.findBotLocked(task.BotID)
	if !ok {
		return
	}
	state, _ := e.store.LoadBoardState(rootID)
	coordinatorID := state.CoordinatorBotID
	if coordinatorID == "" {
		coordinatorID = *task.FromBotID
		e.ensureBoardCoordinator(rootID, coordinatorID)
	}
	nextDepth := task.RelayDepth + 1
	mentions := parseBoardMentions(task.Reply.Text, caller, e.bots)
	if len(mentions) > 0 {
		for _, target := range mentions {
			var fromPtr *string
			countWake := true
			if target.ID == coordinatorID {
				// 显式交回协调者收口：按 kind="reply" 语义，不因深度卡住收口
				fromPtr = nil
				countWake = false
			} else {
				req := caller.ID
				fromPtr = &req
			}
			targetThreadID := e.boardWakeThreadForBotLocked(rootID, target.ID, "")
			_, broken := e.enqueueOrDeliverBoardWakeLocked(
				rootID,
				target,
				targetThreadID,
				caller.ID,
				fromPtr,
				task.ID,
				"",
				nextDepth,
				task.Reply.Text,
				"",
				countWake,
				"",
			)
			if broken {
				return
			}
		}
		return
	}
	// 未显式 @ 任何人：默认回传给前驱 FromBotID
	requester, ok := e.findBotLocked(*task.FromBotID)
	if !ok {
		return
	}
	fromPtr := e.resolveUpstreamRequesterLocked(task, requester.ID, coordinatorID)
	countWake := requester.ID != coordinatorID
	targetThreadID := e.boardWakeThreadForBotLocked(rootID, requester.ID, ptrValue(task.FromThreadID))
	_, _ = e.enqueueOrDeliverBoardWakeLocked(
		rootID,
		requester,
		targetThreadID,
		caller.ID,
		fromPtr,
		task.ID,
		"",
		nextDepth,
		task.Reply.Text,
		"",
		countWake,
		"",
	)
}

// enqueueOrDeliverBoardWakeLocked 在深度/次数保护下向目标话题投递或挂起协作唤醒。
func (e *Engine) enqueueOrDeliverBoardWakeLocked(
	boardKey string,
	target protocol.Bot,
	targetThreadID string,
	senderID string,
	fromBotID *string,
	parentTaskID string,
	turnID string,
	relayDepth int,
	prompt string,
	dedupKey string,
	countWake bool,
	taskIDOverride string,
) (delivered bool, circuitBroken bool) {
	if project, isProject := e.findProjectLocked(boardKey); isProject {
		return e.enqueueProjectBoardWakeLocked(project, target, targetThreadID, senderID, fromBotID, parentTaskID, turnID, relayDepth, prompt, dedupKey, countWake, taskIDOverride)
	}
	if countWake {
		state, err := e.store.LoadBoardState(boardKey)
		if err != nil {
			return false, false
		}
		if state.CircuitBroken {
			return false, true
		}
		if relayDepth > e.maxBoardRelayDepth {
			reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请协调者收口处理。", e.maxBoardRelayDepth, target.Name)
			_ = e.triggerBoardCircuitBreakLocked(boardKey, senderID, parentTaskID, "", relayDepth, reason)
			return false, true
		}
		exceeded := false
		alreadyBroken := false
		_, _, _ = e.store.UpdateBoardState(boardKey, func(st *store.BoardState) bool {
			if st.CircuitBroken {
				alreadyBroken = true
				return false
			}
			if st.WakeCount >= e.maxBoardWakes {
				exceeded = true
				return false
			}
			st.WakeCount++
			return true
		})
		if alreadyBroken {
			return false, true
		}
		if exceeded {
			reason := fmt.Sprintf("协作自动唤醒次数已达上限（%d），已停止继续唤醒「%s」，请协调者收口处理。", e.maxBoardWakes, target.Name)
			_ = e.triggerBoardCircuitBreakLocked(boardKey, senderID, parentTaskID, "", relayDepth, reason)
			return false, true
		}
	}
	if strings.TrimSpace(targetThreadID) == "" {
		targetThreadID = target.ID
	}
	if th, _, ok := e.findThreadLocked(targetThreadID); !ok || !th.IsOpen() || th.BotID != target.ID {
		targetThreadID = target.ID
	}
	if e.isThreadBusyLocked(targetThreadID) {
		reqID := ""
		if fromBotID != nil {
			reqID = strings.TrimSpace(*fromBotID)
		}
		e.markBoardPendingWakeLocked(boardKey, targetThreadID, reqID, "")
		return false, false
	}
	now := e.clock().UTC()
	task := e.newBoardWakeTask(boardKey, target, targetThreadID, senderID, fromBotID, parentTaskID, turnID, relayDepth, prompt, makeTaskID(now), now)
	if err := e.upsertTaskLocked(task); err != nil {
		e.toastLocked(fmt.Sprintf("投递协作消息给「%s」失败：%v", target.Name, err), targetThreadID)
		return false, false
	}
	e.enqueueOrDeliverTaskLocked(task, target)
	return true, false
}

func (e *Engine) enqueueProjectBoardWakeLocked(project protocol.Project, target protocol.Bot, targetThreadID, senderID string, fromBotID *string, parentTaskID, turnID string, relayDepth int, prompt, dedupKey string, countWake bool, taskIDOverride string) (delivered bool, circuitBroken bool) {
	if project.Status != protocol.ProjectStatusActive {
		return false, false
	}
	currentTarget, ok := e.findBotLocked(target.ID)
	if !ok || !isBotProjectMember(project, currentTarget) {
		return false, false
	}
	target = currentTarget
	resolvedThreadID := e.boardWakeThreadForBotLocked(project.ID, target.ID, targetThreadID)
	if resolvedThreadID == "" {
		return false, false
	}
	now := e.clock().UTC()
	if strings.TrimSpace(turnID) == "" && strings.TrimSpace(taskIDOverride) != "" {
		if entries, loadErr := e.store.LoadBoardEntries(project.ID); loadErr == nil {
			for _, entry := range entries {
				if entry.Kind == store.BoardEntryKindWake && entry.TaskID == taskIDOverride && entry.TurnID != "" {
					turnID = entry.TurnID
					break
				}
			}
		}
	}
	if strings.TrimSpace(turnID) == "" {
		turnID = newTurnID(now)
	}
	if strings.TrimSpace(dedupKey) == "" {
		dedupKey = fmt.Sprintf("wake:%s:%s:%s", project.ID, turnID, target.ID)
	}
	existing, found, err := e.store.FindBoardEntryByDedupKey(project.ID, dedupKey)
	if err != nil {
		return false, false
	}
	finishExisting := func(taskID string) bool {
		existingTask, exists := e.findTaskLockedByID(taskID)
		if !exists {
			return false
		}
		if protocol.IsPendingTaskStatus(existingTask.Status) {
			e.enqueueOrDeliverTaskLocked(existingTask, target)
		}
		return true
	}
	taskID := taskIDOverride
	if found {
		taskID = existing.TaskID
	}
	if taskID != "" && finishExisting(taskID) {
		return false, false
	}
	if !found && taskID == "" && countWake {
		if relayDepth > e.maxBoardRelayDepth {
			reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardRelayDepth, target.Name)
			_ = e.triggerBoardCircuitBreakLocked(project.ID, senderID, parentTaskID, turnID, relayDepth, reason)
			return false, true
		}
		state, stateErr := e.store.LoadBoardState(project.ID)
		if stateErr != nil || state.CircuitBrokenByTurn[turnID] {
			return false, stateErr == nil
		}
		if state.WakeCountByTurn[turnID] >= e.maxBoardWakes {
			reason := fmt.Sprintf("协作自动唤醒次数已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardWakes, target.Name)
			_ = e.triggerBoardCircuitBreakLocked(project.ID, senderID, parentTaskID, turnID, relayDepth, reason)
			return false, true
		}
		taskID = makeTaskID(now)
		fromID, fromName := senderID, e.botNameByID(senderID)
		if strings.TrimSpace(senderID) == "" {
			fromID, fromName = protocol.BoardUserActorID, boardSystemSenderName
		}
		res, inserted, appendErr := e.appendBoardEntryLocked(project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindWake, TurnID: turnID, TaskID: taskID, ParentTaskID: parentTaskID,
			FromBotID: fromID, FromName: fromName, TargetBotID: target.ID, TargetName: target.Name,
			TargetThreadID: resolvedThreadID, Text: truncateRunes(strings.TrimSpace(prompt), maxBoardEntryRunes),
			Depth: relayDepth, DedupKey: dedupKey,
		})
		if appendErr != nil {
			return false, false
		}
		if !inserted {
			taskID = res.TaskID
			if taskID == "" || finishExisting(taskID) {
				return false, false
			}
		}
	}
	if taskID == "" {
		taskID = makeTaskID(now)
	}
	if taskIDOverride == "" && e.isThreadBusyLocked(resolvedThreadID) {
		e.markBoardPendingWakeLocked(project.ID, resolvedThreadID, ptrValue(fromBotID), taskID)
		return false, false
	}
	task := e.newBoardWakeTask(project.ID, target, resolvedThreadID, senderID, fromBotID, parentTaskID, turnID, relayDepth, prompt, taskID, now)
	if err := e.upsertTaskLocked(task); err != nil {
		e.toastLocked(fmt.Sprintf("投递项目唤醒给「%s」失败：%v", target.Name, err), resolvedThreadID)
		return false, false
	}
	e.enqueueOrDeliverTaskLocked(task, target)
	return true, false
}

func (e *Engine) newBoardWakeTask(boardKey string, target protocol.Bot, targetThreadID, senderID string, fromBotID *string, parentTaskID, turnID string, relayDepth int, prompt, taskID string, now time.Time) protocol.DispatchTask {
	var parentPtr, senderPtr, fromThreadPtr *string
	if strings.TrimSpace(parentTaskID) != "" {
		parentPtr = nonEmptyStringPtr(parentTaskID)
	}
	senderPtr = nonEmptyStringPtr(senderID)
	if fromBotID != nil && strings.TrimSpace(*fromBotID) != "" {
		ft := targetThreadID
		if th, _, ok := e.findThreadLocked(targetThreadID); ok && th.BotID != *fromBotID {
			ft = *fromBotID
		}
		fromThreadPtr = &ft
	}
	summary := prompt
	task := protocol.DispatchTask{
		ID: taskID, BotID: target.ID, BotName: target.Name, Prompt: summary, DisplayPrompt: &summary,
		FromBotID: fromBotID, FromThreadID: fromThreadPtr, SenderBotID: senderPtr, ParentTaskID: parentPtr,
		ThreadID: targetThreadID, TurnID: turnID, RelayDepth: relayDepth, CreatedAt: protocol.NewTimestamp(now),
		Status: protocol.TaskStatusQueued, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if !isProjectBoardKey(boardKey) {
		rootCopy := boardKey
		task.RootTaskID = &rootCopy
	}
	return task
}

func (e *Engine) markBoardPendingWakeLocked(rootID, threadID, requesterBotID, taskID string) {
	req, taskID := strings.TrimSpace(requesterBotID), strings.TrimSpace(taskID)
	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		changed := !state.PendingWakeByThread[threadID]
		state.PendingWakeByThread[threadID] = true
		// 始终写入回传对象键：空字符串表示明确无上游（面向用户/无需回传），与旧数据缺字段区分
		if prev, exists := state.PendingWakeRequesterByThread[threadID]; !exists || prev != req {
			state.PendingWakeRequesterByThread[threadID] = req
			changed = true
		}
		if taskID != "" && state.PendingWakeTaskIDByThread[threadID] != taskID {
			state.PendingWakeTaskIDByThread[threadID] = taskID
			changed = true
		}
		return changed
	})
}

func (e *Engine) triggerBoardCircuitBreakLocked(boardKey, senderID, parentTaskID, turnID string, depth int, reason string) error {
	if project, isProject := e.findProjectLocked(boardKey); isProject {
		if project.Status != protocol.ProjectStatusActive {
			return nil
		}
		_, inserted, err := e.appendBoardEntryLocked(project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindSystem, TurnID: turnID, FromBotID: protocol.BoardUserActorID, FromName: boardSystemSenderName,
			TaskID: parentTaskID, ParentTaskID: parentTaskID, Text: reason, Depth: depth, DedupKey: protocol.BoardCircuitBreakDedupPrefix + turnID,
		})
		if err != nil {
			return err
		}
		lead, ok := e.findBotLocked(project.LeadBotID)
		if !inserted || !ok || !isBotProjectMember(project, lead) {
			return nil
		}
		leadThread := e.boardWakeThreadForBotLocked(project.ID, lead.ID, "")
		if leadThread == "" {
			return nil
		}
		now := e.clock().UTC()
		summary := reason
		task := protocol.DispatchTask{
			ID: makeTaskID(now), BotID: lead.ID, BotName: lead.Name, Prompt: summary, DisplayPrompt: &summary,
			SenderBotID: nonEmptyStringPtr(senderID), ParentTaskID: nonEmptyStringPtr(parentTaskID), ThreadID: leadThread,
			TurnID: turnID, RelayDepth: depth, CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if err := e.upsertTaskLocked(task); err != nil {
			return err
		}
		e.enqueueOrDeliverTaskLocked(task, lead)
		e.createProjectCircuitBreakSurfaceLocked(project, lead, leadThread, reason)
		return nil
	}
	triggered := false
	var coordinatorID string
	_, _, err := e.store.UpdateBoardState(boardKey, func(state *store.BoardState) bool {
		coordinatorID = state.CoordinatorBotID
		if state.CircuitBroken {
			return false
		}
		state.CircuitBroken = true
		for tid := range state.PendingWakeByThread {
			if e.threadOwnerBotIDLocked(tid) != coordinatorID {
				delete(state.PendingWakeByThread, tid)
				delete(state.PendingWakeRequesterByThread, tid)
				delete(state.PendingWakeTaskIDByThread, tid)
			}
		}
		triggered = true
		return true
	})
	if err != nil {
		return err
	}
	if !triggered {
		return nil
	}
	if _, _, err := e.appendBoardEntryRawLocked(boardKey, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindSystem,
		TaskID: parentTaskID, ParentTaskID: parentTaskID, FromName: boardSystemSenderName, Text: reason, Depth: depth,
		DedupKey: protocol.BoardCircuitBreakDedupPrefix + boardKey,
	}); err != nil {
		return err
	}
	coordinator, ok := e.findBotLocked(coordinatorID)
	if coordinatorID == "" || !ok {
		return nil
	}
	coordThreadID := e.boardWakeThreadForBotLocked(boardKey, coordinator.ID, "")
	_, _ = e.enqueueOrDeliverBoardWakeLocked(boardKey, coordinator, coordThreadID, senderID, nil, parentTaskID, "", depth, reason, "", false, "")
	return nil
}

// flushPendingBoardWakesLocked 在指定话题回到空闲时，优先拉起最早排队的任务，再拉取挂起协作板的未读增量。
func (e *Engine) flushPendingBoardWakesLocked(threadID string) {
	if strings.TrimSpace(threadID) == "" || e.hasRunningTaskOnThreadLocked(threadID) {
		return
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || !th.IsOpen() {
		return
	}
	botID := th.BotID
	bot, ok := e.findBotLocked(botID)
	if !ok {
		return
	}
	var oldestQueued *protocol.DispatchTask
	for i := range e.tasks {
		tk := e.tasks[i]
		if tk.ThreadID != threadID || tk.Status != protocol.TaskStatusQueued {
			continue
		}
		if oldestQueued == nil || e.taskLessForDequeueLocked(tk, *oldestQueued) {
			cp := tk
			oldestQueued = &cp
		}
	}
	if oldestQueued != nil {
		e.deliverTaskLocked(*oldestQueued, bot)
		return
	}
	pendingRoots, err := e.store.ListPendingBoardsForThread(threadID)
	if err != nil || len(pendingRoots) == 0 {
		return
	}
	for _, rootID := range pendingRoots {
		state, err := e.store.LoadBoardState(rootID)
		if err != nil {
			continue
		}
		// 项目看板协调者以当前项目负责人实时为准，避免历史 CoordinatorBotID 过期
		coordinatorID := e.boardCoordinatorBotIDLocked(rootID, state.CoordinatorBotID)
		pendingRequester := ""
		pendingRequesterRecorded := false
		pendingTaskID := ""
		_, _, _ = e.store.UpdateBoardState(rootID, func(st *store.BoardState) bool {
			changed := false
			if st.PendingWakeByThread[threadID] {
				delete(st.PendingWakeByThread, threadID)
				changed = true
			}
			if req, exists := st.PendingWakeRequesterByThread[threadID]; exists {
				pendingRequester = strings.TrimSpace(req)
				pendingRequesterRecorded = true
				delete(st.PendingWakeRequesterByThread, threadID)
				changed = true
			}
			if tid, exists := st.PendingWakeTaskIDByThread[threadID]; exists {
				pendingTaskID = strings.TrimSpace(tid)
				delete(st.PendingWakeTaskIDByThread, threadID)
				changed = true
			}
			return changed
		})
		if state.CircuitBroken && botID != coordinatorID {
			continue
		}
		entries, err := e.store.LoadBoardEntries(rootID)
		if err != nil || len(entries) == 0 {
			continue
		}
		// 项目看板挂起唤醒优先匹配原始 wake 条目独立恢复，不受冷启动快照推进 lastRead 影响
		var matchedWake *store.BoardEntry
		if isProjectBoardKey(rootID) && pendingTaskID != "" {
			for i := range entries {
				entry := entries[i]
				if entry.Kind == store.BoardEntryKindWake && entry.TaskID == pendingTaskID {
					cp := entry
					matchedWake = &cp
					break
				}
			}
		}
		lastRead := state.ReadSeqByThread[threadID]
		unread := make([]store.BoardEntry, 0)
		for _, entry := range entries {
			if entry.Seq <= lastRead {
				continue
			}
			if entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake {
				continue
			}
			if isProjectBoardKey(rootID) && !store.IsProjectBoardEntryVisible(entry) {
				continue
			}
			if entry.FromBotID == botID {
				continue
			}
			if isIrrelevantBoardDispatch(entry, botID, coordinatorID) {
				continue
			}
			unread = append(unread, entry)
		}
		if len(unread) == 0 && matchedWake == nil {
			continue
		}
		var latest store.BoardEntry
		if len(unread) > 0 {
			latest = unread[len(unread)-1]
		}
		var prompt string
		var parentTaskID string
		var turnID, dedupKey string
		relayDepth := 0
		if matchedWake != nil {
			prompt, parentTaskID = matchedWake.Text, matchedWake.ParentTaskID
			turnID, dedupKey, relayDepth = matchedWake.TurnID, matchedWake.DedupKey, matchedWake.Depth
		} else {
			parentTaskID = latest.TaskID
			turnID, dedupKey, relayDepth = latest.TurnID, "", latest.Depth+1
			if len(unread) == 1 {
				prompt = latest.Text
			} else {
				prompt = fmt.Sprintf(boardMergedWakePromptFmt, len(unread))
				parentTaskID = ""
			}
		}
		if isProjectBoardKey(rootID) && turnID != "" && state.CircuitBrokenByTurn[turnID] {
			continue
		}
		senderID := ""
		if matchedWake != nil {
			// 发送方沿用 wake 条目记录的原始 FromBotID，不被后来的 note 等 unread 覆盖
			senderID = strings.TrimSpace(matchedWake.FromBotID)
			if senderID == protocol.BoardUserActorID {
				senderID = ""
			}
		} else {
			senderID = latest.FromBotID
			if senderID == "" {
				senderID = coordinatorID
			}
		}
		var fromPtr *string
		if pendingRequesterRecorded {
			// 新登记挂起唤醒明确记录了回传对象：空值表示明确无上游（面向用户/无需回传）
			if pendingRequester != "" && pendingRequester != botID {
				r := pendingRequester
				fromPtr = &r
			}
		} else {
			// 旧数据缺字段回退：沿用原有按最新未读 / 协调者推断回传对象的规则
			reqID := ""
			if botID != coordinatorID {
				if latest.FromBotID != "" && latest.FromBotID != botID && latest.Kind != store.BoardEntryKindSubagent {
					reqID = latest.FromBotID
				} else if coordinatorID != "" {
					reqID = coordinatorID
				}
			}
			if reqID != "" && reqID != botID {
				r := reqID
				fromPtr = &r
			}
		}
		delivered, _ := e.enqueueOrDeliverBoardWakeLocked(
			rootID,
			bot,
			threadID,
			senderID,
			fromPtr,
			parentTaskID,
			turnID,
			relayDepth,
			prompt,
			dedupKey,
			false,
			pendingTaskID,
		)
		if delivered {
			return
		}
	}
}

func (e *Engine) formatBoardContextForTask(task protocol.DispatchTask, recipient protocol.Bot, threadID, boardKey string, threadOwners, threadProjects map[string]string, coldStart bool) (string, int) {
	if threadID == "" {
		threadID = recipient.ID
	}
	if strings.TrimSpace(boardKey) == "" {
		return "", 0
	}
	rootID := boardKey
	isProject := isProjectBoardKey(boardKey)
	entries, err := e.store.LoadBoardEntries(rootID)
	if err != nil {
		return "", 0
	}
	state, err := e.store.LoadBoardState(rootID)
	if err != nil {
		return "", 0
	}
	maxSeq := 0
	if len(entries) > 0 {
		maxSeq = entries[len(entries)-1].Seq
	}
	lastRead := state.ReadSeqByThread[threadID]
	projectLeadID := ""
	if isProject {
		if project, ok := e.loadStoredProject(rootID); ok {
			projectLeadID = project.LeadBotID
			// 项目话题冷启动投递时注入态势快照，热会话续聊只走增量 <board>
			if coldStart {
				if section := e.projectBoardSnapshotSection(project, recipient, task, entries, threadOwners, threadProjects); section != "" {
					return section, maxSeq
				}
			}
		}
	}
	coordinatorID := state.CoordinatorBotID
	if isProject && projectLeadID != "" {
		coordinatorID = projectLeadID
	}
	if len(entries) == 0 {
		return "", maxSeq
	}
	unread := make([]store.BoardEntry, 0, len(entries))
	for _, entry := range entries {
		if entry.Seq <= lastRead {
			continue
		}
		if entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake {
			continue
		}
		// 项目看板只承载协作总线事件，历史遗留 root 与面向用户 reply 一律屏蔽
		if isProject && !store.IsProjectBoardEntryVisible(entry) {
			continue
		}
		if entry.FromBotID == recipient.ID {
			continue
		}
		if isSelfPromptBoardEntry(entry, task) {
			continue
		}
		if isIrrelevantBoardDispatch(entry, recipient.ID, coordinatorID) {
			continue
		}
		unread = append(unread, entry)
	}
	// 用户通过引用历史消息切回已读过的协作板时，若无新增未读则回溯附带最近若干条记录帮助召回上下文
	if !isProject && len(unread) == 0 && task.FromBotID == nil && task.SenderBotID == nil && task.ParentTaskID != nil && strings.TrimSpace(*task.ParentTaskID) != "" {
		recall := make([]store.BoardEntry, 0, len(entries))
		for _, entry := range entries {
			if entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake {
				continue
			}
			if isSelfPromptBoardEntry(entry, task) {
				continue
			}
			if isIrrelevantBoardDispatch(entry, recipient.ID, coordinatorID) {
				continue
			}
			recall = append(recall, entry)
		}
		if len(recall) > maxQuotedBoardRecallEntries {
			recall = recall[len(recall)-maxQuotedBoardRecallEntries:]
		}
		unread = recall
	}
	var pendingNames []string
	if task.FromBotID == nil {
		pendingNames = e.pendingBoardDownstreamNames(rootID, task.ID, task.ThreadID, recipient.ID, threadOwners, threadProjects)
	}
	if len(unread) == 0 {
		if len(pendingNames) > 0 {
			boardAttrs := []envelope.Attr{
				envelope.AttrString("root", rootID),
				envelope.AttrString("path", e.store.BoardFilePath(rootID)),
				envelope.AttrString(boardAttrPending, strings.Join(pendingNames, ", ")),
			}
			return envelope.FormatElement(boardEnvelopeTag, boardAttrs, ""), maxSeq
		}
		return "", maxSeq
	}
	shown := unread
	if len(shown) > maxBoardEnvelopeEntries {
		shown = shown[len(shown)-maxBoardEnvelopeEntries:]
	}
	// 按单条上限截断，再从最新条目往前应用总字符预算，保证至少保留最新一条
	truncatedTexts := make([]string, len(shown))
	entryTruncated := make([]bool, len(shown))
	for i, entry := range shown {
		truncatedTexts[i], entryTruncated[i] = truncateRunesWithFlag(entry.Text, maxBoardEntryRunes)
	}
	keptStart := len(shown) - 1
	usedRunes := utf8.RuneCountInString(truncatedTexts[keptStart])
	for i := len(shown) - 2; i >= 0; i-- {
		cost := utf8.RuneCountInString(truncatedTexts[i])
		if usedRunes+cost > maxBoardEnvelopeRunes {
			break
		}
		usedRunes += cost
		keptStart = i
	}
	if keptStart > 0 {
		shown = shown[keptStart:]
		truncatedTexts = truncatedTexts[keptStart:]
		entryTruncated = entryTruncated[keptStart:]
	}
	omittedCount := len(unread) - len(shown)
	omittedEntries := unread[:omittedCount]
	anyTruncated := omittedCount > 0
	lines := make([]string, 0, len(shown)+1)
	if omittedCount > 0 {
		lines = append(lines, envelope.FormatElement(boardOmittedTag, []envelope.Attr{
			envelope.AttrString("count", strconv.Itoa(omittedCount)),
			envelope.AttrString(boardAttrFromSeq, strconv.Itoa(omittedEntries[0].Seq)),
			envelope.AttrString(boardAttrToSeq, strconv.Itoa(omittedEntries[len(omittedEntries)-1].Seq)),
		}, ""))
	}
	for i, entry := range shown {
		attrs := []envelope.Attr{
			envelope.AttrString("seq", strconv.Itoa(entry.Seq)),
			envelope.AttrString("kind", entry.Kind),
			envelope.AttrString("from", entry.FromName),
		}
		if entry.TargetName != "" {
			attrs = append(attrs, envelope.AttrString("to", entry.TargetName))
		}
		if entryTruncated[i] {
			anyTruncated = true
			attrs = append(attrs, envelope.AttrString(boardAttrTruncated, "true"))
		}
		body := escapeBoardClosingTags(truncatedTexts[i])
		lines = append(lines, envelope.FormatElement(boardEntryTag, attrs, body))
	}
	boardAttrs := []envelope.Attr{
		envelope.AttrString("root", rootID),
		envelope.AttrString("path", e.store.BoardFilePath(rootID)),
		envelope.AttrString(boardAttrFromSeq, strconv.Itoa(shown[0].Seq)),
	}
	if anyTruncated {
		boardAttrs = append(boardAttrs, envelope.AttrString(boardAttrTruncated, "true"))
	}
	if len(pendingNames) > 0 {
		boardAttrs = append(boardAttrs, envelope.AttrString(boardAttrPending, strings.Join(pendingNames, ", ")))
	}
	return envelope.FormatElement(boardEnvelopeTag, boardAttrs, strings.Join(lines, "\n")), maxSeq
}

// isIrrelevantBoardDispatch 判断一条板记录是否为发给其他 Bot 的无关派单（协调者视角保留全部派单以便全局统筹）。
func isIrrelevantBoardDispatch(entry store.BoardEntry, recipientID, coordinatorID string) bool {
	if entry.Kind != store.BoardEntryKindDispatch {
		return false
	}
	if entry.TargetBotID == "" || entry.TargetBotID == recipientID {
		return false
	}
	if coordinatorID != "" && recipientID == coordinatorID {
		return false
	}
	return true
}

// boardCoordinatorBotIDLocked 返回看板协调者 Bot ID：项目看板实时取当前项目负责人，非项目协作树沿用根协调者记录。
func (e *Engine) boardCoordinatorBotIDLocked(boardKey, fallback string) string {
	if isProjectBoardKey(boardKey) {
		if project, ok := e.findProjectLocked(boardKey); ok && project.LeadBotID != "" {
			return project.LeadBotID
		}
		if project, ok := e.loadStoredProject(boardKey); ok && project.LeadBotID != "" {
			return project.LeadBotID
		}
	}
	return fallback
}

func boardKeyForTaskSnapshot(task protocol.DispatchTask, threadProjects map[string]string) string {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = task.BotID
	}
	if pid := strings.TrimSpace(threadProjects[threadID]); pid != "" {
		return pid
	}
	return ptrValue(task.RootTaskID)
}

func (e *Engine) pendingBoardDownstreamNames(rootID, excludeTaskID, currentThreadID, selfBotID string, threadOwners, threadProjects map[string]string) []string {
	isProject := isProjectBoardKey(rootID)
	tasks := e.store.LoadTasks()
	var byID map[string]protocol.DispatchTask
	var currentChain map[string]struct{}
	if isProject {
		byID = make(map[string]protocol.DispatchTask, len(tasks))
		for _, tk := range tasks {
			byID[tk.ID] = tk
		}
		currentChain = boardTaskTreeChain(excludeTaskID, byID)
	}
	seen := make(map[string]struct{})
	names := make([]string, 0)
	addName := func(name string) {
		trimmed := strings.TrimSpace(name)
		if trimmed == "" {
			return
		}
		if _, dup := seen[trimmed]; dup {
			return
		}
		seen[trimmed] = struct{}{}
		names = append(names, trimmed)
	}
	for _, tk := range tasks {
		if tk.ID == excludeTaskID || tk.BotID == selfBotID {
			continue
		}
		taskKey := boardKeyForTaskSnapshot(tk, threadProjects)
		if threadProjects == nil {
			taskKey = e.boardKeyForTaskLocked(tk)
		}
		if taskKey != rootID {
			continue
		}
		if !protocol.IsPendingTaskStatus(tk.Status) {
			continue
		}
		// 项目看板只统计与当前任务同派单树的未完成任务，避免同项目无关并行任务误报为下游
		if isProject && !boardTaskTreeRelated(tk.ID, currentChain, byID) {
			continue
		}
		name := tk.BotName
		if strings.TrimSpace(name) == "" {
			name = e.botNameByID(tk.BotID)
		}
		addName(name)
	}
	if state, err := e.store.LoadBoardState(rootID); err == nil {
		for tid, pending := range state.PendingWakeByThread {
			owner := threadOwnerFromMap(tid, threadOwners)
			if !pending || owner == selfBotID {
				continue
			}
			if isProject && !e.projectPendingWakeRelatedLocked(rootID, state, tid, currentChain, byID) {
				continue
			}
			addName(e.botNameByID(owner))
		}
		for id, watch := range state.Subagents {
			if watch.Completed {
				continue
			}
			if isProject && !projectSubagentBelongsToTask(watch, excludeTaskID, currentThreadID, currentChain, byID) {
				continue
			}
			subID := watch.SubagentID
			if subID == "" {
				subID = id
			}
			addName(subagentBoardSenderPrefix + subID)
		}
	}
	sort.Strings(names)
	return names
}

// boardTaskTreeChain 返回任务及其全部祖先任务 ID 集合（沿 ParentTaskID 回溯，防环）。
func boardTaskTreeChain(taskID string, byID map[string]protocol.DispatchTask) map[string]struct{} {
	chain := make(map[string]struct{})
	cur := strings.TrimSpace(taskID)
	for cur != "" {
		if _, seen := chain[cur]; seen {
			break
		}
		chain[cur] = struct{}{}
		tk, ok := byID[cur]
		if !ok {
			break
		}
		cur = ptrValue(tk.ParentTaskID)
	}
	return chain
}

// boardTaskTreeRelated 判断候选任务是否与当前任务同属派单树（祖先链有交集）。
func boardTaskTreeRelated(taskID string, currentChain map[string]struct{}, byID map[string]protocol.DispatchTask) bool {
	if len(currentChain) == 0 {
		return false
	}
	for id := range boardTaskTreeChain(taskID, byID) {
		if _, ok := currentChain[id]; ok {
			return true
		}
	}
	return false
}

// projectPendingWakeRelatedLocked 判断项目看板上的挂起唤醒是否属于当前任务派单树。
func (e *Engine) projectPendingWakeRelatedLocked(rootID string, state store.BoardState, threadID string, currentChain map[string]struct{}, byID map[string]protocol.DispatchTask) bool {
	pendingTaskID := strings.TrimSpace(state.PendingWakeTaskIDByThread[threadID])
	if pendingTaskID != "" {
		if _, exists := byID[pendingTaskID]; exists && boardTaskTreeRelated(pendingTaskID, currentChain, byID) {
			return true
		}
		// 挂起唤醒任务可能尚未落盘，回查看板 wake 条目上的父任务关系
		if entries, err := e.store.LoadBoardEntries(rootID); err == nil {
			for i := len(entries) - 1; i >= 0; i-- {
				entry := entries[i]
				if entry.Kind != store.BoardEntryKindWake || entry.TaskID != pendingTaskID {
					continue
				}
				if entry.ParentTaskID != "" && boardTaskTreeRelated(entry.ParentTaskID, currentChain, byID) {
					return true
				}
				return false
			}
		}
	}
	// 兜底按线程归属：该线程上存在与当前任务同树的挂起任务
	for _, tk := range byID {
		if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) && boardTaskTreeRelated(tk.ID, currentChain, byID) {
			return true
		}
	}
	return false
}

// projectSubagentBelongsToTask 判断未完成子代理是否归属当前任务/当前话题/同派单树。
func projectSubagentBelongsToTask(watch store.SubagentWatch, taskID, currentThreadID string, currentChain map[string]struct{}, byID map[string]protocol.DispatchTask) bool {
	if taskID != "" && strings.TrimSpace(watch.ParentTaskID) == taskID {
		return true
	}
	if currentThreadID != "" && strings.TrimSpace(watch.ParentThreadID) == currentThreadID {
		return true
	}
	if parentTaskID := strings.TrimSpace(watch.ParentTaskID); parentTaskID != "" {
		if boardTaskTreeRelated(parentTaskID, currentChain, byID) {
			return true
		}
	}
	return false
}

// canSilentlyCompleteOnTurnEndLocked 判断协调者单聊任务在回合结束且未调用 reply 时是否允许静默收口：
// 仅当协作板上仍有未完成的下游成员，或本板已有待合并回流给自己的挂起唤醒时放行；全部收口后仍保留 reminder 兜底。
func (e *Engine) canSilentlyCompleteOnTurnEndLocked(task protocol.DispatchTask) bool {
	if task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != "" {
		return false
	}
	rootID := e.boardKeyForTaskLocked(task)
	if rootID == "" {
		return false
	}
	if len(e.pendingBoardDownstreamNames(rootID, task.ID, task.ThreadID, task.BotID, e.threadOwnerMapLocked(), nil)) > 0 {
		return true
	}
	threadID := task.ThreadID
	if threadID == "" {
		threadID = task.BotID
	}
	if state, err := e.store.LoadBoardState(rootID); err == nil && state.PendingWakeByThread[threadID] {
		return true
	}
	return false
}

func isSelfPromptBoardEntry(entry store.BoardEntry, task protocol.DispatchTask) bool {
	if entry.TaskID == task.ID {
		return true
	}
	if task.ParentTaskID != nil && *task.ParentTaskID != "" &&
		entry.TaskID == *task.ParentTaskID &&
		(entry.Kind == store.BoardEntryKindReply || entry.Kind == store.BoardEntryKindDispatch || entry.Kind == store.BoardEntryKindSubagent || entry.Kind == store.BoardEntryKindSystem) &&
		strings.TrimSpace(entry.Text) == strings.TrimSpace(task.Prompt) {
		return true
	}
	return false
}

func truncateRunes(text string, limit int) string {
	out, _ := truncateRunesWithFlag(text, limit)
	return out
}

func truncateRunesWithFlag(text string, limit int) (string, bool) {
	trimmed := strings.TrimSpace(text)
	if limit <= 0 || utf8.RuneCountInString(trimmed) <= limit {
		return trimmed, false
	}
	runes := []rune(trimmed)
	return string(runes[:limit]) + boardTruncateSuffix, true
}

func escapeBoardClosingTags(text string) string {
	out := text
	for _, tag := range []string{boardEntryTag, boardEnvelopeTag, "lulubot"} {
		out = strings.ReplaceAll(out, "</"+tag, "&lt;/"+tag)
	}
	return out
}

func (e *Engine) findTaskLockedByID(taskID string) (protocol.DispatchTask, bool) {
	for _, tk := range e.tasks {
		if tk.ID == taskID {
			return tk, true
		}
	}
	return protocol.DispatchTask{}, false
}

func isProjectBoardKey(boardKey string) bool {
	return store.IsProjectBoardKey(boardKey)
}

func nonEmptyStringPtr(v string) *string {
	trimmed := strings.TrimSpace(v)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

func (e *Engine) createProjectCircuitBreakSurfaceLocked(project protocol.Project, lead protocol.Bot, threadID, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	title := "项目协作已熔断"
	str, obj := protocol.A2UIString, protocol.A2UIObject
	components := []map[string]protocol.A2UIValue{
		{"id": str("root"), "component": str("Column"), "children": protocol.A2UIArray(str("msg"), str("btn"))},
		{"id": str("msg"), "component": str("Text"), "text": str(reason)},
		{"id": str("btn"), "component": str("Button"), "child": str("btn_text"), "variant": str("primary"),
			"action": obj(map[string]protocol.A2UIValue{"event": obj(map[string]protocol.A2UIValue{"name": str("takeover")})})},
		{"id": str("btn_text"), "component": str("Text"), "text": str("我来接管")},
	}
	generation := 0
	if th, _, ok := e.findThreadLocked(threadID); ok {
		generation = th.Generation
	}
	surface := protocol.BotSurface{
		ID: util.NewUUID(), BotID: lead.ID, ThreadID: threadID, Generation: generation,
		Mode: protocol.SurfaceModeBlocking, Status: protocol.SurfaceStatusActive, Title: &title, Components: components,
		Data: map[string]protocol.A2UIValue{"projectId": str(project.ID), "reason": str(reason)}, CreatedAt: now, UpdatedAt: now,
	}
	e.surfaceStoreMu.Lock()
	err := e.store.UpsertSurface(surface)
	e.surfaceStoreMu.Unlock()
	if err == nil {
		e.reloadSurfacesLocked(true)
	}
}

func (e *Engine) botNameByID(botID string) string {
	for _, b := range e.store.LoadBots() {
		if b.ID == botID {
			return b.Name
		}
	}
	return fmt.Sprintf("%s", botID)
}

func ptrValue(v *string) string {
	if v == nil {
		return ""
	}
	return strings.TrimSpace(*v)
}
