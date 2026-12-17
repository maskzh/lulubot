package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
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
	// ActivityDirName 瞬态 Bot 实时过程活动子目录名（位于 run/ 下）。
	ActivityDirName = "activity"
	// MaxPersistedTasksPerConversation 每个会话在 tasks.json 中保留的最近终态任务条数上限。
	MaxPersistedTasksPerConversation = 200
	// MaxPersistedSurfaces surfaces.json 保留的已结束卡片上限（活跃卡片始终保留）。
	MaxPersistedSurfaces = 200
	// HistoryFileName 被淘汰任务归档文件名。
	HistoryFileName = "history.jsonl"
	// scheduleSessionMarker 独立定时任务终端名中的标记段。
	scheduleSessionMarker = "-sched-"
	// groupSessionMarker 群聊终端名中的标记段。
	groupSessionMarker = "-g"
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
	Bootstrap() error
	ResetUploads() error
	PruneOrphanedState() error

	LoadBots() []protocol.Bot
	SaveBots(bots []protocol.Bot) error
	UpsertBot(bot protocol.Bot) error
	DeleteBot(id string) error
	ArrangeBots(order []string) error
	EnsureLead() (bool, error)
	SetLead(botID string) error

	LoadAgents() []protocol.ExternalAgent
	SaveAgents(agents []protocol.ExternalAgent) error

	LoadTasks() []protocol.DispatchTask
	UpsertTask(task protocol.DispatchTask) error
	UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error)
	DeleteTask(id string) error
	LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage

	LoadSurfaces() []protocol.BotSurface
	SaveSurfaces(surfaces []protocol.BotSurface) error
	UpsertSurface(surface protocol.BotSurface) error
	DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error)

	LoadSchedules() []protocol.BotSchedule
	UpsertSchedule(schedule protocol.BotSchedule) error
	DeleteSchedule(id string) (bool, error)

	LoadGroups() []protocol.BotGroup
	UpsertGroup(group protocol.BotGroup) error
	DeleteGroup(id string) error

	LoadRailOrder() []string
	ArrangeConversations(order []string) error

	LoadReadCursors() (map[string]time.Time, bool)
	SaveReadCursors(cursors map[string]time.Time) error

	LoadServerSettings() protocol.ServerSettings
	SaveServerSettings(settings protocol.ServerSettings) error
	LoadSharedMCPs() []protocol.SharedMCPServer
	SaveSharedMCPs(servers []protocol.SharedMCPServer) error
	ListSharedSkills() []string

	LoadAgentSessions() map[string]string
	RecordAgentSession(terminal, conversationID string) error
	RemoveAgentSessions(shouldRemove func(string) bool) error

	LoadActivities() map[string]protocol.BotActivity
	ArtifactStore() *ArtifactStore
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
	groupsDir          string
	avatarsDir         string
	activityDir        string
	lockFile           string
	botsFile           string
	agentsFile         string
	tasksFile          string
	surfacesFile       string
	schedulesFile      string
	groupsFile         string
	railOrderFile      string
	readCursorsFile    string
	serverSettingsFile string
	agentSessionsFile  string
	sharedMCPsFile     string

	mu           sync.Mutex
	historyMu    sync.Mutex
	historyCache map[string]historyCacheEntry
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
		groupsDir:          filepath.Join(rootDir, "groups"),
		avatarsDir:         filepath.Join(rootDir, "avatars"),
		activityDir:        filepath.Join(runDir, ActivityDirName),
		lockFile:           filepath.Join(runDir, "store.lock"),
		botsFile:           filepath.Join(stateDir, "bots.json"),
		agentsFile:         filepath.Join(configDir, "agents.json"),
		tasksFile:          filepath.Join(stateDir, "tasks.json"),
		surfacesFile:       filepath.Join(stateDir, "surfaces.json"),
		schedulesFile:      filepath.Join(stateDir, "schedules.json"),
		groupsFile:         filepath.Join(stateDir, "groups.json"),
		railOrderFile:      filepath.Join(stateDir, "rail-order.json"),
		readCursorsFile:    filepath.Join(stateDir, "read-cursors.json"),
		serverSettingsFile: filepath.Join(configDir, "server.json"),
		agentSessionsFile:  filepath.Join(stateDir, "agent-sessions.json"),
		sharedMCPsFile:     filepath.Join(configDir, "mcps.json"),
		historyCache:       make(map[string]historyCacheEntry),
	}
}

