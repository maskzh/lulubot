package store

import (
	"crypto/rand"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 生成内容库相关文件名与限额常量。
const (
	// GeneratedContentEntryFileName 网页内容默认入口 HTML 文件名。
	GeneratedContentEntryFileName = "index.html"
	// GeneratedContentMetaFileName 内容元数据文件名。
	GeneratedContentMetaFileName = "meta.json"
	// GeneratedContentMaxIDLength 内容 ID 允许的最大长度。
	GeneratedContentMaxIDLength = 64
	// GeneratedContentMaxPublishBytes 单次发布网页内容允许的最大总字节数（20 MiB）。
	GeneratedContentMaxPublishBytes = 20 * 1024 * 1024
	// GeneratedContentMaxMediaBytes 单次创建媒体（或扩展类型）内容允许的最大总字节数（200 MiB）。
	GeneratedContentMaxMediaBytes = 200 << 20
	// GeneratedContentMaxFileCount 单次发布允许的最大文件数量。
	GeneratedContentMaxFileCount = 200
	// GeneratedContentMaxReadTextBytes 读取内容文本时的默认字节上限（64 KiB）。
	GeneratedContentMaxReadTextBytes = 64 * 1024
	// GeneratedContentDirName 统一生成内容库子目录名。
	GeneratedContentDirName = "generated-content"
	// LegacyArtifactsDirName 旧版网页作品目录名（启动时迁移到 GeneratedContentDirName）。
	LegacyArtifactsDirName = "artifacts"
	// MagpieLegacyOutputDirName 旧版 Magpie 输出子目录名（迁移导入后保留原文件）。
	MagpieLegacyOutputDirName = "magpie"
	// generatedContentRandomSuffixBytes 自动生成 ID 时附带的随机字节数（3 字节 = 6 位十六进制）。
	generatedContentRandomSuffixBytes = 3
	// mediaIDTimeFormat 媒体内容 ID 使用的时间段格式。
	mediaIDTimeFormat = "20060102-150405"
	// mediaIDPrefixMaxLength 扩展类型 ID 前缀的最大长度。
	mediaIDPrefixMaxLength = 12
	// legacyImportIDHashBytes 迁移导入内容 ID 截取的哈希字节数（6 字节 = 12 位十六进制）。
	legacyImportIDHashBytes = 6
)

// 生成内容存储错误哨兵定义。
var (
	// ErrInvalidGeneratedContentID 内容 ID 不符合小写字母、数字和连字符规则。
	ErrInvalidGeneratedContentID = errors.New("生成内容 ID 不合法")
	// ErrInvalidGeneratedContentPath 内容相对路径存在越界或非法字符。
	ErrInvalidGeneratedContentPath = errors.New("生成内容资源路径不合法")
	// ErrInvalidGeneratedContentKind 内容类型标识不符合安全规则。
	ErrInvalidGeneratedContentKind = errors.New("生成内容类型不合法")
	// ErrMissingGeneratedContentEntryFile 发布网页内容缺少入口页面 index.html。
	ErrMissingGeneratedContentEntryFile = errors.New("发布网页必须包含入口页面 index.html")
	// ErrMissingGeneratedContentFile 创建内容缺少载荷文件。
	ErrMissingGeneratedContentFile = errors.New("生成内容缺少文件")
	// ErrGeneratedContentNotFound 目标内容或资源文件不存在。
	ErrGeneratedContentNotFound = errors.New("找不到生成内容")
	// ErrGeneratedContentVersionNotFound 目标内容的指定版本不存在。
	ErrGeneratedContentVersionNotFound = errors.New("生成内容版本不存在")
	// ErrGeneratedContentLimitExceeded 发布文件数量或总体积超过限额。
	ErrGeneratedContentLimitExceeded = errors.New("生成内容超过大小或文件数上限")
	// ErrGeneratedContentExists 指定 ID 的内容已存在且未要求追加新版本。
	ErrGeneratedContentExists = errors.New("生成内容已存在")
)

// legacyMigrateMu 串行化旧版 artifacts/ 目录到 generated-content/ 的幂等迁移，避免并发读写重命名冲突。
var legacyMigrateMu sync.Mutex

// GeneratedContentStore 管理 <root>/generated-content/<id>/meta.json 与 v<N>/ 生成内容目录（网页 / 图片 / 视频及扩展类型）。
type GeneratedContentStore struct {
	rootDir             string
	generatedContentDir string
	legacyArtifactsDir  string
}

// NewGeneratedContentStore 创建指向 <rootDir>/generated-content 的统一生成内容存储。
func NewGeneratedContentStore(rootDir string) *GeneratedContentStore {
	return &GeneratedContentStore{
		rootDir:             rootDir,
		generatedContentDir: filepath.Join(rootDir, GeneratedContentDirName),
		legacyArtifactsDir:  filepath.Join(rootDir, LegacyArtifactsDirName),
	}
}

// Dir 返回生成内容库根目录路径（<root>/generated-content）。
func (c *GeneratedContentStore) Dir() string {
	return c.generatedContentDir
}

// LegacyDir 返回旧版网页作品目录路径（<root>/artifacts）。
func (c *GeneratedContentStore) LegacyDir() string {
	return c.legacyArtifactsDir
}

// IsValidGeneratedContentID 校验内容 ID：长度 1..64，仅含 ASCII 小写字母、数字与连字符，以字母或数字开头。
func IsValidGeneratedContentID(id string) bool {
	if len(id) == 0 || len(id) > GeneratedContentMaxIDLength {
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

// GeneratedContentMIMEType 按文件扩展名返回 Content-Type（与 Swift 客户端映射保持一致）。
func GeneratedContentMIMEType(path string) string {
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
	case "avif":
		return "image/avif"
	case "bmp":
		return "image/bmp"
	case "heic", "heif":
		return "image/heic"
	case "woff2":
		return "font/woff2"
	case "woff":
		return "font/woff"
	case "ttf":
		return "font/ttf"
	case "otf":
		return "font/otf"
	case "txt":
		return "text/plain; charset=utf-8"
	case "md":
		return "text/markdown; charset=utf-8"
	case "wasm":
		return "application/wasm"
	case "mp4", "m4v":
		return "video/mp4"
	case "webm":
		return "video/webm"
	case "mov":
		return "video/quicktime"
	case "mp3":
		return "audio/mpeg"
	case "m4a":
		return "audio/mp4"
	case "wav":
		return "audio/wav"
	case "ogg", "oga":
		return "audio/ogg"
	case "aac":
		return "audio/aac"
	case "flac":
		return "audio/flac"
	case "pdf":
		return "application/pdf"
	default:
		return "application/octet-stream"
	}
}

func (c *GeneratedContentStore) contentPath(id string) string {
	return filepath.Join(c.generatedContentDir, id)
}

func (c *GeneratedContentStore) legacyPath(id string) string {
	return filepath.Join(c.legacyArtifactsDir, id)
}

func (c *GeneratedContentStore) metaPath(id string) string {
	return filepath.Join(c.contentPath(id), GeneratedContentMetaFileName)
}

func (c *GeneratedContentStore) versionDir(id string, version int) string {
	return filepath.Join(c.contentPath(id), fmt.Sprintf("v%d", version))
}

// GeneratedContentPublishParams 发布网页内容所需参数。
type GeneratedContentPublishParams struct {
	ID          string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	HTML        *string
	Files       map[string][]byte
}

// GeneratedContentCreateParams 泛化的生成内容创建参数：按 kind 创建任意类型内容，网页可追加新版本。
type GeneratedContentCreateParams struct {
	Kind          string
	ID            string
	Title         string
	Description   *string
	BotID         *string
	BotName       *string
	Source        *protocol.GeneratedContentSource
	Files         map[string][]byte
	EntryFile     string
	MimeType      *string
	Width         *int
	Height        *int
	DurationMs    *int
	AppendVersion bool
}

// GeneratedContentMediaParams 单文件媒体内容创建参数（v1 单个文件）。
type GeneratedContentMediaParams struct {
	Data        []byte
	Extension   string
	MimeType    string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	Source      *protocol.GeneratedContentSource
	Width       *int
	Height      *int
	DurationMs  *int
}

// Publish 发布新网页内容或为已有网页内容递增写入下一版本目录 v<N>/。
func (c *GeneratedContentStore) PublishGeneratedContent(params GeneratedContentPublishParams) (protocol.GeneratedContentMeta, error) {
	payload := make(map[string][]byte, len(params.Files)+1)
	for rel, data := range params.Files {
		payload[rel] = data
	}
	if params.HTML != nil {
		payload[GeneratedContentEntryFileName] = []byte(*params.HTML)
	}
	return c.CreateGeneratedContent(GeneratedContentCreateParams{
		Kind:          protocol.GeneratedContentKindWeb,
		ID:            params.ID,
		Title:         params.Title,
		Description:   params.Description,
		BotID:         params.BotID,
		BotName:       params.BotName,
		Files:         payload,
		EntryFile:     GeneratedContentEntryFileName,
		AppendVersion: true,
	})
}

// CreateSingleFile 按任意 kind 创建单文件内容（固定 v1，每次生成都是新内容）。
func (c *GeneratedContentStore) CreateSingleFile(kind string, params GeneratedContentMediaParams) (protocol.GeneratedContentMeta, error) {
	normalizedKind := strings.ToLower(strings.TrimSpace(kind))
	if !protocol.IsValidGeneratedContentKind(normalizedKind) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentKind, kind)
	}
	ext := normalizeExtension(params.Extension)
	if ext == "" {
		ext = extensionForMIME(params.MimeType)
	}
	fileName := "content" + ext
	var mimePtr *string
	mimeType := strings.TrimSpace(params.MimeType)
	if mimeType == "" {
		mimeType = GeneratedContentMIMEType(fileName)
	}
	if mimeType != "" {
		mime := mimeType
		mimePtr = &mime
	}
	return c.CreateGeneratedContent(GeneratedContentCreateParams{
		Kind:        normalizedKind,
		Title:       params.Title,
		Description: params.Description,
		BotID:       params.BotID,
		BotName:     params.BotName,
		Source:      params.Source,
		Files:       map[string][]byte{fileName: params.Data},
		EntryFile:   fileName,
		MimeType:    mimePtr,
		Width:       params.Width,
		Height:      params.Height,
		DurationMs:  params.DurationMs,
	})
}

