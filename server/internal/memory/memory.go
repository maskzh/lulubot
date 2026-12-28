package memory

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 记忆子系统常量。
const (
	// SharedNamespace 所有 Bot 共享的记忆命名空间（仅 Lead 可写）。
	SharedNamespace = "shared"
	// AllNamespaces 表示查询所有命名空间的保留参数值（仅 Lead 可用）。
	AllNamespaces = "all"
	// DefaultLimit 列表与搜索的默认返回条数上限。
	DefaultLimit = 20
	// scanLimit 搜索时每个命名空间最多扫描的记忆条数。
	scanLimit = 1000
	// saveTier 新建记忆默认保存层级（长期保存，避免 7 天过期）。
	saveTier = "long"
	// defaultTimeout 单次 ai-memory 命令行调用的默认超时时间。
	defaultTimeout = 10 * time.Second
	// binaryName 记忆命令行程序文件名。
	binaryName = "ai-memory"
	// bundledRelativePath ai-memory 在 macOS .app 包内的相对路径。
	bundledRelativePath = "Contents/Helpers/ai-memory"
	// memoryDirName 数据目录下存放记忆库与隔离 HOME 的子目录名。
	memoryDirName = "memory"
	// databaseFileName 记忆 SQLite 数据库文件名。
	databaseFileName = "memory.db"
	// homeDirName 隔离 ai-memory 配置使用的独立 HOME 子目录名。
	homeDirName = "home"
	// dirPerm 创建记忆隔离目录使用的默认权限。
	dirPerm os.FileMode = 0o755
)

// Error 表示记忆操作的业务错误（权限不足、目标不存在、参数缺失等），可直接返回给 Agent。
type Error struct {
	Message string
}

// Error 返回可读错误信息。
func (e *Error) Error() string {
	return e.Message
}

// ProjectAccessFunc 判定调用方对项目记忆命名空间（project-<id>）的读写权限，由引擎按项目实时状态注入。
type ProjectAccessFunc func(caller protocol.Bot, namespace string) (canRead, canWrite bool)

// Record 表示单条长期记忆记录。
type Record struct {
	ID        string   `json:"id"`
	Namespace string   `json:"namespace"`
	Title     string   `json:"title"`
	Content   string   `json:"content"`
	Tags      []string `json:"tags"`
	UpdatedAt string   `json:"updated_at"`
}

// Location 表示内置记忆库的文件系统位置。
type Location struct {
	// Database 所有 Bot 共用的记忆数据库路径（如 ~/.lulubot/memory/memory.db）。
	Database string
	// Home ai-memory 独立 HOME 路径（如 ~/.lulubot/memory/home），避免读取用户全局配置。
	Home string
}

// DefaultLocation 根据 LuluBot 数据根目录返回标准记忆库位置。
func DefaultLocation(rootDir string) Location {
	base := filepath.Join(rootDir, memoryDirName)
	return Location{
		Database: filepath.Join(base, databaseFileName),
		Home:     filepath.Join(base, homeDirName),
	}
}

// Backend 记忆存储后端抽象（生产使用 CLIBackend，单测可注入内存实现）。
type Backend interface {
	// List 列出指定命名空间的记忆；namespace 为空时列出全部命名空间。
	List(ctx context.Context, namespace string, limit int) ([]Record, error)
	// Get 按 ID 获取单条记忆；不存在时返回 (nil, nil)。
	Get(ctx context.Context, id string) (*Record, error)
	// Save 写入一条新记忆。
	Save(ctx context.Context, namespace, title, content string, tags []string, agentID string) (Record, error)
	// Update 局部更新已有记忆（nil 指针字段表示不修改）。
	Update(ctx context.Context, id string, title, content *string, tags *[]string) (Record, error)
	// Delete 删除指定 ID 的记忆。
	Delete(ctx context.Context, id string) error
}

// LocateBinary 按 .app 内置 Helpers → 同目录 → 标准 PATH 顺序查找可执行 ai-memory 路径。
func LocateBinary(exePath string) string {
	candidates := binaryCandidates(exePath)
	for _, p := range candidates {
		if isExecutable(p) {
			return p
		}
	}
	for _, dir := range standardSearchPaths() {
		full := filepath.Join(dir, binaryName)
		if isExecutable(full) {
			return full
		}
	}
	return ""
}

