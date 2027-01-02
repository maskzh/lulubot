package store

import (
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	HomeEnvName                      = "LULUBOT_HOME"     // HomeEnvName 自定义数据根目录的环境变量名。
	DefaultRootFolderName            = ".lulubot"         // DefaultRootFolderName 默认数据目录名（位于用户主目录下）。
	RetiredInboxSkillName            = "lulubot-inbox"    // RetiredInboxSkillName 已停用的旧内置收件箱技能目录名（启动时自动清理）。
	BotsSharedDirName                = "shared"           // BotsSharedDirName Bot 间共享协作子目录名。
	ConfigDirName                    = "config"           // ConfigDirName 低频配置子目录名（server.json / agents.json / mcps.json / secrets.json）。
	ThreadsDirName                   = "threads"          // ThreadsDirName 非主会话托管运行目录在数据根目录下的子目录名。
	MaxPersistedTasksPerConversation = 200                // MaxPersistedTasksPerConversation 每个会话保留的最近终态任务条数上限。
	MaxPersistedSurfaces             = 200                // MaxPersistedSurfaces 已结束卡片保留上限（活跃卡片始终保留）。
	HistoryFileName                  = "history.jsonl"    // HistoryFileName 被淘汰任务归档文件名。
	BoardEntriesFileName             = "board.jsonl"      // BoardEntriesFileName 看板 append-only 消息日志文件名。
	BoardStateFileName               = "board-state.json" // BoardStateFileName 看板状态缓存/元数据文件名（项目看板派生字段可由日志完整重建）。
	BoardEntryKindRoot               = "root"             // BoardEntryKindRoot 根任务原始请求条目类型。
	BoardEntryKindDispatch           = "dispatch"         // BoardEntryKindDispatch Bot 间派单消息条目类型。
	BoardEntryKindReply              = "reply"            // BoardEntryKindReply Bot 任务回复或补充回复条目类型。
	BoardEntryKindNote               = "note"             // BoardEntryKindNote 普通说明或拒绝记录条目类型。
	BoardEntryKindCard               = "card"             // BoardEntryKindCard 历史卡片条目类型（只读兼容：重放时忽略投影，新写入拒绝）。
	BoardEntryKindFeedback           = "feedback"         // BoardEntryKindFeedback 用户通过引用历史消息追加的反馈条目类型。
	BoardEntryKindSubagent           = "subagent"         // BoardEntryKindSubagent 异步子代理汇报（完成/阻塞/退出）条目类型。
	BoardEntryKindRead               = "read"             // BoardEntryKindRead 历史已读水位条目类型（仅历史兼容，不再写入）。
	BoardEntryKindWake               = "wake"             // BoardEntryKindWake 自动唤醒扣次条目类型。
	BoardEntryKindSystem             = "system"           // BoardEntryKindSystem 引擎写入的系统状态/熔断条目类型。
	subagentDeliverableDirName       = "subagents"        // subagentDeliverableDirName 异步子代理交付文件所在子目录名（位于看板目录下）。
	subagentDeliverableFilePrefix    = "subagent-"        // subagentDeliverableFilePrefix 异步子代理可选交付文件名前缀。
	subagentDeliverableFileSuffix    = ".md"              // subagentDeliverableFileSuffix 异步子代理可选交付文件名后缀。
)

var ErrInvalidBoardRootTaskID = errors.New("非法的协作板根任务 ID")

type legacyCardRecord struct {
	Title string `json:"title"`
}

type BoardEntry struct {
	Seq            int                `json:"seq"`
	Timestamp      protocol.Timestamp `json:"ts"`
	Kind           string             `json:"kind"`
	TurnID         string             `json:"turnId,omitempty"`
	TaskID         string             `json:"taskId"`
	ParentTaskID   string             `json:"parentTaskId,omitempty"`
	FromBotID      string             `json:"fromBotId,omitempty"`
	FromName       string             `json:"fromName"`
	FromThreadID   string             `json:"fromThreadId,omitempty"`
	TargetBotID    string             `json:"targetBotId,omitempty"`
	TargetName     string             `json:"targetName,omitempty"`
	TargetThreadID string             `json:"targetThreadId,omitempty"`
	Mentions       []string           `json:"mentions,omitempty"`
	Text           string             `json:"text"`
	Card           *legacyCardRecord  `json:"card,omitempty"`
	Depth          int                `json:"depth,omitempty"`
	ReadSeq        int                `json:"readSeq,omitempty"`
	DedupKey       string             `json:"dedupKey,omitempty"`
}