// CreateGeneratedContent 按 kind 创建生成内容或为已有网页内容追加版本；图片/视频等非网页类型固定 v1 且每次生成新建内容。
func (c *GeneratedContentStore) CreateGeneratedContent(params GeneratedContentCreateParams) (protocol.GeneratedContentMeta, error) {
	kind := strings.ToLower(strings.TrimSpace(params.Kind))
	if kind == "" {
		kind = protocol.GeneratedContentKindWeb
	}
	if !protocol.IsValidGeneratedContentKind(kind) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentKind, params.Kind)
	}

	title := strings.TrimSpace(params.Title)
	if title == "" {
		if kind == protocol.GeneratedContentKindWeb {
			title = "未命名网页"
		} else {
			title = "未命名生成内容"
		}
	}

	id := strings.ToLower(strings.TrimSpace(params.ID))
	if id != "" {
		if !IsValidGeneratedContentID(id) {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentID, params.ID)
		}
	} else {
		id = generateGeneratedContentID(kind, title)
	}

	payload := make(map[string][]byte, len(params.Files))
	for rel, data := range params.Files {
		if !IsSafeRelativePath(rel) {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentPath, rel)
		}
		payload[rel] = data
	}
	if len(payload) == 0 {
		if kind == protocol.GeneratedContentKindWeb {
			return protocol.GeneratedContentMeta{}, ErrMissingGeneratedContentEntryFile
		}
		return protocol.GeneratedContentMeta{}, ErrMissingGeneratedContentFile
	}

	entryFile := strings.TrimSpace(params.EntryFile)
	if entryFile == "" {
		if kind == protocol.GeneratedContentKindWeb {
			entryFile = GeneratedContentEntryFileName
		} else if len(payload) == 1 {
			for rel := range payload {
				entryFile = rel
			}
		}
	}
	if entryFile == "" {
		return protocol.GeneratedContentMeta{}, ErrMissingGeneratedContentEntryFile
	}
	if !IsSafeRelativePath(entryFile) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentPath, entryFile)
	}
	if _, ok := payload[entryFile]; !ok {
		if kind == protocol.GeneratedContentKindWeb {
			return protocol.GeneratedContentMeta{}, ErrMissingGeneratedContentEntryFile
		}
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrMissingGeneratedContentFile, entryFile)
	}
	if len(payload) > GeneratedContentMaxFileCount {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：文件数量超过 %d", ErrGeneratedContentLimitExceeded, GeneratedContentMaxFileCount)
	}
	totalBytes := 0
	for _, data := range payload {
		totalBytes += len(data)
	}
	maxBytes := GeneratedContentMaxMediaBytes
	if kind == protocol.GeneratedContentKindWeb {
		maxBytes = GeneratedContentMaxPublishBytes
	}
	if totalBytes > maxBytes {
		if kind == protocol.GeneratedContentKindWeb {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：总体积超过上限", ErrGeneratedContentLimitExceeded)
		}
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：总体积超过上限", ErrGeneratedContentLimitExceeded)
	}

	var existing *protocol.GeneratedContentMeta
	if loaded, err := c.LoadMeta(id); err == nil {
		existing = &loaded
	}
	if existing != nil {
		if existing.Kind != "" && existing.Kind != kind {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s 已存在为 %s 类型", ErrInvalidGeneratedContentKind, id, existing.Kind)
		}
		if !params.AppendVersion {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrGeneratedContentExists, id)
		}
	}
	nextVersion := 1
	if existing != nil && params.AppendVersion {
		nextVersion = existing.CurrentVersion + 1
	}
	targetDir := c.versionDir(id, nextVersion)
	if err := os.MkdirAll(targetDir, dirPerm); err != nil {
		return protocol.GeneratedContentMeta{}, err
	}
	for rel, data := range payload {
		filePath := filepath.Join(targetDir, filepath.FromSlash(rel))
		if err := util.WriteFileAtomic(filePath, data, filePerm); err != nil {
			return protocol.GeneratedContentMeta{}, err
		}
	}

	now := protocol.NowTimestamp()
	mimePtr := params.MimeType
	if mimePtr == nil || strings.TrimSpace(*mimePtr) == "" {
		detected := GeneratedContentMIMEType(entryFile)
		mimePtr = &detected
	}
	versionInfo := protocol.GeneratedContentVersion{
		Version:    nextVersion,
		CreatedAt:  now,
		EntryFile:  entryFile,
		FileCount:  len(payload),
		TotalBytes: totalBytes,
		MimeType:   mimePtr,
		Width:      params.Width,
		Height:     params.Height,
		DurationMs: params.DurationMs,
	}
	meta := protocol.GeneratedContentMeta{
		ID:             id,
		Kind:           kind,
		Title:          title,
		Description:    params.Description,
		BotID:          params.BotID,
		BotName:        params.BotName,
		Source:         params.Source,
		CurrentVersion: nextVersion,
		Versions:       []protocol.GeneratedContentVersion{versionInfo},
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
		if meta.Source == nil {
			meta.Source = existing.Source
		}
		meta.Versions = append(append([]protocol.GeneratedContentVersion{}, existing.Versions...), versionInfo)
		meta.CreatedAt = existing.CreatedAt
	}
	if err := writeJSONAtomic(c.metaPath(id), meta, false); err != nil {
		return protocol.GeneratedContentMeta{}, err
	}
	return meta, nil
}

