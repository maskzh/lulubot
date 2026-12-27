package protocol

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"
)

// Thread 种类常量。
const (
	// ThreadKindDefault 每个 Bot 唯一的默认话题（沿用 botId 作为话题 ID）。
	ThreadKindDefault = "default"
	// ThreadKindUser 用户新建的话题。
	ThreadKindUser = "user"
	// ThreadKindDispatch Bot 协作派单新建的话题。
	ThreadKindDispatch = "dispatch"
	// ThreadKindSchedule 独立定时任务话题。
	ThreadKindSchedule = "schedule"
	// ScheduleThreadIDPrefix 独立定时任务话题的稳定 ID 前缀。
	ScheduleThreadIDPrefix = "thread-"
)

// Thread 状态常量。
const (
	// ThreadStatusOpen 话题开放可投递。
	ThreadStatusOpen = "open"
	// ThreadStatusClosed 话题已关闭（立即回收终端）。
	ThreadStatusClosed = "closed"
)

// Thread 启动模式常量。
const (
	// ThreadLaunchModeHosted 在托管运行目录中启动，目标目录以软链与授权目录挂载。
	ThreadLaunchModeHosted = "hosted"
	// ThreadLaunchModeDirect 在目标目录中直接启动，全部配置由参数注入。
	ThreadLaunchModeDirect = "direct"
)

// Thread 外部会话绑定状态常量。
const (
	// ThreadSessionNone 尚未绑定外部会话。
	ThreadSessionNone = "none"
	// ThreadSessionPending 等待引擎经 Hook 回写真实会话 ID。
	ThreadSessionPending = "pending"
	// ThreadSessionBound 已绑定外部会话 ID。
	ThreadSessionBound = "bound"
)

// Thread 执行意图状态常量。
const (
	// ThreadRunStarting 已持久化启动意图，终端正在启动。
	ThreadRunStarting = "starting"
	// ThreadRunRunning 终端已启动并可投递。
	ThreadRunRunning = "running"
	// ThreadRunStopping 已持久化停止意图，等待确认终端消失。
	ThreadRunStopping = "stopping"
)

// Thread 终端名相关常量。
const (
	// threadTerminalPrefix 话题终端名前缀，用于与子代理及旧命名区分。
	threadTerminalPrefix = "th-"
	// threadTerminalGenSep 话题终端名中代次段分隔符。
	threadTerminalGenSep = "-g"
)

// Thread 单个话题元数据（state/threads.json）。
type Thread struct {
	ID        string  `json:"id"`
	BotID     string  `json:"botId"`
	ProjectID *string `json:"projectId,omitempty"`
	Title     string  `json:"title"`
	// TitleAuto 表示标题由系统自动生成且尚未被用户手工重命名，可被更精炼的标题升级。
	TitleAuto  bool          `json:"titleAuto,omitempty"`
	Kind       string        `json:"kind"`
	Status     string        `json:"status"`
	RunDir     string        `json:"runDir"`
	TargetDir  *string       `json:"targetDir,omitempty"`
	LaunchMode string        `json:"launchMode"`
	AgentID    string        `json:"agentId"`
	Session    ThreadSession `json:"session"`
	Generation int           `json:"generation"`
	Run        *ThreadRun    `json:"run,omitempty"`
	ScheduleID *string       `json:"scheduleId,omitempty"`
	// DispatchedByBotID 派单话题的发起 Bot（Kind=dispatch 创建时写入，用于界面显示「派单方 → 成员」；其余种类为空）。
	DispatchedByBotID *string   `json:"dispatchedByBotId,omitempty"`
	CreatedAt         Timestamp `json:"createdAt"`
	UpdatedAt         Timestamp `json:"updatedAt"`
	LastActiveAt      Timestamp `json:"lastActiveAt"`
}

// ThreadSession 话题外部引擎会话绑定。
type ThreadSession struct {
	Integration string `json:"integration"`
	ExternalID  string `json:"externalId"`
	State       string `json:"state"`
}

// ThreadRun 当前执行意图（先持久化再操作终端）。
type ThreadRun struct {
	Generation   int       `json:"generation"`
	TerminalName string    `json:"terminalName"`
	State        string    `json:"state"`
	StartedAt    Timestamp `json:"startedAt"`
}

// Normalize 在加载时补齐话题与话题会话绑定的默认字段。
func (t *Thread) Normalize() {
	if t.Status == "" {
		t.Status = ThreadStatusOpen
	}
	if t.LaunchMode == "" {
		t.LaunchMode = ThreadLaunchModeHosted
	}
	if t.Session.State == "" {
		if strings.TrimSpace(t.Session.ExternalID) != "" {
			t.Session.State = ThreadSessionBound
		} else {
			t.Session.State = ThreadSessionNone
		}
	}
}

// IsOpen 判断话题是否处于开放状态。
func (t Thread) IsOpen() bool {
	return t.Status != ThreadStatusClosed
}

// IsDefault 判断是否为 Bot 唯一的默认话题（沿用 botId 作为话题 ID）。
func (t Thread) IsDefault() bool {
	return t.Kind == ThreadKindDefault || t.ID == t.BotID
}

// IsSystemBackground 判断是否为系统后台话题（定时任务或非项目单聊的 Bot 间派单）。
func (t Thread) IsSystemBackground() bool {
	return t.Kind == ThreadKindSchedule || (t.Kind == ThreadKindDispatch && (t.ProjectID == nil || *t.ProjectID == ""))
}

// ThreadTerminalPrefix 返回话题终端名命名空间前缀。
func ThreadTerminalPrefix() string { return threadTerminalPrefix }

// ThreadTerminalKey 由话题 ID 派生 16 位十六进制短键（取 SHA-256 前 8 字节），保证终端名唯一且总长不超过 32 字符。
func ThreadTerminalKey(threadID string) string {
	sum := sha256.Sum256([]byte(threadID))
	return hex.EncodeToString(sum[:8])
}

// ThreadTerminalName 生成满足 herdr 32 字符上限的话题终端名：th-<短键>-g<代次>。
func ThreadTerminalName(threadID string, generation int) string {
	return fmt.Sprintf("%s%s%s%d", threadTerminalPrefix, ThreadTerminalKey(threadID), threadTerminalGenSep, generation)
}

// FindThreadByTerminalName 根据持久化绑定表精确匹配当前 Run.TerminalName，返回话题与代次。
func FindThreadByTerminalName(threads []Thread, name string) (thread Thread, generation int, ok bool) {
	target := strings.TrimSpace(name)
	if target == "" {
		return Thread{}, 0, false
	}
	for _, t := range threads {
		if t.Run != nil && t.Run.TerminalName == target {
			return t, t.Run.Generation, true
		}
	}
	return Thread{}, 0, false
}