// binaryCandidates 根据当前可执行文件路径推导优先检查的 ai-memory 候选路径。
func binaryCandidates(exePath string) []string {
	if strings.TrimSpace(exePath) == "" {
		if p, err := os.Executable(); err == nil {
			exePath = p
		}
	}
	if strings.TrimSpace(exePath) == "" {
		return nil
	}
	clean := filepath.Clean(exePath)
	var out []string
	// 若当前二进制位于 .app 包内部，优先查找 <App>.app/Contents/Helpers/ai-memory
	if appRoot := findAppBundleRoot(clean); appRoot != "" {
		out = append(out, filepath.Join(appRoot, bundledRelativePath))
	}
	exeDir := filepath.Dir(clean)
	// 检查同级目录与上层 Helpers 目录
	out = append(out,
		filepath.Join(exeDir, binaryName),
		filepath.Join(exeDir, "..", "Helpers", binaryName),
	)
	return out
}

// findAppBundleRoot 向上查找包含给定路径的 .app 包根目录。
func findAppBundleRoot(path string) string {
	cur := path
	for {
		if strings.HasSuffix(cur, ".app") {
			return cur
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return ""
		}
		cur = parent
	}
}

// standardSearchPaths 返回补充常见开发者目录后的 PATH 搜索列表。
func standardSearchPaths() []string {
	home, _ := os.UserHomeDir()
	var dirs []string
	if home != "" {
		dirs = append(dirs,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".local", "share", "mise", "shims"),
		)
	}
	dirs = append(dirs, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin")
	if envPath := os.Getenv("PATH"); envPath != "" {
		dirs = append(dirs, filepath.SplitList(envPath)...)
	}
	seen := make(map[string]struct{}, len(dirs))
	out := make([]string, 0, len(dirs))
	for _, d := range dirs {
		if d == "" {
			continue
		}
		if _, ok := seen[d]; ok {
			continue
		}
		seen[d] = struct{}{}
		out = append(out, d)
	}
	return out
}

func isExecutable(path string) bool {
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	return info.Mode()&0o111 != 0
}

// CLIBackend 通过短命 ai-memory 子进程实现的记忆存储后端。
type CLIBackend struct {
	executable string
	location   Location
	timeout    time.Duration
}

// NewCLIBackend 创建基于 ai-memory 命令行的存储后端。
func NewCLIBackend(executable string, loc Location) *CLIBackend {
	return &CLIBackend{
		executable: executable,
		location:   loc,
		timeout:    defaultTimeout,
	}
}

// Executable 返回后端绑定的 ai-memory 可执行路径。
func (b *CLIBackend) Executable() string {
	return b.executable
}

// Location 返回后端绑定的数据库与独立 HOME 路径。
func (b *CLIBackend) Location() Location {
	return b.location
}

