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
	defaultMaxBoardRelayDepth = 20
	// defaultMaxBoardWakes 协作板单棵任务树允许的最大自动唤醒总次数。
	defaultMaxBoardWakes = 20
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

// triggerBoardCircuitBreakLocked 事务化熔断入口（兼容直接调用与事务内调用）。
func (e *Engine) triggerBoardCircuitBreakLocked(boardKey, senderID, parentTaskID, turnID string, depth int, reason string) error {
	return e.withTx(func(s *txSession) error {
		return e.triggerBoardCircuitBreakTx(s, boardKey, senderID, parentTaskID, turnID, depth, reason)
	})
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
	if pending, err := e.store.ListPendingBoardDeliveries(threadID); err == nil && len(pending) > 0 {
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
	if err := e.commitOnLoop(func(s *txSession) error {
		return s.PutSurface(surface, nil)
	}); err == nil {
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
