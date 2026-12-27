package store

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	GeneratedContentEntryFileName     = "index.html"        // GeneratedContentEntryFileName 网页内容默认入口 HTML 文件名。
	GeneratedContentMetaFileName      = "meta.json"         // GeneratedContentMetaFileName 内容元数据文件名。
	GeneratedContentMaxIDLength       = 64                  // GeneratedContentMaxIDLength 内容 ID 允许的最大长度。
	GeneratedContentMaxPublishBytes   = 20 * 1024 * 1024    // GeneratedContentMaxPublishBytes 单次发布网页内容允许的最大总字节数（20 MiB）。
	GeneratedContentMaxMediaBytes     = 200 << 20           // GeneratedContentMaxMediaBytes 单次创建媒体（或扩展类型）内容允许的最大总字节数（200 MiB）。
	GeneratedContentMaxFileCount      = 200                 // GeneratedContentMaxFileCount 单次发布允许的最大文件数量。
	GeneratedContentMaxReadTextBytes  = 64 * 1024           // GeneratedContentMaxReadTextBytes 读取内容文本时的默认字节上限（64 KiB）。
	GeneratedContentDirName           = "generated-content" // GeneratedContentDirName 统一生成内容库子目录名。
	generatedContentRandomSuffixBytes = 3                   // generatedContentRandomSuffixBytes 自动生成 ID 时附带的随机字节数（3 字节 = 6 位十六进制）。
	mediaIDTimeFormat                 = "20060102-150405"   // mediaIDTimeFormat 媒体内容 ID 使用的时间段格式。
	mediaIDPrefixMaxLength            = 12                  // mediaIDPrefixMaxLength 扩展类型 ID 前缀的最大长度。
)

var (
	ErrInvalidGeneratedContentID        = errors.New("生成内容 ID 不合法")             // ErrInvalidGeneratedContentID 内容 ID 不符合小写字母、数字和连字符规则。
	ErrInvalidGeneratedContentPath      = errors.New("生成内容资源路径不合法")             // ErrInvalidGeneratedContentPath 内容相对路径存在越界或非法字符。
	ErrInvalidGeneratedContentKind      = errors.New("生成内容类型不合法")               // ErrInvalidGeneratedContentKind 内容类型标识不符合安全规则。
	ErrMissingGeneratedContentEntryFile = errors.New("发布网页必须包含入口页面 index.html") // ErrMissingGeneratedContentEntryFile 发布网页内容缺少入口页面 index.html。
	ErrMissingGeneratedContentFile      = errors.New("生成内容缺少文件")                // ErrMissingGeneratedContentFile 创建内容缺少载荷文件。
	ErrGeneratedContentNotFound         = errors.New("找不到生成内容")                 // ErrGeneratedContentNotFound 目标内容或资源文件不存在。
	ErrGeneratedContentVersionNotFound  = errors.New("生成内容版本不存在")               // ErrGeneratedContentVersionNotFound 目标内容的指定版本不存在。
	ErrGeneratedContentLimitExceeded    = errors.New("生成内容超过大小或文件数上限")          // ErrGeneratedContentLimitExceeded 发布文件数量或总体积超过限额。
	ErrGeneratedContentExists           = errors.New("生成内容已存在")                 // ErrGeneratedContentExists 指定 ID 的内容已存在且未要求追加新版本。
)

type GeneratedContentStore struct {
	generatedContentDir string
}

func NewGeneratedContentStore(rootDir string) *GeneratedContentStore {
	return &GeneratedContentStore{
		generatedContentDir: filepath.Join(rootDir, GeneratedContentDirName),
	}
}
func (c *GeneratedContentStore) Dir() string {
	return c.generatedContentDir
}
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

var generatedContentMIMETypes = map[string]string{
	"html": "text/html; charset=utf-8", "htm": "text/html; charset=utf-8", "css": "text/css; charset=utf-8",
	"js": "application/javascript; charset=utf-8", "mjs": "application/javascript; charset=utf-8", "json": "application/json; charset=utf-8",
	"svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
	"webp": "image/webp", "gif": "image/gif", "ico": "image/x-icon", "avif": "image/avif",
	"bmp": "image/bmp", "heic": "image/heic", "heif": "image/heic", "woff2": "font/woff2",
	"woff": "font/woff", "ttf": "font/ttf", "otf": "font/otf", "txt": "text/plain; charset=utf-8",
	"md": "text/markdown; charset=utf-8", "wasm": "application/wasm", "mp4": "video/mp4", "m4v": "video/mp4",
	"webm": "video/webm", "mov": "video/quicktime", "mp3": "audio/mpeg", "m4a": "audio/mp4",
	"wav": "audio/wav", "ogg": "audio/ogg", "oga": "audio/ogg", "aac": "audio/aac",
	"flac": "audio/flac", "pdf": "application/pdf",
}

