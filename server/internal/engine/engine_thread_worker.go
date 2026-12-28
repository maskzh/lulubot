package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 发件箱与每会话 Worker 运行常量。
const (
	// deliveryIOTimeout 消息类单次 IO 硬截止时间。
	deliveryIOTimeout = 120 * time.Second
	// controlIOTimeout interrupt / keys 单次 IO 硬截止。
	controlIOTimeout = 15 * time.Second
	// controlPreemptTimeout 控制操作取消在途 attempt ctx 后的等待退让上限；超时隔离旧代。
	controlPreemptTimeout = 3 * time.Second
	// stopIOTimeout 单次 stop IO 硬截止。
	stopIOTimeout = 30 * time.Second
	// stopMaxAttempts Worker 内 stop 连续失败上限。
	stopMaxAttempts = 3
	// confirmQueryMaxRetries 终端查询失败时的独立限时重查上限。
	confirmQueryMaxRetries = 3
	// subagentAutoWakeLimit 子代理同一 launch_id 下连续自动唤醒上限（B2 启用）。
	subagentAutoWakeLimit = 20
	// deliveryRetention 终态发件箱行保留期。
	deliveryRetention = 7 * 24 * time.Hour
	// deliveryCleanupInterval 周期维护循环中清理终态发件箱行的最小间隔。
	deliveryCleanupInterval = 1 * time.Hour
	// defaultConfirmRetryDelay 启动对账终端查询失败时的默认重查间隔。
	defaultConfirmRetryDelay = 200 * time.Millisecond
	// defaultStopRetryBaseDelay stop 投递失败退避基准时长。
	defaultStopRetryBaseDelay = 100 * time.Millisecond
	// stopRetryMaxDelay stop 退避上限时长。
	stopRetryMaxDelay = 5 * time.Second
	// indeterminateDeliveryMessage 发后状态不明时呈现给用户的统一提示。
	indeterminateDeliveryMessage = "服务重启时这条消息可能已送达，也可能没有；请打开终端确认后重试"
	// deliveryLostMessage 对账后任务缺少有效投递基线时的失败提示。
	deliveryLostMessage = "投递状态丢失，请重试"
	// deliveryTimeoutIndeterminateMessage 消息类 IO 超时且无法确认送达时的结果不明提示。
	deliveryTimeoutIndeterminateMessage = "消息发送超时，结果不明；请打开终端确认后重试"
)

// 发件箱 kind / 状态 / 优先级常量。
const (
	deliveryKindDeliver   = "deliver"   // 首次任务投递。
	deliveryKindFollowup  = "followup"  // 运行中追问补充。
	deliveryKindReminder  = "reminder"  // 未回复提醒。
	deliveryKindSchedule  = "schedule"  // 定时任务触发。
	deliveryKindInterrupt = "interrupt" // 取消中断。
	deliveryKindStop      = "stop"      // 停机/关闭/回收。
	deliveryKindKeys      = "keys"      // 权限确认/提问作答。

	deliveryStatePending       = "pending"       // 待执行。
	deliveryStateSending       = "sending"       // 执行中。
	deliveryStateDone          = "done"          // 完成。
	deliveryStateFailed        = "failed"        // 明确失败。
	deliveryStateIndeterminate = "indeterminate" // 结果不明。
	deliveryStateSuperseded    = "superseded"    // 已作废。

	deliveryPriorityNormal  = 0 // 消息类与 stop(ifIdle)。
	deliveryPriorityControl = 1 // interrupt / keys。
	deliveryPriorityForce   = 2 // stop(force)。
)

// threadWorkerState 每会话唯一串行 Worker 句柄。
type threadWorkerState struct {
	id       int64
	threadID string
}

// deliveryAttemptState 当前在途 attempt 与取消句柄（仅 runLoop 读写）。
type deliveryAttemptState struct {
	workerID   int64
	deliveryID string
	attempt    int
	generation int
	cancel     context.CancelFunc
}

// threadStopWaiter 等待某代次 Run 停机结果的信号通道。
type threadStopWaiter struct {
	generation int
	ch         chan error
}

// workerEnsureCache Worker 内缓存本轮已完成 EnsureSession 的结果，供紧随其后的投递复用。
type workerEnsureCache struct {
	deliveryID string
	thread     protocol.Thread
	bot        protocol.Bot
	agent      protocol.ExternalAgent
	result     ensureSessionResult
}