// LoadMeta 读取指定内容的 meta.json（旧版缺少 kind 按网页处理；首次访问时按需迁移旧版目录）。
func (c *GeneratedContentStore) LoadMeta(id string) (protocol.GeneratedContentMeta, error) {
	if !IsValidGeneratedContentID(id) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentID, id)
	}
	c.ensureLegacyMigrated(id)
	data, err := os.ReadFile(c.metaPath(id))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrGeneratedContentNotFound, id)
		}
		return protocol.GeneratedContentMeta{}, err
	}
	var meta protocol.GeneratedContentMeta
	if err := json.Unmarshal(data, &meta); err != nil {
		return protocol.GeneratedContentMeta{}, err
	}
	return meta, nil
}

// List 列出全部或指定 Bot 的生成内容元数据（按更新时间倒序，覆盖所有 kind）。
func (c *GeneratedContentStore) List(botID string) []protocol.GeneratedContentMeta {
	c.migrateAllLegacyDirs()
	entries, err := os.ReadDir(c.generatedContentDir)
	if err != nil {
		return []protocol.GeneratedContentMeta{}
	}
	items := make([]protocol.GeneratedContentMeta, 0, len(entries))
	for _, entry := range entries {
		id := entry.Name()
		if strings.HasPrefix(id, ".") || !IsValidGeneratedContentID(id) {
			continue
		}
		meta, err := c.LoadMeta(id)
		if err != nil {
			continue
		}
		if botID != "" && (meta.BotID == nil || *meta.BotID != botID) {
			continue
		}
		items = append(items, meta)
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].UpdatedAt.Time.Equal(items[j].UpdatedAt.Time) {
			return items[i].ID < items[j].ID
		}
		return items[i].UpdatedAt.Time.After(items[j].UpdatedAt.Time)
	})
	return items
}

