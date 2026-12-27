package legacyjson

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gofrs/flock"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 存储目录布局与持久化上限常量。
const (
	// HomeEnvName 自定义数据根目录的环境变量名。
	HomeEnvName = "LULUBOT_HOME"
	// DefaultRootFolderName 默认数据目录名（位于用户主目录下）。
	DefaultRootFolderName = ".lulubot"
	// RetiredInboxSkillName 已停用的旧内置收件箱技能目录名（启动时自动清理）。
	RetiredInboxSkillName = "lulubot-inbox"
	// BotsSharedDirName Bot 间共享协作子目录名。
	BotsSharedDirName = "shared"
	// ConfigDirName 低频配置子目录名（server.json / agents.json / mcps.json / secrets.json）。
	ConfigDirName = "config"
	// MaxPersistedTasksPerConversation 每个会话在 tasks.json 中保留的最近终态任务条数上限。
	MaxPersistedTasksPerConversation = 200
	// MaxPersistedSurfaces surfaces.json 保留的已结束卡片上限（活跃卡片始终保留）。
	MaxPersistedSurfaces = 200
	// HistoryFileName 被淘汰任务归档文件名。
	HistoryFileName = "history.jsonl"
	// scheduleSessionMarker 独立定时任务终端名中的标记段。
	scheduleSessionMarker = "-sched-"
	// botSessionPrefix Bot 终端名前缀。
	botSessionPrefix = "bot-"
	// dirPerm 创建数据目录使用的默认权限。
	dirPerm os.FileMode = 0o755
	// filePerm 创建普通 JSON 文件使用的默认权限。
	filePerm os.FileMode = 0o644
)

// Store 服务端状态持久化抽象接口。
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
	Migrate() error
	PruneOrphanedState() error

	LoadBots() []protocol.Bot
	SaveBots(bots []protocol.Bot) error
	UpsertBot(bot protocol.Bot) error
	DeleteBot(id string) error
	EnsureLead() (bool, error)
	SetLead(botID string) error

	LoadThreads() []protocol.Thread
	LoadThreadsChecked() ([]protocol.Thread, error)
	SaveThreads(threads []protocol.Thread) error
	UpsertThread(thread protocol.Thread) error

	LoadProjects() ([]protocol.Project, error)
	SaveProjects(projects []protocol.Project) error
	UpsertProject(project protocol.Project) error
	ProjectDir(projectID string) string
	ProjectDocsDir(projectID string) string
	ProjectFilesDir(projectID string) string
	ProjectBoardPath(projectID string) string
	EnsureProjectDirs(project protocol.Project) error

	LoadAgents() []protocol.ExternalAgent
	SaveAgents(agents []protocol.ExternalAgent) error

	LoadTasks() []protocol.DispatchTask
	LoadTasksChecked() ([]protocol.DispatchTask, error)
	FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool)
	UpsertTask(task protocol.DispatchTask) error
	UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error)
	DeleteTask(id string) error
	LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage
	LoadSearchableMessages() []SearchableMessage

	LoadSurfaces() []protocol.BotSurface
	SaveSurfaces(surfaces []protocol.BotSurface) error
	UpsertSurface(surface protocol.BotSurface) error
	DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error)

	LoadSchedules() []protocol.BotSchedule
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
	SubagentDeliverablePath(rootTaskID, subagentID string) string
	AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error)
	AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (bool, bool, error)
	LoadBoardEntries(rootTaskID string) ([]BoardEntry, error)
	LoadBoardState(rootTaskID string) (BoardState, error)
	FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error)
	MarkBoardRead(rootTaskID, threadID string, seq int) error
	UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	ListPendingBoardsForThread(threadID string) ([]string, error)
	ListWatchedSubagents() (map[string]WatchedSubagentRef, error)

	GeneratedContentStore() *GeneratedContentStore
}

// historyCacheEntry 单个 history.jsonl 文件的按大小缓存条目。
type historyCacheEntry struct {
	fileSize int64
	records  []protocol.TaskHistoryRecord
}