// deliveryPayload 入队时一次性构造的不可变载荷。
type deliveryPayload struct {
	TaskID                  string                 `json:"task_id,omitempty"`
	ThreadID                string                 `json:"thread_id,omitempty"`
	FollowUpID              string                 `json:"followup_id,omitempty"`
	FollowUp                *protocol.TaskFollowUp `json:"followup,omitempty"`
	Message                 string                 `json:"message,omitempty"`
	ColdStartMessage        string                 `json:"cold_start_message,omitempty"`
	ColdStartHistoryMessage string                 `json:"cold_start_history_message,omitempty"`
	SendToken               string                 `json:"send_token,omitempty"`
	RetryEpoch              int                    `json:"retry_epoch,omitempty"`
	BotID                   string                 `json:"bot_id,omitempty"`
	BotName                 string                 `json:"bot_name,omitempty"`
	BoardKey                string                 `json:"board_key,omitempty"`
	IsProjectBoard          bool                   `json:"is_project_board,omitempty"`
	BoardMaxSeq             int                    `json:"board_max_seq,omitempty"`
	BoardLedgerBoard        string                 `json:"board_ledger_board,omitempty"`
	BoardLedgerSeqs         []int                  `json:"board_ledger_seqs,omitempty"`
	ScheduleID              string                 `json:"schedule_id,omitempty"`
	BatchID                 string                 `json:"batch_id,omitempty"`
	PauseVersion            int64                  `json:"pause_version,omitempty"`
	ScheduleManual          bool                   `json:"schedule_manual,omitempty"`
	AutoDisabledEnd         bool                   `json:"auto_disabled_end,omitempty"`
	Generation              int                    `json:"generation,omitempty"`
	TerminalName            string                 `json:"terminal_name,omitempty"`
	CWD                     string                 `json:"cwd,omitempty"`
	Mode                    string                 `json:"mode,omitempty"`
	Reason                  string                 `json:"reason,omitempty"`
	Keys                    []string               `json:"keys,omitempty"`
	Answer                  string                 `json:"answer,omitempty"`
	BlockedPrint            string                 `json:"blocked_fingerprint,omitempty"`
	StatusSinceMs           int64                  `json:"status_since_ms,omitempty"`
	PreviousAwait           *int                   `json:"previous_await,omitempty"`
	ReconcileOnly           bool                   `json:"reconcile_only,omitempty"`
	NextRetryMs             int64                  `json:"next_retry_ms,omitempty"`
}

// deliveryJob 交给 Worker 的只读任务单元。
type deliveryJob struct {
	Delivery store.Delivery
	Payload  deliveryPayload
	WorkerID int64
	ctx      context.Context
	timeout  time.Duration
}

// deliveryOutcome Worker 一次 IO 的结果。
type deliveryOutcome struct {
	State        string
	Result       string
	Baseline     *int
	TerminalName string
	Generation   int
}

// claimDecision Worker 复验后的处理决策。
type claimDecision int

const (
	claimRun claimDecision = iota
	claimSupersede
	claimWait
	claimDone
)

// claimResult 一次 claim 的结果。
type claimResult struct {
	job        *deliveryJob
	needEnsure bool
	exit       bool
}

func marshalDeliveryPayload(p deliveryPayload) string {
	raw, _ := json.Marshal(p)
	return string(raw)
}

func unmarshalDeliveryPayload(raw string) deliveryPayload {
	var p deliveryPayload
	_ = json.Unmarshal([]byte(raw), &p)
	return p
}

func newDeliveryID() string { return "dlv-" + util.NewUUID() }

func newDeliveryToken() string { return "send-" + util.NewUUID() }

// deliveryKindTimeout 返回各 kind 单次 IO 硬截止时间。
func deliveryKindTimeout(kind string, p deliveryPayload) time.Duration {
	switch kind {
	case deliveryKindStop:
		return stopIOTimeout
	case deliveryKindInterrupt, deliveryKindKeys:
		return controlIOTimeout
	default:
		return deliveryIOTimeout
	}
}

// runThreadWorker 每会话唯一串行 Worker 主循环：只消费不可变载荷并按 (id, attempt) 回报。
func (e *Engine) runThreadWorker(w *threadWorkerState) {
	var ensured *workerEnsureCache
	for {
		if e.ctx.Err() != nil {
			return
		}
		res := e.claimAndMarkSending(w)
		if res.exit {
			return
		}
		if res.needEnsure {
			thread, bot, agent, ensureRes, err := e.ensureSessionForJob(res.job)
			if err != nil {
				if errors.Is(err, errDeliveryInvalid) || errors.Is(err, context.Canceled) {
					continue
				}
				e.failPendingDelivery(res.job, err)
				continue
			}
			ensured = &workerEnsureCache{deliveryID: res.job.Delivery.ID, thread: thread, bot: bot, agent: agent, result: ensureRes}
			continue
		}
		job := res.job
		if job == nil {
			continue
		}
		cached := ensured
		if cached != nil && cached.deliveryID != job.Delivery.ID {
			cached = nil
		}
		ensured = nil
		outcome := e.executeDeliveryJob(job, cached)
		e.finishDeliveryJob(job, outcome)
	}
}