// TaskNode 任务血缘/子树查询的精简列视图（不解码 JSON body）。
type TaskNode struct {
	ID             string
	ParentID       string
	BotID          string
	ConversationID string
	Status         string
	SenderBotID    string
}

// BoardDeliveryTarget 未完成看板投递行对应事件的 task_id / parent_task_id。
type BoardDeliveryTarget struct {
	TaskID       string
	ParentTaskID string
}

type SubagentWatch struct {
	SubagentID              string               `json:"subagentId"`
	OwnerBotID              string               `json:"ownerBotId"`
	ParentThreadID          string               `json:"parentThreadId,omitempty"`
	AgentID                 string               `json:"agentId"`
	CWD                     string               `json:"cwd"`
	ParentTaskID            string               `json:"parentTaskId,omitempty"`
	TurnID                  string               `json:"turnId,omitempty"`
	AwaitTurnAfter          int                  `json:"awaitTurnAfter"`
	LastReportedTurn        int                  `json:"lastReportedTurn,omitempty"`
	LastBlockedNotified     bool                 `json:"lastBlockedNotified,omitempty"`
	Completed               bool                 `json:"completed,omitempty"`
	DeliverablePath         string               `json:"deliverablePath,omitempty"`
	LastReportedFileModNano int64                `json:"lastReportedFileModNano,omitempty"`
	Starting                bool                 `json:"starting,omitempty"`
	StartedAt               *protocol.Timestamp  `json:"startedAt,omitempty"`
	LaunchID                string               `json:"launchId,omitempty"`
	Stopping                bool                 `json:"stopping,omitempty"`
	SendSeq                 int                  `json:"sendSeq,omitempty"`
	PendingSend             *SubagentPendingSend `json:"pendingSend,omitempty"`
	AutoWakeCount           int                  `json:"autoWakeCount,omitempty"`
	WakeLimitWarned         bool                 `json:"wakeLimitWarned,omitempty"`
}

// SubagentPendingSend 记录复用同一子代理发送指令前的未决登记，用于崩溃后按 (launch_id, send_seq) 恢复。
type SubagentPendingSend struct {
	Seq                  int    `json:"seq"`
	TurnBefore           int    `json:"turnBefore,omitempty"`
	Token                string `json:"token,omitempty"`
	PrevAwaitTurnAfter   int    `json:"prevAwaitTurnAfter,omitempty"`
	PrevLastReportedTurn int    `json:"prevLastReportedTurn,omitempty"`
	PrevParentTaskID     string `json:"prevParentTaskId,omitempty"`
	PrevParentThreadID   string `json:"prevParentThreadId,omitempty"`
	PrevTurnID           string `json:"prevTurnId,omitempty"`
	ParentTaskID         string `json:"parentTaskId,omitempty"`
	ParentThreadID       string `json:"parentThreadId,omitempty"`
	TurnID               string `json:"turnId,omitempty"`
	Unknown              bool   `json:"unknown,omitempty"`
}

type WatchedSubagentRef struct {
	RootTaskID string
	Watch      SubagentWatch
}

type BoardState struct {
	RootTaskID          string                   `json:"rootTaskId"`
	CoordinatorBotID    string                   `json:"coordinatorBotId,omitempty"`
	LastSeq             int                      `json:"lastSeq"`
	WakeCount           int                      `json:"wakeCount"`
	CircuitBroken       bool                     `json:"circuitBroken,omitempty"`
	WakeCountByTurn     map[string]int           `json:"wakeCountByTurn,omitempty"`
	DispatchCountByTurn map[string]int           `json:"dispatchCountByTurn,omitempty"`
	CircuitBrokenByTurn map[string]bool          `json:"circuitBrokenByTurn,omitempty"`
	ReadSeqByThread     map[string]int           `json:"readSeqByThread"`
	Subagents           map[string]SubagentWatch `json:"subagents,omitempty"`
}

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

const (
	ProjectsDirName             = "projects"        // ProjectsDirName 项目数据子目录名。
	ProjectInstructionsFileName = "instructions.md" // 项目自定义协作指令文件名。
	ProjectFilesDirName         = "files"           // ProjectFilesDirName 项目共享产物目录名（严禁写入状态或进度文件）。
)

func ValidateProjectID(projectID string) error { return ValidateBoardRootTaskID(projectID) }
func ResolveHomeDir() string {
	if env := strings.TrimSpace(os.Getenv(HomeEnvName)); env != "" {
		return env
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		home = os.Getenv("HOME")
	}
	return filepath.Join(home, DefaultRootFolderName)
}

var boardNamePattern = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