// ListFiles 列出指定内容版本目录下的全部安全相对文件路径。
func (c *GeneratedContentStore) ListFiles(id string, version *int) ([]string, error) {
	meta, err := c.LoadMeta(id)
	if err != nil {
		return nil, err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	dir := c.versionDir(id, resolvedVersion)
	realRoot, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, fmt.Errorf("%w：%s v%d", ErrGeneratedContentVersionNotFound, id, resolvedVersion)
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

// ResolveFile 解析待响应的文件绝对路径与 MIME 类型，严格防止路径穿越和软链逃逸。
func (c *GeneratedContentStore) ResolveFile(id string, version *int, relativePath string) (string, string, error) {
	meta, err := c.LoadMeta(id)
	if err != nil {
		return "", "", err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	dir := c.versionDir(id, resolvedVersion)
	if _, err := os.Stat(dir); err != nil {
		return "", "", fmt.Errorf("%w：%s v%d", ErrGeneratedContentVersionNotFound, id, resolvedVersion)
	}
	targetRel := relativePath
	entryFile, entryMime := generatedContentEntryInfo(meta, resolvedVersion)
	if targetRel == "" {
		targetRel = entryFile
		if targetRel == "" {
			targetRel = GeneratedContentEntryFileName
		}
	}
	if !IsSafeRelativePath(targetRel) {
		return "", "", fmt.Errorf("%w：%s", ErrInvalidGeneratedContentPath, targetRel)
	}

	realRoot, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", "", fmt.Errorf("%w：%s v%d", ErrGeneratedContentVersionNotFound, id, resolvedVersion)
	}
	rootPrefix := realRoot
	if !strings.HasSuffix(rootPrefix, string(filepath.Separator)) {
		rootPrefix += string(filepath.Separator)
	}
	candidate := filepath.Join(dir, filepath.FromSlash(targetRel))
	realTarget, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", "", fmt.Errorf("%w：%s/v%d/%s", ErrGeneratedContentNotFound, id, resolvedVersion, targetRel)
		}
		return "", "", fmt.Errorf("%w：%s", ErrInvalidGeneratedContentPath, targetRel)
	}
	if !strings.HasPrefix(realTarget, rootPrefix) {
		return "", "", fmt.Errorf("%w：%s", ErrInvalidGeneratedContentPath, targetRel)
	}
	info, err := os.Stat(realTarget)
	if err != nil || info.IsDir() {
		return "", "", fmt.Errorf("%w：%s/v%d/%s", ErrGeneratedContentNotFound, id, resolvedVersion, targetRel)
	}
	mimeType := GeneratedContentMIMEType(targetRel)
	if targetRel == entryFile && entryMime != "" {
		mimeType = entryMime
	}
	return realTarget, mimeType, nil
}