// FileStore 100% 兼容 ~/.lulubot 磁盘格式的本地文件存储实现。
type FileStore struct {
	rootDir            string
	configDir          string
	stateDir           string
	runDir             string
	logsDir            string
	uploadsDir         string
	sharedDir          string
	sharedSkillsDir    string
	botsDir            string
	botsSharedDir      string
	threadsDir         string
	projectsDir        string
	avatarsDir         string
	lockFile           string
	botsFile           string
	agentsFile         string
	tasksFile          string
	surfacesFile       string
	schedulesFile      string
	threadsFile        string
	projectsFile       string
	schemaFile         string
	readCursorsFile    string
	serverSettingsFile string
	agentSessionsFile  string
	sharedMCPsFile     string

	// now 可注入时钟（差分测试使用固定时钟；默认为 protocol.NowTimestamp）。
	now func() protocol.Timestamp

	mu           sync.Mutex
	historyMu    sync.Mutex
	historyCache map[string]historyCacheEntry
	// boardsCache 看板内存投影缓存（首次访问按 board.jsonl 顺序重放重建）。
	boardsCache map[string]*boardCache
}

// ResolveHomeDir 解析数据目录：优先取 LULUBOT_HOME，否则回退为 ~/.lulubot。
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

// NewFileStore 创建指向指定根目录的 FileStore（rootDir 为空时按 ResolveHomeDir 解析）。
func NewFileStore(rootDir string) *FileStore {
	if strings.TrimSpace(rootDir) == "" {
		rootDir = ResolveHomeDir()
	}
	configDir := filepath.Join(rootDir, ConfigDirName)
	stateDir := filepath.Join(rootDir, "state")
	runDir := filepath.Join(rootDir, "run")
	sharedDir := filepath.Join(rootDir, "shared")
	botsDir := filepath.Join(rootDir, "bots")
	return &FileStore{
		rootDir:            rootDir,
		configDir:          configDir,
		stateDir:           stateDir,
		runDir:             runDir,
		logsDir:            filepath.Join(rootDir, "logs"),
		uploadsDir:         filepath.Join(rootDir, "uploads"),
		sharedDir:          sharedDir,
		sharedSkillsDir:    filepath.Join(sharedDir, "skills"),
		botsDir:            botsDir,
		botsSharedDir:      filepath.Join(botsDir, BotsSharedDirName),
		threadsDir:         filepath.Join(rootDir, ThreadsDirName),
		projectsDir:        filepath.Join(rootDir, ProjectsDirName),
		avatarsDir:         filepath.Join(rootDir, "avatars"),
		lockFile:           filepath.Join(runDir, "store.lock"),
		botsFile:           filepath.Join(stateDir, "bots.json"),
		agentsFile:         filepath.Join(configDir, "agents.json"),
		tasksFile:          filepath.Join(stateDir, "tasks.json"),
		surfacesFile:       filepath.Join(stateDir, "surfaces.json"),
		schedulesFile:      filepath.Join(stateDir, "schedules.json"),
		threadsFile:        filepath.Join(stateDir, "threads.json"),
		projectsFile:       filepath.Join(stateDir, "projects.json"),
		schemaFile:         filepath.Join(stateDir, "schema.json"),
		readCursorsFile:    filepath.Join(stateDir, "read-cursors.json"),
		serverSettingsFile: filepath.Join(configDir, "server.json"),
		agentSessionsFile:  filepath.Join(stateDir, "agent-sessions.json"),
		sharedMCPsFile:     filepath.Join(configDir, "mcps.json"),
		historyCache:       make(map[string]historyCacheEntry),
		boardsCache:        make(map[string]*boardCache),
	}
}

// SetNowFunc 注入测试时钟（默认 protocol.NowTimestamp），供固定时钟差分测试使用。
func (s *FileStore) SetNowFunc(fn func() protocol.Timestamp) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.now = fn
}

func (s *FileStore) nowTimestamp() protocol.Timestamp {
	if s.now != nil {
		return s.now()
	}
	return protocol.NowTimestamp()
}

func (s *FileStore) RootDir() string     { return s.rootDir }
func (s *FileStore) RunDir() string      { return s.runDir }
func (s *FileStore) LogsDir() string     { return s.logsDir }
func (s *FileStore) UploadsDir() string  { return s.uploadsDir }
func (s *FileStore) AvatarsDir() string  { return s.avatarsDir }
func (s *FileStore) ThreadsDir() string  { return s.threadsDir }
func (s *FileStore) ProjectsDir() string { return s.projectsDir }