func GeneratedContentMIMEType(path string) string {
	if mt, ok := generatedContentMIMETypes[strings.ToLower(strings.TrimPrefix(filepath.Ext(path), "."))]; ok {
		return mt
	}
	return "application/octet-stream"
}
func (c *GeneratedContentStore) contentPath(id string) string {
	return filepath.Join(c.generatedContentDir, id)
}
func (c *GeneratedContentStore) metaPath(id string) string {
	return filepath.Join(c.contentPath(id), GeneratedContentMetaFileName)
}
func (c *GeneratedContentStore) versionDir(id string, version int) string {
	return filepath.Join(c.contentPath(id), fmt.Sprintf("v%d", version))
}

type GeneratedContentPublishParams struct {
	ID          string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	HTML        *string
	Files       map[string][]byte
}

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

func (c *GeneratedContentStore) PublishGeneratedContent(params GeneratedContentPublishParams) (protocol.GeneratedContentMeta, error) {
	payload := make(map[string][]byte, len(params.Files)+1)
	for rel, data := range params.Files {
		payload[rel] = data
	}
	if params.HTML != nil {
		payload[GeneratedContentEntryFileName] = []byte(*params.HTML)
	}
	return c.CreateGeneratedContent(GeneratedContentCreateParams{
		Kind: protocol.GeneratedContentKindWeb, ID: params.ID, Title: params.Title,
		Description: params.Description, BotID: params.BotID, BotName: params.BotName,
		Files: payload, EntryFile: GeneratedContentEntryFileName, AppendVersion: true,
	})
}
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
		Kind: normalizedKind, Title: params.Title, Description: params.Description,
		BotID: params.BotID, BotName: params.BotName, Source: params.Source,
		Files: map[string][]byte{fileName: params.Data}, EntryFile: fileName, MimeType: mimePtr,
		Width: params.Width, Height: params.Height, DurationMs: params.DurationMs,
	})
}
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
	if err := os.MkdirAll(targetDir, storeDirPerm); err != nil {
		return protocol.GeneratedContentMeta{}, err
	}
	for rel, data := range payload {
		filePath := filepath.Join(targetDir, filepath.FromSlash(rel))
		if err := util.WriteFileAtomic(filePath, data, storeFilePerm); err != nil {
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
		Version: nextVersion, CreatedAt: now, EntryFile: entryFile,
		FileCount: len(payload), TotalBytes: totalBytes, MimeType: mimePtr,
		Width: params.Width, Height: params.Height, DurationMs: params.DurationMs,
	}
	meta := protocol.GeneratedContentMeta{
		ID: id, Kind: kind, Title: title,
		Description: params.Description, BotID: params.BotID, BotName: params.BotName,
		Source: params.Source, CurrentVersion: nextVersion, Versions: []protocol.GeneratedContentVersion{versionInfo},
		CreatedAt: now, UpdatedAt: now,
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
func (c *GeneratedContentStore) LoadMeta(id string) (protocol.GeneratedContentMeta, error) {
	if !IsValidGeneratedContentID(id) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentID, id)
	}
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
	if !protocol.IsValidGeneratedContentKind(meta.Kind) {
		return protocol.GeneratedContentMeta{}, fmt.Errorf("%w：%s", ErrInvalidGeneratedContentKind, id)
	}
	return meta, nil
}
func (c *GeneratedContentStore) List(botID string) []protocol.GeneratedContentMeta {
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
func (c *GeneratedContentStore) Delete(id string) error {
	if !IsValidGeneratedContentID(id) {
		return fmt.Errorf("%w：%s", ErrInvalidGeneratedContentID, id)
	}
	dir := c.contentPath(id)
	if !fileExists(dir) {
		return fmt.Errorf("%w：%s", ErrGeneratedContentNotFound, id)
	}
	return os.RemoveAll(dir)
}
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

var generatedContentMIMEExtensions = map[string]string{
	"image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp",
	"video/mp4": ".mp4", "video/webm": ".webm", "video/quicktime": ".mov",
}

func extensionForMIME(mimeType string) string {
	return generatedContentMIMEExtensions[strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0]))]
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
func writeJSONAtomic(path string, v any, pretty bool) error {
	data, err := protocol.MarshalDisk(v, pretty)
	if err != nil {
		return err
	}
	return util.WriteFileAtomic(path, data, storeFilePerm)
}