// generatedContentEntryInfo 返回指定内容版本的入口文件与 MIME 类型。
func generatedContentEntryInfo(meta protocol.GeneratedContentMeta, version int) (string, string) {
	for _, v := range meta.Versions {
		if v.Version == version {
			mime := ""
			if v.MimeType != nil {
				mime = *v.MimeType
			}
			return v.EntryFile, mime
		}
	}
	return "", ""
}

// ReadFileText 读取指定内容文件的文本内容，超过 maxBytes 时截断并标注 truncated。
func (c *GeneratedContentStore) ReadFileText(id string, version *int, relativePath string, maxBytes int) (string, bool, error) {
	if maxBytes <= 0 {
		maxBytes = GeneratedContentMaxReadTextBytes
	}
	filePath, _, err := c.ResolveFile(id, version, relativePath)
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

// Delete 删除指定内容目录（含全部版本）。
func (c *GeneratedContentStore) Delete(id string) error {
	if !IsValidGeneratedContentID(id) {
		return fmt.Errorf("%w：%s", ErrInvalidGeneratedContentID, id)
	}
	c.ensureLegacyMigrated(id)
	dir := c.contentPath(id)
	if !fileExists(dir) {
		return fmt.Errorf("%w：%s", ErrGeneratedContentNotFound, id)
	}
	return os.RemoveAll(dir)
}

// DeleteByBot 删除指定 Bot 名下的全部生成内容（覆盖所有 kind，按 meta.botId 过滤），返回删除数量。
func (c *GeneratedContentStore) DeleteByBot(botID string) int {
	if strings.TrimSpace(botID) == "" {
		return 0
	}
	deleted := 0
	for _, meta := range c.List(botID) {
		if meta.BotID == nil || *meta.BotID != botID {
			continue
		}
		if err := c.Delete(meta.ID); err == nil {
			deleted++
		}
	}
	return deleted
}

// MigrateGeneratedContents 幂等执行生成内容迁移：旧 artifacts/ 迁移到 generated-content/，并把各 Bot 工作区 magpie/ 下历史媒体导入内容库。
func (c *GeneratedContentStore) MigrateGeneratedContents(bots []protocol.Bot) error {
	if err := os.MkdirAll(c.generatedContentDir, dirPerm); err != nil {
		return err
	}
	c.migrateAllLegacyDirs()
	return c.importLegacyMagpieMedia(bots)
}

// migrateAllLegacyDirs 把旧版 artifacts/ 下的内容目录迁移到 generated-content/ 并补 kind:"web"。
func (c *GeneratedContentStore) migrateAllLegacyDirs() {
	entries, err := os.ReadDir(c.legacyArtifactsDir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		id := entry.Name()
		if !entry.IsDir() || strings.HasPrefix(id, ".") || !IsValidGeneratedContentID(id) {
			continue
		}
		c.ensureLegacyMigrated(id)
	}
}

// ensureLegacyMigrated 幂等迁移单个旧版内容目录（保留 meta 其他字段与全部 vN 目录）。
func (c *GeneratedContentStore) ensureLegacyMigrated(id string) {
	if !IsValidGeneratedContentID(id) {
		return
	}
	if fileExists(c.metaPath(id)) {
		return
	}
	srcDir := c.legacyPath(id)
	if !fileExists(srcDir) {
		return
	}
	legacyMigrateMu.Lock()
	defer legacyMigrateMu.Unlock()
	if fileExists(c.metaPath(id)) {
		return
	}
	if !fileExists(srcDir) {
		return
	}
	if err := os.MkdirAll(c.generatedContentDir, dirPerm); err != nil {
		return
	}
	dstDir := c.contentPath(id)
	if !fileExists(dstDir) {
		if err := os.Rename(srcDir, dstDir); err != nil {
			if copyErr := copyTree(srcDir, dstDir); copyErr != nil {
				return
			}
			_ = os.RemoveAll(srcDir)
		}
	}
	metaPath := filepath.Join(dstDir, GeneratedContentMetaFileName)
	data, err := os.ReadFile(metaPath)
	if err != nil {
		return
	}
	var meta protocol.GeneratedContentMeta
	if err := json.Unmarshal(data, &meta); err != nil {
		return
	}
	meta.Kind = protocol.GeneratedContentKindWeb
	_ = writeJSONAtomic(metaPath, meta, false)
}

// importLegacyMagpieMedia 扫描各 Bot 工作区 magpie/{image,video}-* 历史媒体并导入统一内容库（硬链接优先，保留原文件）。
func (c *GeneratedContentStore) importLegacyMagpieMedia(bots []protocol.Bot) error {
	botByWorkspace := make(map[string]protocol.Bot, len(bots))
	for _, bot := range bots {
		if ws := strings.TrimSpace(bot.WorkspacePath); ws != "" {
			botByWorkspace[filepath.Clean(ws)] = bot
		}
	}
	type candidate struct {
		workspace string
		bot       *protocol.Bot
	}
	seen := make(map[string]struct{})
	candidates := make([]candidate, 0, len(bots))
	for _, bot := range bots {
		ws := strings.TrimSpace(bot.WorkspacePath)
		if ws == "" {
			continue
		}
		clean := filepath.Clean(ws)
		if _, ok := seen[clean]; ok {
			continue
		}
		seen[clean] = struct{}{}
		botCopy := bot
		candidates = append(candidates, candidate{workspace: clean, bot: &botCopy})
	}
	if entries, err := os.ReadDir(filepath.Join(c.rootDir, "bots")); err == nil {
		for _, entry := range entries {
			if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || entry.Name() == BotsSharedDirName {
				continue
			}
			clean := filepath.Clean(filepath.Join(c.rootDir, "bots", entry.Name()))
			if _, ok := seen[clean]; ok {
				continue
			}
			seen[clean] = struct{}{}
			var matched *protocol.Bot
			if bot, ok := botByWorkspace[clean]; ok {
				botCopy := bot
				matched = &botCopy
			}
			candidates = append(candidates, candidate{workspace: clean, bot: matched})
		}
	}
	sort.Slice(candidates, func(i, j int) bool { return candidates[i].workspace < candidates[j].workspace })

	for _, cand := range candidates {
		magpieDir := filepath.Join(cand.workspace, MagpieLegacyOutputDirName)
		entries, err := os.ReadDir(magpieDir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
				continue
			}
			kind := ""
			switch {
			case strings.HasPrefix(entry.Name(), "image-"):
				kind = protocol.GeneratedContentKindImage
			case strings.HasPrefix(entry.Name(), "video-"):
				kind = protocol.GeneratedContentKindVideo
			default:
				continue
			}
			info, err := entry.Info()
			if err != nil || !info.Mode().IsRegular() {
				continue
			}
			srcPath := filepath.Join(magpieDir, entry.Name())
			id := legacyMediaGeneratedContentID(kind, srcPath)
			dstDir := c.contentPath(id)
			if fileExists(c.metaPath(id)) || fileExists(dstDir) {
				continue
			}
			entryFile := entry.Name()
			if !IsSafeRelativePath(entryFile) {
				entryFile = "content" + normalizeExtension(filepath.Ext(entry.Name()))
			}
			v1Dir := c.versionDir(id, 1)
			if err := os.MkdirAll(v1Dir, dirPerm); err != nil {
				continue
			}
			dstFile := filepath.Join(v1Dir, entryFile)
			if err := os.Link(srcPath, dstFile); err != nil {
				if copyErr := copyFile(srcPath, dstFile); copyErr != nil {
					_ = os.RemoveAll(dstDir)
					continue
				}
			}
			mtime := info.ModTime()
			ts := protocol.NewTimestamp(mtime)
			label := "图片"
			if kind == protocol.GeneratedContentKindVideo {
				label = "视频"
			}
			mimeType := GeneratedContentMIMEType(entryFile)
			meta := protocol.GeneratedContentMeta{
				ID:             id,
				Kind:           kind,
				Title:          fmt.Sprintf("%s · %s", label, mtime.Local().Format("01-02 15:04")),
				CurrentVersion: 1,
				Versions: []protocol.GeneratedContentVersion{{
					Version:    1,
					CreatedAt:  ts,
					EntryFile:  entryFile,
					FileCount:  1,
					TotalBytes: int(info.Size()),
					MimeType:   &mimeType,
				}},
				CreatedAt: ts,
				UpdatedAt: ts,
			}
			if cand.bot != nil {
				botID := cand.bot.ID
				botName := cand.bot.Name
				meta.BotID = &botID
				meta.BotName = &botName
			}
			if err := writeJSONAtomic(c.metaPath(id), meta, false); err != nil {
				_ = os.RemoveAll(dstDir)
				continue
			}
		}
	}
	return nil
}

