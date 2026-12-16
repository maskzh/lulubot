package store

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// ArtifactStore 相关文件名与限额常量。
const (
	// ArtifactEntryFileName Artifact 默认入口 HTML 文件名。
	ArtifactEntryFileName = "index.html"
	// ArtifactMetaFileName Artifact 元数据文件名。
	ArtifactMetaFileName = "meta.json"
	// ArtifactMaxIDLength Artifact ID 允许的最大长度。
	ArtifactMaxIDLength = 64
	// ArtifactMaxPublishBytes 单次发布允许的最大总字节数（20 MiB）。
	ArtifactMaxPublishBytes = 20 * 1024 * 1024
	// ArtifactMaxFileCount 单次发布允许的最大文件数量。
	ArtifactMaxFileCount = 200
	// ArtifactMaxReadTextBytes 读取 Artifact 文本时的默认字节上限（64 KiB）。
	ArtifactMaxReadTextBytes = 64 * 1024
	// artifactRandomSuffixBytes 自动生成 ID 时附带的随机字节数（3 字节 = 6 位十六进制）。
	artifactRandomSuffixBytes = 3
)

// ArtifactStore 错误哨兵定义。
var (
	// ErrInvalidArtifactID Artifact ID 不符合小写字母、数字和连字符规则。
	ErrInvalidArtifactID = errors.New("Artifact ID 不合法")
	// ErrInvalidArtifactPath Artifact 相对路径存在越界或非法字符。
	ErrInvalidArtifactPath = errors.New("Artifact 资源路径不合法")
	// ErrMissingEntryFile 发布内容缺少入口页面 index.html。
	ErrMissingEntryFile = errors.New("发布 Artifact 必须包含入口页面 index.html")
	// ErrArtifactNotFound 目标 Artifact 或资源文件不存在。
	ErrArtifactNotFound = errors.New("找不到 Artifact")
	// ErrArtifactVersionNotFound 目标 Artifact 的指定版本不存在。
	ErrArtifactVersionNotFound = errors.New("Artifact 版本不存在")
	// ErrArtifactLimitExceeded 发布文件数量或总体积超过限额。
	ErrArtifactLimitExceeded = errors.New("Artifact 发布超过大小或文件数上限")
)

// ArtifactStore 管理 <root>/artifacts/<id>/meta.json 与 v<N>/ 静态网页作品目录。
type ArtifactStore struct {
	artifactsDir string
}

// NewArtifactStore 创建指向 <rootDir>/artifacts 的 ArtifactStore。
func NewArtifactStore(rootDir string) *ArtifactStore {
	return &ArtifactStore{
		artifactsDir: filepath.Join(rootDir, "artifacts"),
	}
}

// Dir 返回 artifacts 根目录路径。
func (a *ArtifactStore) Dir() string {
	return a.artifactsDir
}

