package protocol

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strconv"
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
	// threadTerminalMaxKeyLen 话题终端名短键的最大长度（十六进制字符数）。
	threadTerminalMaxKeyLen = 32 - len(threadTerminalPrefix) - len(threadTerminalGenSep) - 1
)

// Thread 单个话题元数据（state/threads.json）。
type Thread struct {
	ID           string        `json:"id"`
	BotID        string        `json:"botId"`
	Title        string        `json:"title"`
	Kind         string        `json:"kind"`
	Status       string        `json:"status"`
	RunDir       string        `json:"runDir"`
	TargetDir    *string       `json:"targetDir,omitempty"`
	LaunchMode   string        `json:"launchMode"`
	AgentID      string        `json:"agentId"`
	Session      ThreadSession `json:"session"`
	Generation   int           `json:"generation"`
	Run          *ThreadRun    `json:"run,omitempty"`
	ScheduleID   *string       `json:"scheduleId,omitempty"`
	CreatedAt    Timestamp     `json:"createdAt"`
	UpdatedAt    Timestamp     `json:"updatedAt"`
	LastActiveAt Timestamp     `json:"lastActiveAt"`
}

// ThreadSession 话题外部引擎会话绑定。
type ThreadSession struct {
	Integration string `json:"integration"`
	ExternalID  string `json:"externalId"`
	State       string `json:"state"`
}

// UnmarshalJSON 容错解码 ThreadSession。
func (s *ThreadSession) UnmarshalJSON(data []byte) error {
	type alias ThreadSession
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.State == "" {
		if a.ExternalID != "" {
			a.State = ThreadSessionBound
		} else {
			a.State = ThreadSessionNone
		}
	}
	*s = ThreadSession(a)
	return nil
}

// ThreadRun 当前执行意图（先持久化再操作终端）。
type ThreadRun struct {
	Generation   int       `json:"generation"`
	TerminalName string    `json:"terminalName"`
	State        string    `json:"state"`
	StartedAt    Timestamp `json:"startedAt"`
}

// MarshalJSON 保证 Thread 的 Session 与 Run 字段按线协议编码。
func (t Thread) MarshalJSON() ([]byte, error) {
	type alias Thread
	a := alias(t)
	if a.Session.State == "" {
		a.Session.State = ThreadSessionNone
	}
	if a.Status == "" {
		a.Status = ThreadStatusOpen
	}
	if a.LaunchMode == "" {
		a.LaunchMode = ThreadLaunchModeHosted
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 Thread，缺失字段补默认值。
func (t *Thread) UnmarshalJSON(data []byte) error {
	type alias Thread
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Status == "" {
		a.Status = ThreadStatusOpen
	}
	if a.LaunchMode == "" {
		a.LaunchMode = ThreadLaunchModeHosted
	}
	if a.Session.State == "" {
		if a.Session.ExternalID != "" {
			a.Session.State = ThreadSessionBound
		} else {
			a.Session.State = ThreadSessionNone
		}
	}
	*t = Thread(a)
	return nil
}

// IsOpen 判断话题是否处于开放状态。
func (t Thread) IsOpen() bool {
	return t.Status != ThreadStatusClosed
}

// ThreadTerminalPrefix 返回话题终端名命名空间前缀。
func ThreadTerminalPrefix() string { return threadTerminalPrefix }

// ThreadTerminalKey 由话题 ID 派生终端名短键（取 SHA-256 前若干字节十六进制，保证短且稳定）。
func ThreadTerminalKey(threadID string) string {
	sum := sha256.Sum256([]byte(threadID))
	key := hex.EncodeToString(sum[:])
	if len(key) > 8 {
		key = key[:8]
	}
	return key
}

// ThreadTerminalName 生成满足 herdr 32 字符上限的话题终端名：th-<短键>-g<代次>。
func ThreadTerminalName(threadID string, generation int) string {
	return fmt.Sprintf("%s%s%s%d", threadTerminalPrefix, ThreadTerminalKey(threadID), threadTerminalGenSep, generation)
}

// ParseThreadTerminalName 解析 th-<短键>-g<代次> 形式的终端名，返回短键与代次。
func ParseThreadTerminalName(name string) (key string, generation int, ok bool) {
	if !strings.HasPrefix(name, threadTerminalPrefix) {
		return "", 0, false
	}
	rest := strings.TrimPrefix(name, threadTerminalPrefix)
	idx := strings.LastIndex(rest, threadTerminalGenSep)
	if idx <= 0 {
		return "", 0, false
	}
	key = rest[:idx]
	if len(key) > threadTerminalMaxKeyLen {
		return "", 0, false
	}
	gen, err := strconv.Atoi(rest[idx+len(threadTerminalGenSep):])
	if err != nil || gen < 0 {
		return "", 0, false
	}
	return key, gen, true
}

// FindThreadByTerminalName 根据持久化绑定表（全部 Thread）反查终端名对应的完整 (threadId, generation)。
// 优先精确匹配当前 Run，其次按短键反查（用于识别旧代次的迟到回调）。
func FindThreadByTerminalName(threads []Thread, name string) (thread Thread, generation int, ok bool) {
	for _, t := range threads {
		if t.Run != nil && t.Run.TerminalName == name {
			return t, t.Run.Generation, true
		}
	}
	key, gen, parsed := ParseThreadTerminalName(name)
	if !parsed {
		return Thread{}, 0, false
	}
	for _, t := range threads {
		if ThreadTerminalKey(t.ID) == key {
			return t, gen, true
		}
	}
	return Thread{}, 0, false
}