// workerStartTerminal 由 Worker 侧发起终端启动 IO。
func (e *Engine) workerStartTerminal(ctx context.Context, termName, cwd string, wrapped []string, trustPrompt *adapter.StartupTrustPrompt, buildID string) error {
	return e.runtime.StartTerminal(ctx, termName, cwd, wrapped, trustPrompt, buildID)
}

// workerStopTerminal 由 Worker 侧发起终端停止 IO。
func (e *Engine) workerStopTerminal(ctx context.Context, termName string) error {
	return e.runtime.StopTerminal(ctx, termName)
}

func (e *Engine) executeDeliveryJob(job *deliveryJob, cached *workerEnsureCache) deliveryOutcome {
	ctx := job.ctx
	if ctx == nil {
		ctx = e.ctx
	}
	kind := job.Delivery.Kind
	p := job.Payload
	ctxErrOutcome := func(err error) deliveryOutcome {
		if errors.Is(err, context.DeadlineExceeded) {
			return deliveryOutcome{State: deliveryStateFailed, Result: "终端操作超时，请重试"}
		}
		return deliveryOutcome{State: ""}
	}
	if ctx.Err() != nil {
		if isMessageDeliveryKind(kind) && errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return e.confirmTimedOutMessageOutcome(job, "")
		}
		return ctxErrOutcome(ctx.Err())
	}
	switch kind {
	case deliveryKindDeliver, deliveryKindFollowup, deliveryKindReminder, deliveryKindSchedule:
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return deliveryOutcome{State: deliveryStateFailed, Result: "herdr 运行时不可用"}
		}
		validate := func() error { return e.validateAttemptBeforeIO(job) }
		var (
			thread    protocol.Thread
			bot       protocol.Bot
			agent     protocol.ExternalAgent
			ensureRes ensureSessionResult
			err       error
		)
		if cached != nil {
			thread, bot, agent, ensureRes = cached.thread, cached.bot, cached.agent, cached.result
		} else {
			thread, bot, agent, ensureRes, err = e.ensureThreadSessionForWorker(ctx, job.Delivery.ThreadID, validate)
		}
		if err != nil {
			if errors.Is(err, errDeliveryInvalid) {
				e.supersedeSendingDelivery(job, "发送前复验失效")
				return deliveryOutcome{State: ""}
			}
			if ctx.Err() != nil {
				if errors.Is(ctx.Err(), context.DeadlineExceeded) {
					return e.confirmTimedOutMessageOutcome(job, "")
				}
				return ctxErrOutcome(ctx.Err())
			}
			if errors.Is(err, context.DeadlineExceeded) {
				return e.confirmTimedOutMessageOutcome(job, "")
			}
			return deliveryOutcome{State: deliveryStateFailed, Result: err.Error()}
		}
		if err := validate(); err != nil {
			if errors.Is(err, errDeliveryInvalid) {
				e.supersedeSendingDelivery(job, "发送前复验失效")
				return deliveryOutcome{State: ""}
			}
		}
		if thread.Run == nil || thread.Run.TerminalName == "" {
			return deliveryOutcome{State: deliveryStateFailed, Result: fmt.Sprintf("会话 %s 未启动终端", job.Delivery.ThreadID)}
		}
		termName := thread.Run.TerminalName
		cwd := adapter.ThreadCWD(thread, agent.Integration)
		msg := p.Message
		if ensureRes.DidStart {
			if strings.TrimSpace(p.ColdStartMessage) != "" {
				msg = p.ColdStartMessage
			}
			if ensureRes.ColdStart && strings.TrimSpace(p.ColdStartHistoryMessage) != "" {
				msg = p.ColdStartHistoryMessage
			}
		}
		var preState string
		wantSendNow := kind == deliveryKindFollowup && p.FollowUp != nil && p.FollowUp.SendNow
		if wantSendNow {
			preState = e.runtime.QueryTerminalStatus(ctx, termName).State
		}
		dispatch := func() (*int, *rt.SendReceipt, error) {
			if ensureRes.DidStart {
				turn, err := e.runtime.DispatchInitialTask(ctx, termName, msg, cwd, bot.Name)
				return turn, nil, err
			}
			receipt, err := e.runtime.Dispatch(ctx, termName, cwd, bot.Name, msg)
			if err != nil {
				return nil, nil, err
			}
			return receipt.Turn, &receipt, nil
		}
		turn, receipt, err := dispatch()
		if err != nil && rt.IsFinishedError(err) {
			if reThread, reBot, reAgent, reRes, reErr := e.ensureThreadSessionForWorker(ctx, job.Delivery.ThreadID, validate); reErr == nil {
				thread, bot, agent, ensureRes = reThread, reBot, reAgent, reRes
				if thread.Run != nil && thread.Run.TerminalName != "" {
					termName = thread.Run.TerminalName
					cwd = adapter.ThreadCWD(thread, agent.Integration)
					turn, receipt, err = dispatch()
				}
			}
		}
		if err != nil {
			if ctx.Err() != nil {
				if errors.Is(ctx.Err(), context.DeadlineExceeded) {
					return e.confirmTimedOutMessageOutcome(job, termName)
				}
				return ctxErrOutcome(ctx.Err())
			}
			if errors.Is(err, context.DeadlineExceeded) {
				return e.confirmTimedOutMessageOutcome(job, termName)
			}
			return deliveryOutcome{State: deliveryStateFailed, Result: err.Error()}
		}
		baseline := turn
		if baseline == nil && receipt != nil {
			baseline = receipt.Turn
		}
		if baseline == nil {
			if st := e.runtime.QueryTerminalStatus(ctx, termName); st.Turn != nil {
				baseline = st.Turn
			}
		}
		if wantSendNow {
			wasWorking := preState == protocol.BotStateWorking
			if receipt != nil && receipt.Status != "" {
				wasWorking = receipt.Status == protocol.BotStateWorking
			}
			if wasWorking {
				e.runtime.SendNow(ctx, termName, cwd, agent.Integration)
			}
		}
		if ctx.Err() != nil && baseline == nil {
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return e.confirmTimedOutMessageOutcome(job, termName)
			}
			return ctxErrOutcome(ctx.Err())
		}
		return deliveryOutcome{State: deliveryStateDone, Baseline: baseline, TerminalName: termName, Generation: thread.Run.Generation}
	case deliveryKindInterrupt:
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return deliveryOutcome{State: deliveryStateFailed, Result: "herdr 运行时不可用"}
		}
		if err := e.validateAttemptBeforeIO(job); errors.Is(err, errDeliveryInvalid) {
			e.supersedeSendingDelivery(job, "发送前复验失效")
			return deliveryOutcome{State: ""}
		}
		if err := e.runtime.InterruptTerminal(ctx, p.TerminalName, 3); err != nil {
			return deliveryOutcome{State: deliveryStateFailed, Result: err.Error()}
		}
		return deliveryOutcome{State: deliveryStateDone, TerminalName: p.TerminalName}
	case deliveryKindStop:
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return deliveryOutcome{State: deliveryStateFailed, Result: "herdr 运行时不可用"}
		}
		if err := e.validateAttemptBeforeIO(job); errors.Is(err, errDeliveryInvalid) {
			e.supersedeSendingDelivery(job, "发送前复验失效")
			return deliveryOutcome{State: ""}
		}
		if err := e.runtime.StopTerminal(ctx, p.TerminalName); err != nil {
			return deliveryOutcome{State: deliveryStateFailed, Result: err.Error()}
		}
		return deliveryOutcome{State: deliveryStateDone}
	case deliveryKindKeys:
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return deliveryOutcome{State: deliveryStateFailed, Result: "herdr 运行时不可用"}
		}
		if err := e.validateAttemptBeforeIO(job); errors.Is(err, errDeliveryInvalid) {
			e.supersedeSendingDelivery(job, "补键前指纹复验失效")
			return deliveryOutcome{State: ""}
		}
		var err error
		switch p.Mode {
		case "permission":
			err = e.runtime.PressKeys(ctx, p.TerminalName, p.CWD, p.Keys)
		default:
			err = e.runtime.Answer(ctx, p.TerminalName, p.CWD, p.Answer)
		}
		if err != nil {
			return deliveryOutcome{State: deliveryStateFailed, Result: err.Error()}
		}
		return deliveryOutcome{State: deliveryStateDone, TerminalName: p.TerminalName}
	}
	return deliveryOutcome{State: deliveryStateFailed, Result: "未知投递类型"}
}