func isSafeBoardName(name string) bool { return boardNamePattern.MatchString(name) }
func ValidateBoardRootTaskID(rootTaskID string) error {
	if rootTaskID == "" || rootTaskID == "." || rootTaskID == ".." {
		return ErrInvalidBoardRootTaskID
	}
	if !isSafeBoardName(rootTaskID) {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, rootTaskID)
	}
	return nil
}

type Store interface {
	RootDir() string
	RunDir() string
	LogsDir() string
	UploadsDir() string
	AvatarsDir() string
	ThreadsDir() string
	ProjectsDir() string
	Bootstrap() error
	ResetUploads() error
	LoadBots() []protocol.Bot
	UpsertBot(bot protocol.Bot) error
	EnsureLead() (bool, error)
	SetLead(botID string) error
	LoadThreads() []protocol.Thread
	LoadThreadsChecked() ([]protocol.Thread, error)
	UpsertThread(thread protocol.Thread) error
	LoadProjects() ([]protocol.Project, error)
	UpsertProject(project protocol.Project) error
	ProjectDir(projectID string) string
	ProjectInstructionsPath(projectID string) string
	ProjectFilesDir(projectID string) string
	ProjectBoardPath(projectID string) string
	EnsureProjectDirs(project protocol.Project) error
	LoadAgents() []protocol.ExternalAgent
	SaveAgents(agents []protocol.ExternalAgent) error
	LoadTasks() []protocol.DispatchTask
	FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool)
	UpsertTask(task protocol.DispatchTask) error
	LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage
	LoadSearchableMessages() []SearchableMessage
	CommitTasks(fn func(tx TaskTx) error) (TaskCommitResult, error)
	TaskRetryEpoch(taskID string) (int, error)
	LoadTasksWithSeq() ([]TaskRecord, uint64, error)
	LoadThreadTasksWithSeq(threadID string) ([]TaskRecord, error)
	LoadArchivedTasksForThread(threadID string) ([]protocol.DispatchTask, []protocol.BotSurface, error)
	LoadArchivedTaskRecordsForThread(threadID string) ([]TaskRecord, []protocol.BotSurface, error)
	PurgeBotStateForOverwrite(botID string) error
	LoadSurfaces() []protocol.BotSurface
	UpsertSurface(surface protocol.BotSurface) error
	DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error)
	LoadSchedules() []protocol.BotSchedule
	CreateSchedule(schedule protocol.BotSchedule) error
	UpdateSchedule(schedule protocol.BotSchedule) error
	UpsertSchedule(schedule protocol.BotSchedule) error
	DeleteSchedule(id string) (bool, error)
	LoadReadCursors() (map[string]time.Time, bool)
	SaveReadCursors(cursors map[string]time.Time) error
	LoadServerSettings() protocol.ServerSettings
	SaveServerSettings(settings protocol.ServerSettings) error
	LoadSharedMCPs() []protocol.SharedMCPServer
	SaveSharedMCPs(servers []protocol.SharedMCPServer) error
	ListSharedSkills() []string
	BoardFilePath(rootTaskID string) string
	BoardExists(rootTaskID string) bool
	EnsureBoardDir(rootTaskID string) error
	EnsureSubagentDeliverableDir(rootTaskID string) error
	SubagentDeliverablePath(rootTaskID, subagentID string) string
	AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error)
	AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (bool, bool, error)
	LoadBoardEntries(rootTaskID string) ([]BoardEntry, error)
	LoadBoardState(rootTaskID string) (BoardState, error)
	FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error)
	MarkBoardRead(rootTaskID, threadID string, seq int) error
	UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	ListWatchedSubagents() (map[string]WatchedSubagentRef, error)
	ListBoardKeys() ([]string, error)
	PublishBoard(boardKey string) error
	DeleteBotWithResult(id string) (DeletedBot, error)
	GetDelivery(id string) (Delivery, bool, error)
	ListOpenDeliveries(threadID string) ([]Delivery, error)
	ListDeliveriesForTask(taskID string) ([]Delivery, error)
	CleanupTerminalDeliveries(nowMs, retentionMs int64) (int64, error)
	LoadSchedulePauseVersion(scheduleID string) int64
	BumpSchedulePauseVersion(scheduleID string) (int64, error)
	ListPendingBoardDeliveries(threadID string) ([]BoardDelivery, error)
	ListPendingBoardDeliveryTargets(threadID string) ([]BoardDeliveryTarget, error)
	ListBoardDeliveriesByWakeTask(wakeTaskID string) ([]BoardDelivery, error)
	TaskLineage(taskID string) []TaskNode
	TaskSubtree(rootID string) []TaskNode
	ArtifactStore() *ArtifactStore
}

var _ Store = (*SQLStore)(nil)