// List 列出指定命名空间的记忆。
func (b *CLIBackend) List(ctx context.Context, namespace string, limit int) ([]Record, error) {
	args := []string{"list", "--limit", strconv.Itoa(limit)}
	if namespace != "" {
		args = append(args, "--namespace="+namespace)
	}
	raw, err := b.run(ctx, args)
	if err != nil {
		return nil, err
	}
	var payload struct {
		Memories []rawRecord `json:"memories"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return []Record{}, nil
	}
	out := make([]Record, 0, len(payload.Memories))
	for _, item := range payload.Memories {
		if rec, ok := item.toRecord(); ok {
			out = append(out, rec)
		}
	}
	return out, nil
}

// Get 按 ID 获取单条记忆；ID 非法或未找到时返回 (nil, nil)。
func (b *CLIBackend) Get(ctx context.Context, id string) (*Record, error) {
	if !IsValidID(id) {
		return nil, nil
	}
	raw, err := b.run(ctx, []string{"get", id})
	if err != nil {
		// 不存在时命令行报错退出，视为找不到
		return nil, nil
	}
	var payload struct {
		Memory *rawRecord `json:"memory"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil || payload.Memory == nil {
		return nil, nil
	}
	rec, ok := payload.Memory.toRecord()
	if !ok {
		return nil, nil
	}
	return &rec, nil
}

// Save 保存一条新记忆（统一使用 --key=value 防止以「-」开头的内容被解析为选项）。
func (b *CLIBackend) Save(ctx context.Context, namespace, title, content string, tags []string, agentID string) (Record, error) {
	args := []string{
		"store",
		"--namespace=" + namespace,
		"--title=" + title,
		"--content=" + content,
		"--tier=" + saveTier,
		"--agent-id=" + agentID,
	}
	if len(tags) > 0 {
		args = append(args, "--tags="+strings.Join(tags, ","))
	}
	raw, err := b.run(ctx, args)
	if err != nil {
		return Record{}, err
	}
	var item rawRecord
	if err := json.Unmarshal(raw, &item); err != nil {
		return Record{}, &Error{Message: "记忆保存失败"}
	}
	rec, ok := item.toRecord()
	if !ok {
		return Record{}, &Error{Message: "记忆保存失败"}
	}
	return rec, nil
}

// Update 更新指定 ID 的记忆。
func (b *CLIBackend) Update(ctx context.Context, id string, title, content *string, tags *[]string) (Record, error) {
	if !IsValidID(id) {
		return Record{}, &Error{Message: fmt.Sprintf("找不到记忆 %s", id)}
	}
	args := []string{"update", id}
	if title != nil {
		args = append(args, "--title="+*title)
	}
	if content != nil {
		args = append(args, "--content="+*content)
	}
	if tags != nil {
		args = append(args, "--tags="+strings.Join(*tags, ","))
	}
	raw, err := b.run(ctx, args)
	if err != nil {
		return Record{}, err
	}
	var item rawRecord
	if err := json.Unmarshal(raw, &item); err != nil {
		return Record{}, &Error{Message: "记忆更新失败"}
	}
	rec, ok := item.toRecord()
	if !ok {
		return Record{}, &Error{Message: "记忆更新失败"}
	}
	return rec, nil
}

// Delete 删除指定 ID 的记忆。
func (b *CLIBackend) Delete(ctx context.Context, id string) error {
	if !IsValidID(id) {
		return &Error{Message: fmt.Sprintf("找不到记忆 %s", id)}
	}
	_, err := b.run(ctx, []string{"delete", id})
	return err
}

func (b *CLIBackend) run(ctx context.Context, args []string) ([]byte, error) {
	if strings.TrimSpace(b.executable) == "" {
		return nil, &Error{Message: "未找到 ai-memory 可执行文件"}
	}
	if b.location.Home != "" {
		_ = os.MkdirAll(b.location.Home, dirPerm)
	}
	if dbDir := filepath.Dir(b.location.Database); dbDir != "" && dbDir != "." {
		_ = os.MkdirAll(dbDir, dirPerm)
	}

	timeout := b.timeout
	if timeout <= 0 {
		timeout = defaultTimeout
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	fullArgs := append(append([]string(nil), args...), "--db="+b.location.Database, "--json")
	cmd := exec.CommandContext(runCtx, b.executable, fullArgs...)
	cmd.Env = replaceEnv(os.Environ(), "HOME", b.location.Home)

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if errors.Is(runCtx.Err(), context.DeadlineExceeded) {
			return nil, fmt.Errorf("ai-memory 执行超时（%v）", timeout)
		}
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if detail == "" {
			detail = err.Error()
		}
		return nil, fmt.Errorf("ai-memory 执行失败：%s", detail)
	}
	return stdout.Bytes(), nil
}

// replaceEnv 在环境变量列表中替换或追加指定键值，避免重复键。
func replaceEnv(base []string, key, value string) []string {
	prefix := key + "="
	out := make([]string, 0, len(base)+1)
	for _, item := range base {
		if strings.HasPrefix(item, prefix) {
			continue
		}
		out = append(out, item)
	}
	out = append(out, prefix+value)
	return out
}

// IsValidID 校验记忆 ID 仅包含字母、数字或连字符且不以「-」开头，防止被当作 CLI 选项。
func IsValidID(id string) bool {
	if id == "" || strings.HasPrefix(id, "-") {
		return false
	}
	for _, r := range id {
		if !(unicode.IsLetter(r) || unicode.IsDigit(r) || r == '-') {
			return false
		}
	}
	return true
}

type rawRecord struct {
	ID        string   `json:"id"`
	Namespace string   `json:"namespace"`
	Title     string   `json:"title"`
	Content   string   `json:"content"`
	Tags      []string `json:"tags"`
	UpdatedAt string   `json:"updated_at"`
	CreatedAt string   `json:"created_at"`
}

func (r rawRecord) toRecord() (Record, bool) {
	if r.ID == "" || r.Namespace == "" {
		return Record{}, false
	}
	updatedAt := r.UpdatedAt
	if updatedAt == "" {
		updatedAt = r.CreatedAt
	}
	tags := r.Tags
	if tags == nil {
		tags = []string{}
	}
	return Record{
		ID:        r.ID,
		Namespace: r.Namespace,
		Title:     r.Title,
		Content:   r.Content,
		Tags:      tags,
		UpdatedAt: updatedAt,
	}, true
}

// Client 面向 Bot 的带权限校验记忆客户端（等价 Swift BotMemory + AIMemoryCLI）。
type Client struct {
	backend  Backend
	location Location
	binary   string
	// projectAccess 项目记忆命名空间权限回调，nil 时所有项目命名空间一律拒绝。
	projectAccess ProjectAccessFunc
}

// NewClient 基于 ai-memory 命令行与标准目录布局构造记忆客户端。
func NewClient(executable string, loc Location) *Client {
	return &Client{
		backend:  NewCLIBackend(executable, loc),
		location: loc,
		binary:   executable,
	}
}

// NewClientWithBackend 使用自定义后端构造记忆客户端（便于单测注入内存后端）。
func NewClientWithBackend(backend Backend, loc Location) *Client {
	return &Client{
		backend:  backend,
		location: loc,
	}
}

// Available 返回当前是否具备可用的记忆后端（对 CLI 后端要求已定位到可执行文件）。
func (c *Client) Available() bool {
	if c == nil || c.backend == nil {
		return false
	}
	if cli, ok := c.backend.(*CLIBackend); ok {
		return strings.TrimSpace(cli.executable) != ""
	}
	return true
}

// Location 返回客户端配置的记忆库位置。
func (c *Client) Location() Location {
	return c.location
}

// BinaryPath 返回 ai-memory 可执行文件路径（若使用 CLI 后端）。
func (c *Client) BinaryPath() string {
	return c.binary
}

// Backend 返回底层可用的记忆存储后端；不可用时返回 nil。
func (c *Client) Backend() Backend {
	if !c.Available() {
		return nil
	}
	return c.backend
}

// SetProjectAccess 注入项目记忆命名空间的实时权限判定回调（引擎构造完成后设置一次）。
func (c *Client) SetProjectAccess(fn ProjectAccessFunc) {
	if c == nil {
		return
	}
	c.projectAccess = fn
}

// Search 按关键词搜索记忆：普通 Bot 查自己的与共享的；Lead 可指定任意 namespace 或 "all"。
func (c *Client) Search(ctx context.Context, caller protocol.Bot, query, namespace string, limit int) ([]Record, error) {
	return c.search(ctx, caller, query, namespace, "", limit)
}

// SearchWithDefaultScopes 在默认搜索范围（自己的与共享的）外额外附带项目命名空间，供项目会话默认搜索使用。
func (c *Client) SearchWithDefaultScopes(ctx context.Context, caller protocol.Bot, query, projectNamespace string, limit int) ([]Record, error) {
	return c.search(ctx, caller, query, "", projectNamespace, limit)
}

func (c *Client) search(ctx context.Context, caller protocol.Bot, query, namespace, extraProjectNamespace string, limit int) ([]Record, error) {
	terms := splitTerms(query)
	if len(terms) == 0 {
		return nil, &Error{Message: "缺少搜索词"}
	}
	if limit <= 0 {
		limit = DefaultLimit
	}
	scopes, err := c.readScopes(caller, namespace, extraProjectNamespace)
	if err != nil {
		return nil, err
	}
	var allRecords []Record
	for _, scope := range scopes {
		items, err := c.backend.List(ctx, scope, scanLimit)
		if err != nil {
			return nil, err
		}
		allRecords = append(allRecords, items...)
	}

	type scoredRecord struct {
		record Record
		score  int
	}
	scored := make([]scoredRecord, 0, len(allRecords))
	for _, rec := range allRecords {
		parts := make([]string, 0, 2+len(rec.Tags))
		parts = append(parts, rec.Title, rec.Content)
		parts = append(parts, rec.Tags...)
		haystack := strings.ToLower(strings.Join(parts, "\n"))
		score := 0
		for _, term := range terms {
			if strings.Contains(haystack, term) {
				score++
			}
		}
		if score > 0 {
			scored = append(scored, scoredRecord{record: rec, score: score})
		}
	}

	sort.SliceStable(scored, func(i, j int) bool {
		if scored[i].score != scored[j].score {
			return scored[i].score > scored[j].score
		}
		return scored[i].record.UpdatedAt > scored[j].record.UpdatedAt
	})

	if len(scored) > limit {
		scored = scored[:limit]
	}
	out := make([]Record, len(scored))
	for i, item := range scored {
		out[i] = item.record
	}
	return out, nil
}

// List 列出记忆：默认列自己的；普通 Bot 可列共享记忆与所属项目记忆，Lead 可列任意命名空间或 "all"。
func (c *Client) List(ctx context.Context, caller protocol.Bot, namespace string, limit int) ([]Record, error) {
	if limit <= 0 {
		limit = DefaultLimit
	}
	scope := strings.TrimSpace(namespace)
	if scope == "" {
		scope = caller.MemoryNamespace
	}
	if scope == AllNamespaces {
		if !caller.IsLead {
			return nil, &Error{Message: "只有 lead 能查看所有 Bot 的记忆"}
		}
		return c.backend.List(ctx, "", limit)
	}
	if err := c.checkReadable(caller, scope); err != nil {
		return nil, err
	}
	return c.backend.List(ctx, scope, limit)
}

// Save 写入一条记忆：默认写自己；只有 Lead 能写 shared 或其他 Bot 的命名空间，项目命名空间走项目权限回调。
func (c *Client) Save(ctx context.Context, caller protocol.Bot, title, content string, tags []string, namespace string) (Record, error) {
	scope := strings.TrimSpace(namespace)
	if scope == "" {
		scope = caller.MemoryNamespace
	}
	if err := c.checkWritable(caller, scope); err != nil {
		return Record{}, err
	}
	return c.backend.Save(ctx, scope, title, content, tags, caller.MemoryNamespace)
}

// Update 更新一条记忆：先读取目标所属命名空间并校验写权限。
func (c *Client) Update(ctx context.Context, caller protocol.Bot, id string, title, content *string, tags *[]string) (Record, error) {
	existing, err := c.requireExisting(ctx, id)
	if err != nil {
		return Record{}, err
	}
	if err := c.checkWritable(caller, existing.Namespace); err != nil {
		return Record{}, err
	}
	return c.backend.Update(ctx, id, title, content, tags)
}

// Delete 删除一条记忆：先读取目标所属命名空间并校验写权限。
func (c *Client) Delete(ctx context.Context, caller protocol.Bot, id string) error {
	existing, err := c.requireExisting(ctx, id)
	if err != nil {
		return err
	}
	if err := c.checkWritable(caller, existing.Namespace); err != nil {
		return err
	}
	return c.backend.Delete(ctx, id)
}

// ClearNamespace 清空指定 Bot 专属命名空间的全部记忆（永不触碰共享、项目与通配命名空间）。
func (c *Client) ClearNamespace(ctx context.Context, namespace string) (int, error) {
	if !c.Available() {
		return 0, nil
	}
	scope := strings.TrimSpace(namespace)
	if scope == "" || scope == SharedNamespace || scope == AllNamespaces || strings.HasPrefix(scope, protocol.ProjectMemoryNamespacePrefix) {
		return 0, nil
	}
	deleted := 0
	// 防御性记录已尝试删除的 ID，避免底层删除失败或模拟后端未移除记录时陷入死循环
	attempted := make(map[string]struct{})
	for {
		items, err := c.backend.List(ctx, scope, scanLimit)
		if err != nil {
			return deleted, err
		}
		batchDeleted := 0
		for _, item := range items {
			if item.Namespace != "" && item.Namespace != scope {
				continue
			}
			if _, seen := attempted[item.ID]; seen {
				continue
			}
			attempted[item.ID] = struct{}{}
			if err := c.backend.Delete(ctx, item.ID); err != nil {
				return deleted, err
			}
			deleted++
			batchDeleted++
		}
		if batchDeleted == 0 || len(items) < scanLimit {
			break
		}
	}
	return deleted, nil
}

func (c *Client) requireExisting(ctx context.Context, id string) (*Record, error) {
	rec, err := c.backend.Get(ctx, id)
	if err != nil {
		return nil, err
	}
	if rec == nil {
		return nil, &Error{Message: fmt.Sprintf("找不到记忆 %s", id)}
	}
	return rec, nil
}

func splitTerms(query string) []string {
	fields := strings.Fields(strings.ToLower(query))
	if len(fields) == 0 {
		return nil
	}
	return fields
}

// isProjectMemoryNamespace 判断命名空间是否为项目共享记忆命名空间（project-<id>）。
func isProjectMemoryNamespace(namespace string) bool {
	return strings.HasPrefix(namespace, protocol.ProjectMemoryNamespacePrefix)
}

func (c *Client) readScopes(caller protocol.Bot, namespace, extraProjectNamespace string) ([]string, error) {
	scope := strings.TrimSpace(namespace)
	if scope == "" {
		scopes := []string{caller.MemoryNamespace}
		if extra := strings.TrimSpace(extraProjectNamespace); extra != "" && c.canRead(caller, extra) {
			scopes = appendUniqueScope(scopes, extra)
		}
		scopes = appendUniqueScope(scopes, SharedNamespace)
		return scopes, nil
	}
	if scope == AllNamespaces {
		if !caller.IsLead {
			return nil, &Error{Message: "只有 lead 能搜索所有 Bot 的记忆"}
		}
		return []string{""}, nil
	}
	if err := c.checkReadable(caller, scope); err != nil {
		return nil, err
	}
	return []string{scope}, nil
}

// appendUniqueScope 将非空命名空间去重追加到搜索范围列表。
func appendUniqueScope(scopes []string, namespace string) []string {
	if namespace == "" {
		return scopes
	}
	for _, existing := range scopes {
		if existing == namespace {
			return scopes
		}
	}
	return append(scopes, namespace)
}

func (c *Client) canRead(caller protocol.Bot, namespace string) bool {
	return c.checkReadable(caller, namespace) == nil
}

func (c *Client) checkReadable(caller protocol.Bot, namespace string) error {
	if isProjectMemoryNamespace(namespace) {
		// 项目记忆一律由命名空间级回调判定，绝不落入全局 Lead 或“自己的命名空间”短路放行
		if c == nil || c.projectAccess == nil {
			return &Error{Message: "项目记忆不可读：未配置项目权限判定"}
		}
		if canRead, _ := c.projectAccess(caller, namespace); canRead {
			return nil
		}
		return &Error{Message: "无权查看该项目记忆：只有项目成员或 lead 可读"}
	}
	if caller.IsLead || namespace == caller.MemoryNamespace || namespace == SharedNamespace {
		return nil
	}
	return &Error{Message: fmt.Sprintf("只能查看自己（%s）与共享（%s）的记忆", caller.MemoryNamespace, SharedNamespace)}
}

func (c *Client) checkWritable(caller protocol.Bot, namespace string) error {
	if isProjectMemoryNamespace(namespace) {
		if c == nil || c.projectAccess == nil {
			return &Error{Message: "项目记忆不可写：未配置项目权限判定"}
		}
		canRead, canWrite := c.projectAccess(caller, namespace)
		if canWrite {
			return nil
		}
		if canRead {
			return &Error{Message: "项目记忆只读：归档或归档中的项目不可写"}
		}
		return &Error{Message: "无权修改该项目记忆：只有项目成员或 lead 可写"}
	}
	if caller.IsLead || namespace == caller.MemoryNamespace {
		return nil
	}
	if namespace == SharedNamespace {
		return &Error{Message: "共享记忆只有 lead 能写：通用的事实请告诉 lead，由它整理进共享记忆"}
	}
	return &Error{Message: fmt.Sprintf("只能修改自己（%s）的记忆", caller.MemoryNamespace)}
}