func (s *FileStore) RootDir() string    { return s.rootDir }
func (s *FileStore) RunDir() string     { return s.runDir }
func (s *FileStore) LogsDir() string    { return s.logsDir }
func (s *FileStore) UploadsDir() string { return s.uploadsDir }
func (s *FileStore) AvatarsDir() string { return s.avatarsDir }

// ArtifactStore 返回同根目录下的版本化网页产物存储。
func (s *FileStore) ArtifactStore() *ArtifactStore {
	return NewArtifactStore(s.rootDir)
}

// Bootstrap 初始化基础目录结构并清理已停用的旧内置技能目录。
func (s *FileStore) Bootstrap() error {
	dirs := []string{
		s.rootDir, s.configDir, s.stateDir, s.runDir, s.activityDir, s.logsDir,
		s.sharedDir, s.sharedSkillsDir, s.botsDir, s.botsSharedDir,
		s.groupsDir, s.avatarsDir,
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

// readLossyArray 逐元素解码 JSON 数组，跳过损坏条目，避免单条坏记录清空整份历史。
func readLossyArray[T any](path string) []T {
	data, err := os.ReadFile(path)
	if err != nil {
		return []T{}
	}
	var rawItems []json.RawMessage
	if err := json.Unmarshal(data, &rawItems); err != nil {
		return []T{}
	}
	out := make([]T, 0, len(rawItems))
	for _, item := range rawItems {
		var v T
		if err := json.Unmarshal(item, &v); err == nil {
			out = append(out, v)
		}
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

// DeleteBot 删除指定 Bot 及关联卡片、定时任务、单聊任务、已读游标、排序与会话记录。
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
		if target != nil {
			s.removeAvatarFile(target.Avatar)
		}
		if err := writeJSONAtomic(s.botsFile, keptBots, false); err != nil {
			return err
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
		if fileExists(s.tasksFile) {
			tasks := s.LoadTasks()
			kept := make([]protocol.DispatchTask, 0, len(tasks))
			for _, tk := range tasks {
				if tk.BotID == id && tk.GroupID == nil {
					continue
				}
				kept = append(kept, tk)
			}
			if err := writeJSONAtomic(s.tasksFile, kept, true); err != nil {
				return err
			}
		}
		if cursors, ok := s.readReadCursorsUnlocked(); ok {
			if _, exists := cursors[id]; exists {
				delete(cursors, id)
				if err := s.writeReadCursorsUnlocked(cursors); err != nil {
					return err
				}
			}
		}
		order := s.LoadRailOrder()
		if slices.Contains(order, id) {
			kept := make([]string, 0, len(order))
			for _, item := range order {
				if item != id {
					kept = append(kept, item)
				}
			}
			if err := writeJSONAtomic(s.railOrderFile, kept, false); err != nil {
				return err
			}
		}
		_ = os.Remove(filepath.Join(s.activityDir, sanitizeActivityName(id)+".json"))
		if target != nil {
			sessions := s.LoadAgentSessions()
			kept := make(map[string]string, len(sessions))
			for k, v := range sessions {
				if !isSessionOfBot(*target, k) {
					kept[k] = v
				}
			}
			if len(kept) != len(sessions) {
				if err := writeJSONAtomic(s.agentSessionsFile, kept, false); err != nil {
					return err
				}
			}
			_ = os.Remove(filepath.Join(target.WorkspacePath, HistoryFileName))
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

// ArrangeBots 按给定顺序重排 Bot 列表，未列出的 Bot 按原顺序留在末尾。
func (s *FileStore) ArrangeBots(order []string) error {
	return s.withLock(func() error {
		bots := s.LoadBots()
		rank := make(map[string]int, len(order))
		for i, id := range order {
			if _, ok := rank[id]; !ok {
				rank[id] = i
			}
		}
		type indexed struct {
			idx int
			bot protocol.Bot
		}
		items := make([]indexed, len(bots))
		for i, b := range bots {
			items[i] = indexed{idx: i, bot: b}
		}
		sort.SliceStable(items, func(i, j int) bool {
			ri, okI := rank[items[i].bot.ID]
			if !okI {
				ri = len(order) + items[i].idx
			}
			rj, okJ := rank[items[j].bot.ID]
			if !okJ {
				rj = len(order) + items[j].idx
			}
			return ri < rj
		})
		arranged := make([]protocol.Bot, len(items))
		for i, item := range items {
			arranged[i] = item.bot
		}
		return writeJSONAtomic(s.botsFile, arranged, false)
	})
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

// LoadGroups 读取 state/groups.json。
func (s *FileStore) LoadGroups() []protocol.BotGroup {
	groups := readJSON[[]protocol.BotGroup](s.groupsFile, []protocol.BotGroup{})
	if groups == nil {
		return []protocol.BotGroup{}
	}
	return groups
}

// UpsertGroup 新增或更新群聊。
func (s *FileStore) UpsertGroup(group protocol.BotGroup) error {
	return s.withLock(func() error {
		groups := s.LoadGroups()
		found := false
		for i := range groups {
			if groups[i].ID == group.ID {
				groups[i] = group
				found = true
				break
			}
		}
		if !found {
			groups = append(groups, group)
		}
		return writeJSONAtomic(s.groupsFile, groups, false)
	})
}

// DeleteGroup 删除群聊及其关联任务、已读游标与群目录（仅当目标群确实存在且 ID 合法时执行删除）。
func (s *FileStore) DeleteGroup(id string) error {
	if !isSafeSingleSegmentID(id) {
		return nil
	}
	return s.withLock(func() error {
		groups, err := readJSONStrict[[]protocol.BotGroup](s.groupsFile, []protocol.BotGroup{})
		if err != nil {
			return err
		}
		keptGroups := make([]protocol.BotGroup, 0, len(groups))
		matchedID := ""
		for _, g := range groups {
			if g.ID == id {
				matchedID = g.ID
				continue
			}
			keptGroups = append(keptGroups, g)
		}
		if matchedID == "" {
			return nil
		}
		if err := writeJSONAtomic(s.groupsFile, keptGroups, false); err != nil {
			return err
		}
		if fileExists(s.tasksFile) {
			tasks := s.LoadTasks()
			keptTasks := make([]protocol.DispatchTask, 0, len(tasks))
			for _, tk := range tasks {
				if tk.GroupID == nil || *tk.GroupID != matchedID {
					keptTasks = append(keptTasks, tk)
				}
			}
			if err := writeJSONAtomic(s.tasksFile, keptTasks, true); err != nil {
				return err
			}
		}
		if cursors, ok := s.readReadCursorsUnlocked(); ok {
			if _, exists := cursors[matchedID]; exists {
				delete(cursors, matchedID)
				if err := s.writeReadCursorsUnlocked(cursors); err != nil {
					return err
				}
			}
		}
		if isSafeSingleSegmentID(matchedID) {
			_ = os.RemoveAll(filepath.Join(s.groupsDir, matchedID))
		}
		return nil
	})
}

// LoadRailOrder 读取 state/rail-order.json。
func (s *FileStore) LoadRailOrder() []string {
	order := readJSON[[]string](s.railOrderFile, []string{})
	if order == nil {
		return []string{}
	}
	return order
}

// ArrangeConversations 按给定顺序同步重排 Bot 列表并写入 state/rail-order.json。
func (s *FileStore) ArrangeConversations(order []string) error {
	if order == nil {
		order = []string{}
	}
	if err := s.ArrangeBots(order); err != nil {
		return err
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.railOrderFile, order, false)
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

// LoadServerSettings 读取 config/server.json，缺失文件或缺失字段回退默认值。
func (s *FileStore) LoadServerSettings() protocol.ServerSettings {
	return readJSON[protocol.ServerSettings](s.serverSettingsFile, protocol.DefaultServerSettings())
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

// LoadAgentSessions 读取 state/agent-sessions.json。
func (s *FileStore) LoadAgentSessions() map[string]string {
	sessions := readJSON[map[string]string](s.agentSessionsFile, map[string]string{})
	if sessions == nil {
		return map[string]string{}
	}
	return sessions
}

// RecordAgentSession 记录指定终端的 Agent 会话 ID（无变化时不写盘）。
func (s *FileStore) RecordAgentSession(terminal, conversationID string) error {
	if s.LoadAgentSessions()[terminal] == conversationID {
		return nil
	}
	return s.withLock(func() error {
		sessions := s.LoadAgentSessions()
		sessions[terminal] = conversationID
		return writeJSONAtomic(s.agentSessionsFile, sessions, false)
	})
}

// RemoveAgentSessions 移除满足条件的终端会话记录。
func (s *FileStore) RemoveAgentSessions(shouldRemove func(string) bool) error {
	return s.withLock(func() error {
		sessions := s.LoadAgentSessions()
		kept := make(map[string]string, len(sessions))
		for k, v := range sessions {
			if !shouldRemove(k) {
				kept[k] = v
			}
		}
		if len(kept) == len(sessions) {
			return nil
		}
		return writeJSONAtomic(s.agentSessionsFile, kept, false)
	})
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

// LoadActivities 读取 run/activity/*.json 中的 Bot 实时过程活动。
func (s *FileStore) LoadActivities() map[string]protocol.BotActivity {
	entries, err := os.ReadDir(s.activityDir)
	if err != nil {
		return map[string]protocol.BotActivity{}
	}
	out := make(map[string]protocol.BotActivity)
	for _, entry := range entries {
		if entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || filepath.Ext(entry.Name()) != ".json" {
			continue
		}
		data, err := os.ReadFile(filepath.Join(s.activityDir, entry.Name()))
		if err != nil {
			continue
		}
		var act protocol.BotActivity
		if err := json.Unmarshal(data, &act); err == nil && act.BotID != "" {
			out[act.BotID] = act
		}
	}
	return out
}

// PruneOrphanedState 启动时清理对不上现有 Bot 或群聊的孤儿记录与孤儿 history.jsonl。
// 若 bots.json 或 groups.json 读取/解码失败，立即中止清理以免误删有效任务与历史记录。
func (s *FileStore) PruneOrphanedState() error {
	var (
		bots   []protocol.Bot
		groups []protocol.BotGroup
	)
	if err := s.withLock(func() error {
		var err error
		bots, err = readJSONStrict[[]protocol.Bot](s.botsFile, []protocol.Bot{})
		if err != nil {
			return err
		}
		groups, err = readJSONStrict[[]protocol.BotGroup](s.groupsFile, []protocol.BotGroup{})
		if err != nil {
			return err
		}
		ids := make(map[string]struct{}, len(bots)+len(groups))
		sessionNames := make(map[string]struct{}, len(bots))
		for _, b := range bots {
			ids[b.ID] = struct{}{}
			sessionNames[b.HerdrSessionName] = struct{}{}
		}
		for _, g := range groups {
			ids[g.ID] = struct{}{}
		}

		tasks := s.LoadTasks()
		keptTasks := make([]protocol.DispatchTask, 0, len(tasks))
		for _, tk := range tasks {
			if _, ok := ids[tk.ConversationID()]; ok {
				keptTasks = append(keptTasks, tk)
			}
		}
		if len(keptTasks) != len(tasks) {
			if err := writeJSONAtomic(s.tasksFile, keptTasks, true); err != nil {
				return err
			}
		}

		surfaces := s.LoadSurfaces()
		keptSurfaces := make([]protocol.BotSurface, 0, len(surfaces))
		for _, sf := range surfaces {
			if _, ok := ids[sf.BotID]; ok {
				keptSurfaces = append(keptSurfaces, sf)
			}
		}
		if len(keptSurfaces) != len(surfaces) {
			if err := writeJSONAtomic(s.surfacesFile, keptSurfaces, true); err != nil {
				return err
			}
		}

		if cursors, ok := s.readReadCursorsUnlocked(); ok {
			keptCursors := make(map[string]time.Time, len(cursors))
			for k, v := range cursors {
				if _, exists := ids[k]; exists {
					keptCursors[k] = v
				}
			}
			if len(keptCursors) != len(cursors) {
				if err := s.writeReadCursorsUnlocked(keptCursors); err != nil {
					return err
				}
			}
		}

		order := s.LoadRailOrder()
		keptOrder := make([]string, 0, len(order))
		for _, id := range order {
			if _, ok := ids[id]; ok {
				keptOrder = append(keptOrder, id)
			}
		}
		if len(keptOrder) != len(order) {
			if err := writeJSONAtomic(s.railOrderFile, keptOrder, false); err != nil {
				return err
			}
		}

		if entries, err := os.ReadDir(s.activityDir); err == nil {
			botIDs := make(map[string]struct{}, len(bots))
			for _, b := range bots {
				botIDs[b.ID] = struct{}{}
			}
			for _, entry := range entries {
				if entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || filepath.Ext(entry.Name()) != ".json" {
					continue
				}
				path := filepath.Join(s.activityDir, entry.Name())
				data, readErr := os.ReadFile(path)
				var act protocol.BotActivity
				if readErr != nil || json.Unmarshal(data, &act) != nil {
					_ = os.Remove(path)
					continue
				}
				if _, ok := botIDs[act.BotID]; !ok {
					_ = os.Remove(path)
				}
			}
		}

		sessions := s.LoadAgentSessions()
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

	s.pruneOrphanedHistoryFiles(bots, groups)
	return nil
}

func isSessionOfBot(bot protocol.Bot, key string) bool {
	base := bot.HerdrSessionName
	return key == base ||
		strings.HasPrefix(key, base+scheduleSessionMarker) ||
		strings.HasPrefix(key, base+groupSessionMarker)
}

func isLiveAgentSession(key string, sessionNames map[string]struct{}) bool {
	if !strings.HasPrefix(key, botSessionPrefix) {
		return true
	}
	if _, ok := sessionNames[key]; ok {
		return true
	}
	for base := range sessionNames {
		if strings.HasPrefix(key, base+scheduleSessionMarker) || strings.HasPrefix(key, base+groupSessionMarker) {
			return true
		}
	}
	return false
}

func (s *FileStore) pruneOrphanedHistoryFiles(bots []protocol.Bot, groups []protocol.BotGroup) {
	botDirs := map[string]struct{}{BotsSharedDirName: {}}
	for _, b := range bots {
		botDirs[filepath.Base(b.WorkspacePath)] = struct{}{}
	}
	groupIDs := make(map[string]struct{}, len(groups))
	for _, g := range groups {
		groupIDs[g.ID] = struct{}{}
	}
	targets := []struct {
		dir   string
		known map[string]struct{}
	}{
		{s.botsDir, botDirs},
		{s.groupsDir, groupIDs},
	}
	for _, t := range targets {
		entries, err := os.ReadDir(t.dir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if _, ok := t.known[entry.Name()]; !ok {
				_ = os.Remove(filepath.Join(t.dir, entry.Name(), HistoryFileName))
			}
		}
	}
}

// sanitizeActivityName 生成与引擎活动文件写法一致的安全文件名（仅保留字母、数字、连字符与下划线）。
func sanitizeActivityName(botID string) string {
	var b strings.Builder
	for _, r := range botID {
		if r < 128 && ((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_') {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "unknown"
	}
	return b.String()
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