// GeneratedContentStore 返回同根目录下的统一生成内容存储。
func (s *FileStore) GeneratedContentStore() *GeneratedContentStore {
	return NewGeneratedContentStore(s.rootDir)
}

// Bootstrap 初始化基础目录结构并清理已停用的旧内置技能目录。
func (s *FileStore) Bootstrap() error {
	dirs := []string{
		s.rootDir, s.configDir, s.stateDir, s.runDir, s.logsDir,
		s.sharedDir, s.sharedSkillsDir, s.botsDir, s.botsSharedDir,
		s.threadsDir, s.projectsDir, s.avatarsDir,
	}
	for _, dir := range dirs {
		if err := os.MkdirAll(dir, dirPerm); err != nil {
			return err
		}
	}
	_ = os.RemoveAll(filepath.Join(s.sharedSkillsDir, RetiredInboxSkillName))
	return nil
}

// ResetUploads 启动时清空 uploads/ 临时上传目录。
func (s *FileStore) ResetUploads() error {
	return os.RemoveAll(s.uploadsDir)
}

// withLock 同时持有进程内互斥锁与跨进程 run/store.lock 文件锁，防止多进程读改写互相覆盖。
func (s *FileStore) withLock(fn func() error) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if err := os.MkdirAll(s.runDir, dirPerm); err != nil {
		return err
	}
	fl := flock.New(s.lockFile)
	if err := fl.Lock(); err != nil {
		return fmt.Errorf("获取文件锁 %s 失败: %w", s.lockFile, err)
	}
	defer func() { _ = fl.Unlock() }()
	return fn()
}

func writeJSONAtomic(path string, v any, compact bool) error {
	data, err := protocol.MarshalDisk(v, !compact)
	if err != nil {
		return err
	}
	return util.WriteFileAtomic(path, data, filePerm)
}

func readJSON[T any](path string, fallback T) T {
	out, err := readJSONStrict(path, fallback)
	if err != nil {
		return fallback
	}
	return out
}

// readJSONStrict 严格读取并解析 JSON 文件；仅当文件不存在时返回 fallback 且不报错，其余读取或解码错误原样返回。
func readJSONStrict[T any](path string, fallback T) (T, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return fallback, nil
		}
		return fallback, err
	}
	var out T
	if err := json.Unmarshal(data, &out); err != nil {
		return fallback, fmt.Errorf("解析 %s 失败: %w", path, err)
	}
	return out, nil
}