// legacyMediaGeneratedContentID 由源文件路径生成稳定可重复的导入内容 ID，保证迁移幂等。
func legacyMediaGeneratedContentID(kind, srcPath string) string {
	sum := sha1.Sum([]byte(filepath.Clean(srcPath)))
	prefix := "img"
	if kind == protocol.GeneratedContentKindVideo {
		prefix = "vid"
	}
	return prefix + "-" + hex.EncodeToString(sum[:legacyImportIDHashBytes])
}

func normalizeExtension(ext string) string {
	ext = strings.ToLower(strings.TrimSpace(ext))
	ext = strings.TrimPrefix(ext, ".")
	if ext == "" || len(ext) > 8 {
		return ""
	}
	for i := 0; i < len(ext); i++ {
		ch := ext[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) {
			return ""
		}
	}
	return "." + ext
}

func extensionForMIME(mimeType string) string {
	switch strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0])) {
	case "image/png":
		return ".png"
	case "image/jpeg":
		return ".jpg"
	case "image/gif":
		return ".gif"
	case "image/webp":
		return ".webp"
	case "video/mp4":
		return ".mp4"
	case "video/webm":
		return ".webm"
	case "video/quicktime":
		return ".mov"
	default:
		return ""
	}
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, filePerm)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	closeErr := out.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}