// IsValidArtifactID 校验 Artifact ID：长度 1..64，仅含 ASCII 小写字母、数字与连字符，以字母或数字开头。
func IsValidArtifactID(id string) bool {
	if len(id) == 0 || len(id) > ArtifactMaxIDLength {
		return false
	}
	first := id[0]
	if !((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9')) {
		return false
	}
	for i := 0; i < len(id); i++ {
		ch := id[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-') {
			return false
		}
	}
	return true
}

// IsSafeRelativePath 校验相对资源路径：禁止空串、绝对路径、反斜杠、空字节以及空段/./..穿越。
func IsSafeRelativePath(rel string) bool {
	if rel == "" || strings.HasPrefix(rel, "/") || strings.Contains(rel, "\\") || strings.ContainsRune(rel, '\x00') {
		return false
	}
	segments := strings.Split(rel, "/")
	if len(segments) == 0 {
		return false
	}
	for _, seg := range segments {
		if seg == "" || seg == "." || seg == ".." {
			return false
		}
	}
	return true
}

// ArtifactMIMEType 按文件扩展名返回与 Swift ArtifactStore 完全一致的 Content-Type。
func ArtifactMIMEType(path string) string {
	switch strings.ToLower(strings.TrimPrefix(filepath.Ext(path), ".")) {
	case "html", "htm":
		return "text/html; charset=utf-8"
	case "css":
		return "text/css; charset=utf-8"
	case "js", "mjs":
		return "application/javascript; charset=utf-8"
	case "json":
		return "application/json; charset=utf-8"
	case "svg":
		return "image/svg+xml"
	case "png":
		return "image/png"
	case "jpg", "jpeg":
		return "image/jpeg"
	case "webp":
		return "image/webp"
	case "gif":
		return "image/gif"
	case "ico":
		return "image/x-icon"
	case "woff2":
		return "font/woff2"
	case "woff":
		return "font/woff"
	case "ttf":
		return "font/ttf"
	case "txt":
		return "text/plain; charset=utf-8"
	case "md":
		return "text/markdown; charset=utf-8"
	case "wasm":
		return "application/wasm"
	default:
		return "application/octet-stream"
	}
}

func (a *ArtifactStore) artifactDir(id string) string {
	return filepath.Join(a.artifactsDir, id)
}

func (a *ArtifactStore) metaPath(id string) string {
	return filepath.Join(a.artifactDir(id), ArtifactMetaFileName)
}

func (a *ArtifactStore) versionDir(id string, version int) string {
	return filepath.Join(a.artifactDir(id), fmt.Sprintf("v%d", version))
}

// PublishParams 发布 Artifact 所需参数。
type PublishParams struct {
	ID          string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	HTML        *string
	Files       map[string][]byte
}

// Publish 发布新 Artifact 或为已有 Artifact 递增写入下一版本目录 v<N>/。
func (a *ArtifactStore) Publish(params PublishParams) (protocol.ArtifactMeta, error) {
	title := strings.TrimSpace(params.Title)
	if title == "" {
		title = "Untitled Artifact"
	}
	id := strings.ToLower(strings.TrimSpace(params.ID))
	if id != "" {
		if !IsValidArtifactID(id) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactID, params.ID)
		}
	} else {
		id = generateArtifactID(title)
	}

	payload := make(map[string][]byte, len(params.Files)+1)
	for rel, data := range params.Files {
		if !IsSafeRelativePath(rel) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, rel)
		}
		payload[rel] = data
	}
	if params.HTML != nil {
		payload[ArtifactEntryFileName] = []byte(*params.HTML)
	}
	if _, hasEntry := payload[ArtifactEntryFileName]; !hasEntry {
		return protocol.ArtifactMeta{}, ErrMissingEntryFile
	}
	if len(payload) > ArtifactMaxFileCount {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：文件数量超过 %d", ErrArtifactLimitExceeded, ArtifactMaxFileCount)
	}
	totalBytes := 0
	for _, data := range payload {
		totalBytes += len(data)
	}
	if totalBytes > ArtifactMaxPublishBytes {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：总体积超过上限", ErrArtifactLimitExceeded)
	}

	var existing *protocol.ArtifactMeta
	if loaded, err := a.LoadMeta(id); err == nil {
		existing = &loaded
	}
	nextVersion := 1
	if existing != nil {
		nextVersion = existing.CurrentVersion + 1
	}
	targetDir := a.versionDir(id, nextVersion)
	if err := os.MkdirAll(targetDir, dirPerm); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	for rel, data := range payload {
		filePath := filepath.Join(targetDir, filepath.FromSlash(rel))
		if err := util.WriteFileAtomic(filePath, data, filePerm); err != nil {
			return protocol.ArtifactMeta{}, err
		}
	}

	now := protocol.NowTimestamp()
	versionInfo := protocol.ArtifactVersion{
		Version:    nextVersion,
		CreatedAt:  now,
		EntryFile:  ArtifactEntryFileName,
		FileCount:  len(payload),
		TotalBytes: totalBytes,
	}
	meta := protocol.ArtifactMeta{
		ID:             id,
		Title:          title,
		Description:    params.Description,
		BotID:          params.BotID,
		BotName:        params.BotName,
		CurrentVersion: nextVersion,
		Versions:       []protocol.ArtifactVersion{versionInfo},
		CreatedAt:      now,
		UpdatedAt:      now,
	}
	if existing != nil {
		if meta.Description == nil {
			meta.Description = existing.Description
		}
		if meta.BotID == nil {
			meta.BotID = existing.BotID
		}
		if meta.BotName == nil {
			meta.BotName = existing.BotName
		}
		meta.Versions = append(append([]protocol.ArtifactVersion{}, existing.Versions...), versionInfo)
		meta.CreatedAt = existing.CreatedAt
	}
	if err := writeJSONAtomic(a.metaPath(id), meta, false); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	return meta, nil
}

// LoadMeta 读取指定 Artifact 的 meta.json。
func (a *ArtifactStore) LoadMeta(id string) (protocol.ArtifactMeta, error) {
	if !IsValidArtifactID(id) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	data, err := os.ReadFile(a.metaPath(id))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return protocol.ArtifactMeta{}, err
	}
	var meta protocol.ArtifactMeta
	if err := json.Unmarshal(data, &meta); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	return meta, nil
}