// isSafeSingleSegmentID 判断 ID 是否为合法的单段路径名（禁止空串、点目录、路径分隔符与空字符）。
func isSafeSingleSegmentID(id string) bool {
	if id == "" || id == "." || id == ".." {
		return false
	}
	return !strings.ContainsAny(id, `/\`+"\x00")
}

// readLossyArrayChecked 优先单遍快速解码 JSON 数组，单条损坏时回退逐条容错解码；
// 仅文件不存在视为合法空集，其他读取或顶层 JSON 解析错误显式返回，避免写路径误把异常当空数组覆盖磁盘。
func readLossyArrayChecked[T any](path string) ([]T, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []T{}, nil
		}
		return nil, err
	}
	var fast []T
	if err := json.Unmarshal(data, &fast); err == nil {
		if fast == nil {
			return []T{}, nil
		}
		return fast, nil
	}
	var rawItems []json.RawMessage
	if err := json.Unmarshal(data, &rawItems); err != nil {
		return nil, fmt.Errorf("解析 %s 失败: %w", path, err)
	}
	out := make([]T, 0, len(rawItems))
	for _, item := range rawItems {
		var v T
		if err := json.Unmarshal(item, &v); err == nil {
			out = append(out, v)
		}
	}
	return out, nil
}

// readLossyArray 优先单遍快速解码 JSON 数组，遇损坏时回退逐元素容错解码，避免单条坏记录清空整份历史。
func readLossyArray[T any](path string) []T {
	out, err := readLossyArrayChecked[T](path)
	if err != nil {
		return []T{}
	}
	return out
}

// LoadBots 读取 state/bots.json。
func (s *FileStore) LoadBots() []protocol.Bot {
	bots := readJSON[[]protocol.Bot](s.botsFile, []protocol.Bot{})
	if bots == nil {
		return []protocol.Bot{}
	}
	return bots
}

// SaveBots 原子保存 Bot 列表。
func (s *FileStore) SaveBots(bots []protocol.Bot) error {
	if bots == nil {
		bots = []protocol.Bot{}
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.botsFile, bots, false)
	})
}

// UpsertBot 新增或更新单个 Bot（更换头像时清理旧的目录内头像文件）。
func (s *FileStore) UpsertBot(bot protocol.Bot) error {
	return s.withLock(func() error {
		bots := s.LoadBots()
		found := false
		for i := range bots {
			if bots[i].ID == bot.ID {
				if !equalStrPtr(bots[i].Avatar, bot.Avatar) {
					s.removeAvatarFile(bots[i].Avatar)
				}
				bots[i] = bot
				found = true
				break
			}
		}
		if !found {
			bots = append(bots, bot)
		}
		return writeJSONAtomic(s.botsFile, bots, false)
	})
}

// DeleteBot 删除指定 Bot 及其话题、关联卡片、定时任务、任务、已读游标与历史归档。
func (s *FileStore) DeleteBot(id string) error {
	return s.withLock(func() error {
		bots := s.LoadBots()
		var target *protocol.Bot
		keptBots := make([]protocol.Bot, 0, len(bots))
		for i := range bots {
			if bots[i].ID == id {
				b := bots[i]
				target = &b
				continue
			}
			keptBots = append(keptBots, bots[i])
		}
		threads, err := s.loadThreadsStrict()
		if err != nil {
			return err
		}
		var tasks []protocol.DispatchTask
		hasTasksFile := fileExists(s.tasksFile)
		if hasTasksFile {
			tasks, err = s.LoadTasksChecked()
			if err != nil {
				return err
			}
		}
		if target != nil {
			s.removeAvatarFile(target.Avatar)
		}
		if err := writeJSONAtomic(s.botsFile, keptBots, false); err != nil {
			return err
		}
		removedThreads := make(map[string]struct{})
		keptThreads := make([]protocol.Thread, 0, len(threads))
		for _, th := range threads {
			if th.BotID == id {
				removedThreads[th.ID] = struct{}{}
				continue
			}
			keptThreads = append(keptThreads, th)
		}
		if len(removedThreads) > 0 {
			if err := writeJSONAtomic(s.threadsFile, keptThreads, false); err != nil {
				return err
			}
		}
		if fileExists(s.surfacesFile) {
			surfaces := s.LoadSurfaces()
			kept := make([]protocol.BotSurface, 0, len(surfaces))
			for _, sf := range surfaces {
				if sf.BotID != id {
					kept = append(kept, sf)
				}
			}
			if err := writeJSONAtomic(s.surfacesFile, kept, true); err != nil {
				return err
			}
		}
		if fileExists(s.schedulesFile) {
			schedules := s.LoadSchedules()
			kept := make([]protocol.BotSchedule, 0, len(schedules))
			for _, sc := range schedules {
				if sc.BotID != id {
					kept = append(kept, sc)
				}
			}
			if err := writeJSONAtomic(s.schedulesFile, kept, false); err != nil {
				return err
			}
		}
		if hasTasksFile {
			kept := make([]protocol.DispatchTask, 0, len(tasks))
			for _, tk := range tasks {
				if tk.BotID == id {
					continue
				}
				if _, removed := removedThreads[tk.ThreadID]; removed {
					continue
				}
				kept = append(kept, tk)
			}
			if err := writeJSONAtomic(s.tasksFile, kept, true); err != nil {
				return err
			}
		}
		if cursors, ok := s.readReadCursorsUnlocked(); ok {
			changed := false
			for threadID := range removedThreads {
				if _, exists := cursors[threadID]; exists {
					delete(cursors, threadID)
					changed = true
				}
			}
			if changed {
				if err := s.writeReadCursorsUnlocked(cursors); err != nil {
					return err
				}
			}
		}
		for _, th := range threads {
			if th.BotID == id && th.RunDir != "" {
				s.removeManagedHistoryFile(th.RunDir)
			}
		}
		return nil
	})
}

func (s *FileStore) removeAvatarFile(avatar *string) {
	if avatar == nil || *avatar == "" {
		return
	}
	cleanAvatar := filepath.Clean(*avatar)
	cleanDir := filepath.Clean(s.avatarsDir)
	if filepath.Dir(cleanAvatar) != cleanDir {
		return
	}
	_ = os.Remove(cleanAvatar)
}

// SetLead 将指定 Bot 设为唯一 Lead。
func (s *FileStore) SetLead(botID string) error {
	return s.withLock(func() error {
		bots := s.LoadBots()
		for i := range bots {
			bots[i].IsLead = bots[i].ID == botID
		}
		return writeJSONAtomic(s.botsFile, bots, false)
	})
}

// EnsureLead 当存在 Bot 但缺少 Lead 时，将最早创建的 Bot 设为 Lead。
func (s *FileStore) EnsureLead() (bool, error) {
	bots := s.LoadBots()
	if len(bots) == 0 {
		return false, nil
	}
	oldestIdx := 0
	for i := range bots {
		if bots[i].IsLead {
			return false, nil
		}
		if bots[i].CreatedAt.Before(bots[oldestIdx].CreatedAt.Time) {
			oldestIdx = i
		}
	}
	if err := s.SetLead(bots[oldestIdx].ID); err != nil {
		return false, err
	}
	return true, nil
}

// LoadAgents 读取 config/agents.json 并与内置列表合并。
func (s *FileStore) LoadAgents() []protocol.ExternalAgent {
	custom := readJSON[[]protocol.ExternalAgent](s.agentsFile, []protocol.ExternalAgent{})
	builtins := protocol.BuiltinAgents()
	builtinIDs := make(map[string]struct{}, len(builtins))
	for _, b := range builtins {
		builtinIDs[b.ID] = struct{}{}
	}
	customByID := make(map[string]protocol.ExternalAgent, len(custom))
	extra := make([]protocol.ExternalAgent, 0)
	for _, a := range custom {
		if _, ok := customByID[a.ID]; !ok {
			customByID[a.ID] = a
		}
		if _, isBuiltin := builtinIDs[a.ID]; !isBuiltin {
			extra = append(extra, a)
		}
	}
	sort.Slice(extra, func(i, j int) bool {
		return extra[i].Name < extra[j].Name
	})

	result := make([]protocol.ExternalAgent, 0, len(builtins)+len(extra))
	for _, b := range builtins {
		if override, ok := customByID[b.ID]; ok {
			result = append(result, override)
		} else {
			result = append(result, b)
		}
	}
	result = append(result, extra...)
	return result
}

// SaveAgents 仅持久化与内置列表不同的 Agent 配置项。
func (s *FileStore) SaveAgents(agents []protocol.ExternalAgent) error {
	builtins := protocol.BuiltinAgents()
	changed := make([]protocol.ExternalAgent, 0)
	for _, a := range agents {
		matchesBuiltin := false
		for _, b := range builtins {
			if a.Equal(b) {
				matchesBuiltin = true
				break
			}
		}
		if !matchesBuiltin {
			changed = append(changed, a)
		}
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.agentsFile, changed, false)
	})
}

// LoadReadCursors 读取 state/read-cursors.json（Unix 秒浮点数转 UTC time.Time）；文件不存在时返回 (nil, false)。
func (s *FileStore) LoadReadCursors() (map[string]time.Time, bool) {
	return s.readReadCursorsUnlocked()
}

// SaveReadCursors 将已读游标按 Unix 秒浮点数原子写入 state/read-cursors.json。
func (s *FileStore) SaveReadCursors(cursors map[string]time.Time) error {
	return s.withLock(func() error {
		return s.writeReadCursorsUnlocked(cursors)
	})
}

func (s *FileStore) readReadCursorsUnlocked() (map[string]time.Time, bool) {
	data, err := os.ReadFile(s.readCursorsFile)
	if err != nil {
		return nil, false
	}
	var raw map[string]float64
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, false
	}
	out := make(map[string]time.Time, len(raw))
	for k, secs := range raw {
		out[k] = protocol.UnixSecondsToTime(secs)
	}
	return out, true
}

func (s *FileStore) writeReadCursorsUnlocked(cursors map[string]time.Time) error {
	raw := make(map[string]float64, len(cursors))
	for k, t := range cursors {
		raw[k] = protocol.TimeToUnixSeconds(t)
	}
	data, err := json.MarshalIndent(raw, "", "  ")
	if err != nil {
		return err
	}
	return util.WriteFileAtomic(s.readCursorsFile, data, filePerm)
}

// LoadServerSettings 读取 config/server.json，缺失文件回退默认值，并兼容旧版字段迁移到扩展配置。
func (s *FileStore) LoadServerSettings() protocol.ServerSettings {
	settings := readJSON[protocol.ServerSettings](s.serverSettingsFile, protocol.DefaultServerSettings())
	data, err := os.ReadFile(s.serverSettingsFile)
	if err != nil {
		return settings
	}
	var raw map[string]json.RawMessage
	if json.Unmarshal(data, &raw) != nil {
		return settings
	}
	if _, ok := raw["deepseekEnabled"]; !ok {
		settings.DeepSeekEnabled = true
	}
	if _, ok := raw["magpieEnabled"]; !ok && settings.SpeechToTextProvider == protocol.SpeechProviderMagpie {
		settings.MagpieEnabled = true
	}
	if _, ok := raw["deepseekBaseURL"]; !ok {
		if legacy, ok := raw["speechToTextDeepSeekBaseURL"]; ok {
			_ = json.Unmarshal(legacy, &settings.DeepSeekBaseURL)
		}
	}
	if _, ok := raw["magpieBaseURL"]; !ok {
		if legacy, ok := raw["speechToTextMagpieBaseURL"]; ok {
			_ = json.Unmarshal(legacy, &settings.MagpieBaseURL)
		}
	}
	return settings
}

// SaveServerSettings 原子保存服务端设置。
func (s *FileStore) SaveServerSettings(settings protocol.ServerSettings) error {
	return s.withLock(func() error {
		return writeJSONAtomic(s.serverSettingsFile, settings, false)
	})
}

// LoadSharedMCPs 读取 config/mcps.json。
func (s *FileStore) LoadSharedMCPs() []protocol.SharedMCPServer {
	servers := readJSON[[]protocol.SharedMCPServer](s.sharedMCPsFile, []protocol.SharedMCPServer{})
	if servers == nil {
		return []protocol.SharedMCPServer{}
	}
	return servers
}

// SaveSharedMCPs 原子保存共享 MCP 服务列表。
func (s *FileStore) SaveSharedMCPs(servers []protocol.SharedMCPServer) error {
	if servers == nil {
		servers = []protocol.SharedMCPServer{}
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.sharedMCPsFile, servers, false)
	})
}

// ListSharedSkills 列出 shared/skills 下的非隐藏子目录名（自动解析软链并按字母排序）。
func (s *FileStore) ListSharedSkills() []string {
	resolved, err := filepath.EvalSymlinks(s.sharedSkillsDir)
	if err != nil {
		resolved = s.sharedSkillsDir
	}
	entries, err := os.ReadDir(resolved)
	if err != nil {
		return []string{}
	}
	skills := make([]string, 0, len(entries))
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		info, err := os.Stat(filepath.Join(resolved, name))
		if err == nil && info.IsDir() {
			skills = append(skills, name)
		}
	}
	sort.Strings(skills)
	return skills
}

// LoadSchedules 逐条容错读取 state/schedules.json 并按创建时间升序排列。
func (s *FileStore) LoadSchedules() []protocol.BotSchedule {
	items := readLossyArray[protocol.BotSchedule](s.schedulesFile)
	sort.SliceStable(items, func(i, j int) bool {
		return items[i].CreatedAt.Before(items[j].CreatedAt.Time)
	})
	return items
}

// UpsertSchedule 新增或更新定时任务。
func (s *FileStore) UpsertSchedule(schedule protocol.BotSchedule) error {
	return s.withLock(func() error {
		items := s.LoadSchedules()
		found := false
		for i := range items {
			if items[i].ID == schedule.ID {
				items[i] = schedule
				found = true
				break
			}
		}
		if !found {
			items = append(items, schedule)
		}
		return writeJSONAtomic(s.schedulesFile, items, false)
	})
}

// DeleteSchedule 删除指定 ID 的定时任务。
func (s *FileStore) DeleteSchedule(id string) (bool, error) {
	deleted := false
	err := s.withLock(func() error {
		items := s.LoadSchedules()
		kept := make([]protocol.BotSchedule, 0, len(items))
		for _, item := range items {
			if item.ID == id {
				deleted = true
				continue
			}
			kept = append(kept, item)
		}
		if !deleted {
			return nil
		}
		return writeJSONAtomic(s.schedulesFile, kept, false)
	})
	return deleted, err
}

// PruneOrphanedState 启动时清理对不上现有 Bot 的孤儿卡片与历史终端会话记录；任务与已读游标不再按反向差集删除，由显式删除操作负责。
// 若 bots.json 或 threads.json 读取/解码失败，立即中止清理以免误删有效任务与历史记录。
func (s *FileStore) PruneOrphanedState() error {
	if err := s.withLock(func() error {
		bots, err := readJSONStrict[[]protocol.Bot](s.botsFile, []protocol.Bot{})
		if err != nil {
			return err
		}
		threads, err := s.loadThreadsStrict()
		if err != nil {
			return err
		}
		botIDs := make(map[string]struct{}, len(bots))
		for _, b := range bots {
			botIDs[b.ID] = struct{}{}
		}
		threadIDs := make(map[string]struct{}, len(threads))
		sessionNames := make(map[string]struct{}, len(threads))
		for _, th := range threads {
			threadIDs[th.ID] = struct{}{}
			if th.Run != nil && th.Run.TerminalName != "" {
				sessionNames[th.Run.TerminalName] = struct{}{}
			}
		}

		surfaces := s.LoadSurfaces()
		keptSurfaces := make([]protocol.BotSurface, 0, len(surfaces))
		for _, sf := range surfaces {
			if _, ok := botIDs[sf.BotID]; ok {
				keptSurfaces = append(keptSurfaces, sf)
			}
		}
		if len(keptSurfaces) != len(surfaces) {
			if err := writeJSONAtomic(s.surfacesFile, keptSurfaces, true); err != nil {
				return err
			}
		}

		sessions := s.loadAgentSessionsUnlocked()
		keptSessions := make(map[string]string, len(sessions))
		for k, v := range sessions {
			if isLiveAgentSession(k, sessionNames) {
				keptSessions[k] = v
			}
		}
		if len(keptSessions) != len(sessions) {
			if err := writeJSONAtomic(s.agentSessionsFile, keptSessions, false); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		return err
	}
	return nil
}

func isLiveAgentSession(key string, sessionNames map[string]struct{}) bool {
	if _, ok := sessionNames[key]; ok {
		return true
	}
	if strings.HasPrefix(key, protocol.ThreadTerminalPrefix()) {
		return true
	}
	if !strings.HasPrefix(key, botSessionPrefix) {
		return true
	}
	for base := range sessionNames {
		if strings.HasPrefix(key, base+scheduleSessionMarker) {
			return true
		}
	}
	return false
}

// removeManagedHistoryFile 仅删除托管实体目录内的历史文件，跳过软链与非托管路径，避免穿越软链误删。
func (s *FileStore) removeManagedHistoryFile(runDir string) {
	clean := filepath.Clean(strings.TrimSpace(runDir))
	if clean == "" {
		return
	}
	parent := filepath.Dir(clean)
	if parent != filepath.Clean(s.botsDir) && parent != filepath.Clean(s.threadsDir) {
		return
	}
	info, err := os.Lstat(clean)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return
	}
	historyPath := filepath.Join(clean, HistoryFileName)
	historyInfo, err := os.Lstat(historyPath)
	if err != nil || historyInfo.IsDir() || historyInfo.Mode()&os.ModeSymlink != 0 {
		return
	}
	_ = os.Remove(historyPath)
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil || !errors.Is(err, os.ErrNotExist)
}

func equalStrPtr(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}