func copyTree(srcDir, dstDir string) error {
	return filepath.WalkDir(srcDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(srcDir, p)
		if err != nil {
			return err
		}
		dstPath := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(dstPath, dirPerm)
		}
		if err := os.MkdirAll(filepath.Dir(dstPath), dirPerm); err != nil {
			return err
		}
		return copyFile(p, dstPath)
	})
}

func generateGeneratedContentID(kind, title string) string {
	switch kind {
	case protocol.GeneratedContentKindWeb:
		return generateWebGeneratedContentID(title)
	case protocol.GeneratedContentKindImage:
		return generateMediaID("img")
	case protocol.GeneratedContentKindVideo:
		return generateMediaID("vid")
	default:
		prefix := kind
		if len(prefix) > mediaIDPrefixMaxLength {
			prefix = prefix[:mediaIDPrefixMaxLength]
		}
		return generateMediaID(prefix)
	}
}

func generateMediaID(prefix string) string {
	var suffixBytes [generatedContentRandomSuffixBytes]byte
	_, _ = rand.Read(suffixBytes[:])
	return fmt.Sprintf("%s-%s-%s", prefix, time.Now().Format(mediaIDTimeFormat), hex.EncodeToString(suffixBytes[:]))
}

func generateWebGeneratedContentID(title string) string {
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
		slug = "web"
	}
	var suffixBytes [generatedContentRandomSuffixBytes]byte
	_, _ = rand.Read(suffixBytes[:])
	combined := slug + "-" + hex.EncodeToString(suffixBytes[:])
	if len(combined) > GeneratedContentMaxIDLength {
		combined = strings.TrimRight(combined[:GeneratedContentMaxIDLength], "-")
	}
	return combined
}