// List 列出全部或指定 Bot 的 Artifact 元数据（按更新时间倒序）。
func (a *ArtifactStore) List(botID string) []protocol.ArtifactMeta {
	entries, err := os.ReadDir(a.artifactsDir)
	if err != nil {
		return []protocol.ArtifactMeta{}
	}
	items := make([]protocol.ArtifactMeta, 0, len(entries))
	for _, entry := range entries {
		id := entry.Name()
		if strings.HasPrefix(id, ".") || !IsValidArtifactID(id) {
			continue
		}
		meta, err := a.LoadMeta(id)
		if err != nil {
			continue
		}
		if botID != "" && (meta.BotID == nil || *meta.BotID != botID) {
			continue
		}
		items = append(items, meta)
	}
	sort.Slice(items, func(i, j int) bool {
		return items[i].UpdatedAt.After(items[j].UpdatedAt.Time)
	})
	return items
}

// ListFiles 列出指定 Artifact 版本目录下的全部安全相对文件路径。
func (a *ArtifactStore) ListFiles(id string, version *int) ([]string, error) {
	meta, err := a.LoadMeta(id)
	if err != nil {
		return nil, err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	dir := a.versionDir(id, resolvedVersion)
	realRoot, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, resolvedVersion)
	}
	prefix := realRoot
	if !strings.HasSuffix(prefix, string(filepath.Separator)) {
		prefix += string(filepath.Separator)
	}
	paths := make([]string, 0)
	err = filepath.WalkDir(dir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if strings.HasPrefix(d.Name(), ".") && p != dir {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		realPath, err := filepath.EvalSymlinks(p)
		if err != nil || !strings.HasPrefix(realPath, prefix) {
			return nil
		}
		info, err := os.Stat(realPath)
		if err != nil || !info.Mode().IsRegular() {
			return nil
		}
		rel := filepath.ToSlash(strings.TrimPrefix(realPath, prefix))
		if IsSafeRelativePath(rel) {
			paths = append(paths, rel)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(paths)
	return paths, nil
}

// ResolveFile 解析待响应的静态文件绝对路径与 MIME 类型，严格防止路径穿越和软链逃逸。
func (a *ArtifactStore) ResolveFile(id string, version *int, relativePath string) (string, string, error) {
	meta, err := a.LoadMeta(id)
	if err != nil {
		return "", "", err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	dir := a.versionDir(id, resolvedVersion)
	if _, err := os.Stat(dir); err != nil {
		return "", "", fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, resolvedVersion)
	}
	targetRel := relativePath
	if targetRel == "" {
		targetRel = ArtifactEntryFileName
	}
	if !IsSafeRelativePath(targetRel) {
		return "", "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, targetRel)
	}

	realRoot, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", "", fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, resolvedVersion)
	}
	rootPrefix := realRoot
	if !strings.HasSuffix(rootPrefix, string(filepath.Separator)) {
		rootPrefix += string(filepath.Separator)
	}
	candidate := filepath.Join(dir, filepath.FromSlash(targetRel))
	realTarget, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", "", fmt.Errorf("%w：%s/v%d/%s", ErrArtifactNotFound, id, resolvedVersion, targetRel)
		}
		return "", "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, targetRel)
	}
	if !strings.HasPrefix(realTarget, rootPrefix) {
		return "", "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, targetRel)
	}
	info, err := os.Stat(realTarget)
	if err != nil || info.IsDir() {
		return "", "", fmt.Errorf("%w：%s/v%d/%s", ErrArtifactNotFound, id, resolvedVersion, targetRel)
	}
	return realTarget, ArtifactMIMEType(targetRel), nil
}

// ReadFileText 读取指定 Artifact 文件的文本内容，超过 maxBytes 时截断并标注 truncated。
func (a *ArtifactStore) ReadFileText(id string, version *int, relativePath string, maxBytes int) (string, bool, error) {
	if maxBytes <= 0 {
		maxBytes = ArtifactMaxReadTextBytes
	}
	filePath, _, err := a.ResolveFile(id, version, relativePath)
	if err != nil {
		return "", false, err
	}
	data, err := os.ReadFile(filePath)
	if err != nil {
		return "", false, err
	}
	if len(data) > maxBytes {
		return string(data[:maxBytes]), true, nil
	}
	return string(data), false, nil
}

// Delete 删除指定 Artifact 目录。
func (a *ArtifactStore) Delete(id string) error {
	if !IsValidArtifactID(id) {
		return fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	dir := a.artifactDir(id)
	if !fileExists(dir) {
		return fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
	}
	return os.RemoveAll(dir)
}

func generateArtifactID(title string) string {
	var b strings.Builder
	prevDash := false
	for _, r := range strings.ToLower(title) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			prevDash = false
		} else if !prevDash && b.Len() > 0 {
			b.WriteByte('-')
			prevDash = true
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		slug = "artifact"
	}
	var suffixBytes [artifactRandomSuffixBytes]byte
	_, _ = rand.Read(suffixBytes[:])
	combined := slug + "-" + hex.EncodeToString(suffixBytes[:])
	if len(combined) > ArtifactMaxIDLength {
		combined = strings.TrimRight(combined[:ArtifactMaxIDLength], "-")
	}
	return combined
}
