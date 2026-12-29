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
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	ArtifactEntryFileName     = "index.html"      // ArtifactEntryFileName 网页内容默认入口 HTML 文件名。
	ArtifactMetaFileName      = "meta.json"       // ArtifactMetaFileName 内容元数据文件名。
	ArtifactMaxIDLength       = 64                // ArtifactMaxIDLength 内容 ID 允许的最大长度。
	ArtifactMaxPublishBytes   = 20 * 1024 * 1024  // ArtifactMaxPublishBytes 单次发布网页内容允许的最大总字节数（20 MiB）。
	ArtifactMaxMediaBytes     = 200 << 20         // ArtifactMaxMediaBytes 单次创建媒体（或扩展类型）内容允许的最大总字节数（200 MiB）。
	ArtifactMaxFileCount      = 200               // ArtifactMaxFileCount 单次发布允许的最大文件数量。
	ArtifactMaxReadTextBytes  = 64 * 1024         // ArtifactMaxReadTextBytes 读取内容文本时的默认字节上限（64 KiB）。
	ArtifactMaxCoverBytes     = 2 << 20           // ArtifactMaxCoverBytes 单个版本封面 JPEG 允许的最大字节数（2 MiB）。
	artifactCoversDirName     = "covers"          // artifactCoversDirName 版本封面存放子目录名（独立于 v<N>/，不参与文件列表与统计）。
	artifactCoverFilePattern  = "v%d.jpg"         // artifactCoverFilePattern 版本封面文件名格式。
	ArtifactsDirName          = "artifacts"       // ArtifactsDirName 统一制品库子目录名。
	artifactRandomSuffixBytes = 3                 // artifactRandomSuffixBytes 自动生成 ID 时附带的随机字节数（3 字节 = 6 位十六进制）。
	mediaIDTimeFormat         = "20060102-150405" // mediaIDTimeFormat 媒体内容 ID 使用的时间段格式。
	mediaIDPrefixMaxLength    = 12                // mediaIDPrefixMaxLength 扩展类型 ID 前缀的最大长度。
)

var (
	ErrInvalidArtifactID        = errors.New("制品 ID 不合法")               // ErrInvalidArtifactID 内容 ID 不符合小写字母、数字和连字符规则。
	ErrInvalidArtifactPath      = errors.New("制品资源路径不合法")               // ErrInvalidArtifactPath 内容相对路径存在越界或非法字符。
	ErrInvalidArtifactKind      = errors.New("制品类型不合法")                 // ErrInvalidArtifactKind 内容类型标识不符合安全规则。
	ErrMissingArtifactEntryFile = errors.New("发布网页必须包含入口页面 index.html") // ErrMissingArtifactEntryFile 发布网页内容缺少入口页面 index.html。
	ErrMissingArtifactFile      = errors.New("制品缺少文件")                  // ErrMissingArtifactFile 创建内容缺少载荷文件。
	ErrArtifactNotFound         = errors.New("找不到制品")                   // ErrArtifactNotFound 目标内容或资源文件不存在。
	ErrArtifactVersionNotFound  = errors.New("制品版本不存在")                 // ErrArtifactVersionNotFound 目标内容的指定版本不存在。
	ErrArtifactLimitExceeded    = errors.New("制品超过大小或文件数上限")            // ErrArtifactLimitExceeded 发布文件数量或总体积超过限额。
	ErrArtifactExists           = errors.New("制品已存在")                   // ErrArtifactExists 指定 ID 的内容已存在且未要求追加新版本。
	ErrInvalidArtifactCover     = errors.New("制品封面不合法")                 // ErrInvalidArtifactCover 封面数据为空、非 JPEG 或版本参数不合法。
)

type ArtifactStore struct {
	artifactDir string
	coverMu     sync.Mutex
}

func NewArtifactStore(rootDir string) *ArtifactStore {
	return &ArtifactStore{artifactDir: filepath.Join(rootDir, ArtifactsDirName)}
}
func (c *ArtifactStore) Dir() string { return c.artifactDir }

// ArtifactURLScheme 跨端通用制品引用 scheme。
const ArtifactURLScheme = "artifact"

// ArtifactURI 解析后的 artifact://<id>[/v<N>][/<asset>] 引用。
type ArtifactURI struct {
	ID        string
	Version   *int
	AssetPath string
}

// ParseArtifactURI 解析 artifact:// 引用；不合法时返回 false。
func ParseArtifactURI(raw string) (ArtifactURI, bool) {
	trimmed := strings.TrimSpace(raw)
	prefix := ArtifactURLScheme + "://"
	if len(trimmed) < len(prefix) || !strings.EqualFold(trimmed[:len(prefix)], prefix) {
		return ArtifactURI{}, false
	}
	rest := trimmed[len(prefix):]
	if idx := strings.IndexAny(rest, "?#"); idx >= 0 {
		rest = rest[:idx]
	}
	segments := strings.Split(rest, "/")
	id := segments[0]
	if !IsValidArtifactID(id) {
		return ArtifactURI{}, false
	}
	uri := ArtifactURI{ID: id}
	cursor := 1
	if cursor < len(segments) && len(segments[cursor]) > 1 && segments[cursor][0] == 'v' {
		if version, err := strconv.Atoi(segments[cursor][1:]); err == nil && version > 0 {
			uri.Version = &version
			cursor++
		}
	}
	if cursor < len(segments) {
		asset := strings.Join(segments[cursor:], "/")
		if asset != "" {
			if !IsSafeRelativePath(asset) {
				return ArtifactURI{}, false
			}
			uri.AssetPath = asset
		}
	}
	return uri, true
}

// ResolveArtifactURI 将 artifact:// 引用解析为本地制品库文件绝对路径。
func (c *ArtifactStore) ResolveArtifactURI(raw string) (string, error) {
	uri, ok := ParseArtifactURI(raw)
	if !ok {
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, raw)
	}
	filePath, _, err := c.ResolveFile(uri.ID, uri.Version, uri.AssetPath)
	return filePath, err
}

var artifactIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)

func IsValidArtifactID(id string) bool {
	return len(id) > 0 && len(id) <= ArtifactMaxIDLength && artifactIDPattern.MatchString(id)
}

// IsSafeRelativePath 严格逐段校验制品相对路径：拒绝空段、`.`、`..`、反斜杠、空字节、绝对路径与 Windows 驱动器前缀。
func IsSafeRelativePath(rel string) bool {
	if rel == "" || strings.HasPrefix(rel, "/") || strings.ContainsAny(rel, "\\\x00") {
		return false
	}
	if len(rel) >= 2 && isASCIIAlpha(rel[0]) && rel[1] == ':' {
		return false
	}
	for _, segment := range strings.Split(rel, "/") {
		if segment == "" || segment == "." || segment == ".." {
			return false
		}
	}
	return true
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

var artifactMIMETypes = map[string]string{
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

func ArtifactMIMEType(path string) string {
	if mt, ok := artifactMIMETypes[strings.ToLower(strings.TrimPrefix(filepath.Ext(path), "."))]; ok {
		return mt
	}
	return "application/octet-stream"
}
func (c *ArtifactStore) contentPath(id string) string {
	return filepath.Join(c.artifactDir, id)
}
func (c *ArtifactStore) metaPath(id string) string {
	return filepath.Join(c.contentPath(id), ArtifactMetaFileName)
}
func (c *ArtifactStore) versionDir(id string, version int) string {
	return filepath.Join(c.contentPath(id), fmt.Sprintf("v%d", version))
}

// existingRoot 返回制品库可信根（EvalSymlinks 解析后的真实路径）。
func (c *ArtifactStore) existingRoot() (string, error) {
	realRoot, err := filepath.EvalSymlinks(c.artifactDir)
	if err != nil {
		if os.IsNotExist(err) {
			return "", fmt.Errorf("%w：%s", ErrArtifactNotFound, c.artifactDir)
		}
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, c.artifactDir)
	}
	info, err := os.Stat(realRoot)
	if err != nil {
		return "", err
	}
	if !info.IsDir() {
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, c.artifactDir)
	}
	return realRoot, nil
}

// ensureRoot 按需创建制品库目录并返回可信根。
func (c *ArtifactStore) ensureRoot() (string, error) {
	if err := os.MkdirAll(c.artifactDir, storeDirPerm); err != nil {
		return "", err
	}
	return c.existingRoot()
}

// cleanRelativeUnderRoot 校验目标路径严格位于可信根内并返回安全的相对路径。
func cleanRelativeUnderRoot(root, target string) (string, error) {
	rel, err := filepath.Rel(root, target)
	if err != nil || rel == "" || rel == "." || rel == ".." ||
		strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, target)
	}
	rel = filepath.ToSlash(rel)
	if !IsSafeRelativePath(rel) {
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, target)
	}
	return rel, nil
}

// validateDirUnderRoot 逐层校验目录位于可信根内且每层都不是软链；create=true 时安全创建缺失目录。
func validateDirUnderRoot(root, dir string, create bool) error {
	rel, err := cleanRelativeUnderRoot(root, dir)
	if err != nil {
		return err
	}
	cur := root
	for _, segment := range strings.Split(rel, "/") {
		cur = filepath.Join(cur, segment)
		info, err := os.Lstat(cur)
		if err != nil {
			if os.IsNotExist(err) && create {
				if mkErr := os.Mkdir(cur, storeDirPerm); mkErr != nil {
					return mkErr
				}
				continue
			}
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
			return fmt.Errorf("%w：%s", ErrInvalidArtifactPath, cur)
		}
	}
	return nil
}

// validateRegularFileUnderRoot 逐层校验目标文件位于可信根内、路径各段都不是软链且最终为普通文件。
func validateRegularFileUnderRoot(root, filePath string) error {
	rel, err := cleanRelativeUnderRoot(root, filePath)
	if err != nil {
		return err
	}
	segments := strings.Split(rel, "/")
	cur := root
	for i, segment := range segments {
		cur = filepath.Join(cur, segment)
		info, err := os.Lstat(cur)
		if err != nil {
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w：%s", ErrInvalidArtifactPath, filePath)
		}
		if i < len(segments)-1 {
			if !info.IsDir() {
				return fmt.Errorf("%w：%s", ErrInvalidArtifactPath, filePath)
			}
			continue
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w：%s", ErrInvalidArtifactPath, filePath)
		}
	}
	return nil
}

type ArtifactPublishParams struct {
	ID          string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	HTML        *string
	Files       map[string][]byte
}

type ArtifactCreateParams struct {
	Kind          string
	ID            string
	Title         string
	Description   *string
	BotID         *string
	BotName       *string
	Source        *protocol.ArtifactSource
	Files         map[string][]byte
	EntryFile     string
	MimeType      *string
	Width         *int
	Height        *int
	DurationMs    *int
	AppendVersion bool
}

type ArtifactMediaParams struct {
	Data        []byte
	Extension   string
	MimeType    string
	Title       string
	Description *string
	BotID       *string
	BotName     *string
	Source      *protocol.ArtifactSource
	Width       *int
	Height      *int
	DurationMs  *int
}

func (c *ArtifactStore) PublishArtifact(params ArtifactPublishParams) (protocol.ArtifactMeta, error) {
	payload := make(map[string][]byte, len(params.Files)+1)
	for rel, data := range params.Files {
		payload[rel] = data
	}
	if params.HTML != nil {
		payload[ArtifactEntryFileName] = []byte(*params.HTML)
	}
	return c.CreateArtifact(ArtifactCreateParams{
		Kind: protocol.ArtifactKindWeb, ID: params.ID, Title: params.Title,
		Description: params.Description, BotID: params.BotID, BotName: params.BotName,
		Files: payload, EntryFile: ArtifactEntryFileName, AppendVersion: true,
	})
}
func (c *ArtifactStore) CreateSingleFile(kind string, params ArtifactMediaParams) (protocol.ArtifactMeta, error) {
	normalizedKind := strings.ToLower(strings.TrimSpace(kind))
	if !protocol.IsValidArtifactKind(normalizedKind) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactKind, kind)
	}
	ext := normalizeExtension(params.Extension)
	if ext == "" {
		ext = extensionForMIME(params.MimeType)
	}
	fileName := "content" + ext
	mime := strings.TrimSpace(params.MimeType)
	if mime == "" {
		mime = ArtifactMIMEType(fileName)
	}
	mimePtr := &mime
	return c.CreateArtifact(ArtifactCreateParams{
		Kind: normalizedKind, Title: params.Title, Description: params.Description,
		BotID: params.BotID, BotName: params.BotName, Source: params.Source,
		Files: map[string][]byte{fileName: params.Data}, EntryFile: fileName, MimeType: mimePtr,
		Width: params.Width, Height: params.Height, DurationMs: params.DurationMs,
	})
}
func (c *ArtifactStore) CreateArtifact(params ArtifactCreateParams) (protocol.ArtifactMeta, error) {
	kind := strings.ToLower(strings.TrimSpace(params.Kind))
	if kind == "" {
		kind = protocol.ArtifactKindWeb
	}
	if !protocol.IsValidArtifactKind(kind) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactKind, params.Kind)
	}
	title := strings.TrimSpace(params.Title)
	if title == "" {
		if kind == protocol.ArtifactKindWeb {
			title = "未命名网页"
		} else {
			title = "未命名制品"
		}
	}
	id := strings.ToLower(strings.TrimSpace(params.ID))
	if id != "" {
		if !IsValidArtifactID(id) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactID, params.ID)
		}
	} else {
		id = generateArtifactID(kind, title)
	}
	payload := make(map[string][]byte, len(params.Files))
	for rel, data := range params.Files {
		if !IsSafeRelativePath(rel) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, rel)
		}
		payload[rel] = data
	}
	if len(payload) == 0 {
		if kind == protocol.ArtifactKindWeb {
			return protocol.ArtifactMeta{}, ErrMissingArtifactEntryFile
		}
		return protocol.ArtifactMeta{}, ErrMissingArtifactFile
	}
	entryFile := strings.TrimSpace(params.EntryFile)
	if entryFile == "" {
		if kind == protocol.ArtifactKindWeb {
			entryFile = ArtifactEntryFileName
		} else if len(payload) == 1 {
			for rel := range payload {
				entryFile = rel
			}
		}
	}
	if entryFile == "" {
		return protocol.ArtifactMeta{}, ErrMissingArtifactEntryFile
	}
	if !IsSafeRelativePath(entryFile) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, entryFile)
	}
	if _, ok := payload[entryFile]; !ok {
		if kind == protocol.ArtifactKindWeb {
			return protocol.ArtifactMeta{}, ErrMissingArtifactEntryFile
		}
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrMissingArtifactFile, entryFile)
	}
	if len(payload) > ArtifactMaxFileCount {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：文件数量超过 %d", ErrArtifactLimitExceeded, ArtifactMaxFileCount)
	}
	totalBytes := 0
	for _, data := range payload {
		totalBytes += len(data)
	}
	maxBytes := ArtifactMaxMediaBytes
	if kind == protocol.ArtifactKindWeb {
		maxBytes = ArtifactMaxPublishBytes
	}
	if totalBytes > maxBytes {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：总体积超过上限", ErrArtifactLimitExceeded)
	}
	root, err := c.ensureRoot()
	if err != nil {
		return protocol.ArtifactMeta{}, err
	}
	idDir := filepath.Join(root, id)
	if err := validateDirUnderRoot(root, idDir, true); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	var existing *protocol.ArtifactMeta
	if loaded, err := c.LoadMeta(id); err == nil {
		existing = &loaded
	} else if !errors.Is(err, ErrArtifactNotFound) {
		return protocol.ArtifactMeta{}, err
	}
	if existing != nil {
		if existing.Kind != "" && existing.Kind != kind {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s 已存在为 %s 类型", ErrInvalidArtifactKind, id, existing.Kind)
		}
		if !params.AppendVersion {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrArtifactExists, id)
		}
	}
	nextVersion := 1
	if existing != nil && params.AppendVersion {
		nextVersion = existing.CurrentVersion + 1
	}
	targetDir := filepath.Join(root, id, fmt.Sprintf("v%d", nextVersion))
	if err := validateDirUnderRoot(root, targetDir, true); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	for rel, data := range payload {
		filePath := filepath.Join(targetDir, filepath.FromSlash(rel))
		if err := validateDirUnderRoot(root, filepath.Dir(filePath), true); err != nil {
			return protocol.ArtifactMeta{}, err
		}
		if info, statErr := os.Lstat(filePath); statErr == nil {
			if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
				return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, rel)
			}
		} else if !os.IsNotExist(statErr) {
			return protocol.ArtifactMeta{}, statErr
		}
		if err := util.WriteFileAtomic(filePath, data, storeFilePerm); err != nil {
			return protocol.ArtifactMeta{}, err
		}
	}
	now := protocol.NowTimestamp()
	mimePtr := params.MimeType
	if mimePtr == nil || strings.TrimSpace(*mimePtr) == "" {
		detected := ArtifactMIMEType(entryFile)
		mimePtr = &detected
	}
	versionInfo := protocol.ArtifactVersion{
		Version: nextVersion, CreatedAt: now, EntryFile: entryFile,
		FileCount: len(payload), TotalBytes: totalBytes, MimeType: mimePtr,
		Width: params.Width, Height: params.Height, DurationMs: params.DurationMs,
	}
	meta := protocol.ArtifactMeta{
		ID: id, Kind: kind, Title: title,
		Description: params.Description, BotID: params.BotID, BotName: params.BotName,
		Source: params.Source, CurrentVersion: nextVersion, Versions: []protocol.ArtifactVersion{versionInfo},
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
		meta.Versions = append(append([]protocol.ArtifactVersion{}, existing.Versions...), versionInfo)
		meta.CreatedAt = existing.CreatedAt
	}
	metaPath := filepath.Join(root, id, ArtifactMetaFileName)
	if info, statErr := os.Lstat(metaPath); statErr == nil {
		if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, ArtifactMetaFileName)
		}
	} else if !os.IsNotExist(statErr) {
		return protocol.ArtifactMeta{}, statErr
	}
	if err := writeJSONAtomic(metaPath, meta, false); err != nil {
		return protocol.ArtifactMeta{}, err
	}
	return meta, nil
}
func (c *ArtifactStore) LoadMeta(id string) (protocol.ArtifactMeta, error) {
	if !IsValidArtifactID(id) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	root, err := c.existingRoot()
	if err != nil {
		if errors.Is(err, ErrArtifactNotFound) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return protocol.ArtifactMeta{}, err
	}
	idDir := filepath.Join(root, id)
	if err := validateDirUnderRoot(root, idDir, false); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return protocol.ArtifactMeta{}, err
	}
	metaPath := filepath.Join(idDir, ArtifactMetaFileName)
	if err := validateRegularFileUnderRoot(root, metaPath); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return protocol.ArtifactMeta{}, err
	}
	data, err := os.ReadFile(metaPath)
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
	if !protocol.IsValidArtifactKind(meta.Kind) {
		return protocol.ArtifactMeta{}, fmt.Errorf("%w：%s", ErrInvalidArtifactKind, id)
	}
	return meta, nil
}
func (c *ArtifactStore) List(botID string) []protocol.ArtifactMeta {
	entries, err := os.ReadDir(c.artifactDir)
	if err != nil {
		return []protocol.ArtifactMeta{}
	}
	items := make([]protocol.ArtifactMeta, 0, len(entries))
	for _, entry := range entries {
		id := entry.Name()
		if strings.HasPrefix(id, ".") || !IsValidArtifactID(id) {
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
func (c *ArtifactStore) ListFiles(id string, version *int) ([]string, error) {
	meta, err := c.LoadMeta(id)
	if err != nil {
		return nil, err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	root, err := c.existingRoot()
	if err != nil {
		return nil, err
	}
	dir := filepath.Join(root, id, fmt.Sprintf("v%d", resolvedVersion))
	if err := validateDirUnderRoot(root, dir, false); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, resolvedVersion)
		}
		return nil, err
	}
	paths := make([]string, 0)
	err = filepath.WalkDir(dir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if p != dir && strings.HasPrefix(d.Name(), ".") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 || !d.Type().IsRegular() {
			return nil
		}
		rel, err := filepath.Rel(dir, p)
		if err != nil {
			return nil
		}
		rel = filepath.ToSlash(rel)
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
func (c *ArtifactStore) ResolveFile(id string, version *int, relativePath string) (string, string, error) {
	meta, err := c.LoadMeta(id)
	if err != nil {
		return "", "", err
	}
	resolvedVersion := meta.CurrentVersion
	if version != nil {
		resolvedVersion = *version
	}
	root, err := c.existingRoot()
	if err != nil {
		return "", "", err
	}
	dir := filepath.Join(root, id, fmt.Sprintf("v%d", resolvedVersion))
	if err := validateDirUnderRoot(root, dir, false); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", "", fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, resolvedVersion)
		}
		return "", "", err
	}
	targetRel := relativePath
	entryFile, entryMime := artifactEntryInfo(meta, resolvedVersion)
	if targetRel == "" {
		targetRel = entryFile
		if targetRel == "" {
			targetRel = ArtifactEntryFileName
		}
	}
	if !IsSafeRelativePath(targetRel) {
		return "", "", fmt.Errorf("%w：%s", ErrInvalidArtifactPath, targetRel)
	}
	candidate := filepath.Join(dir, filepath.FromSlash(targetRel))
	if err := validateRegularFileUnderRoot(root, candidate); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", "", fmt.Errorf("%w：%s/v%d/%s", ErrArtifactNotFound, id, resolvedVersion, targetRel)
		}
		return "", "", err
	}
	mimeType := ArtifactMIMEType(targetRel)
	if targetRel == entryFile && entryMime != "" {
		mimeType = entryMime
	}
	return candidate, mimeType, nil
}
func artifactEntryInfo(meta protocol.ArtifactMeta, version int) (string, string) {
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

// SaveCover 保存指定网页制品版本的封面 JPEG：先写先赢，已存在则返回 (false, nil)。
func (c *ArtifactStore) SaveCover(id string, version int, data []byte) (bool, error) {
	if !IsValidArtifactID(id) {
		return false, fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	if version <= 0 {
		return false, fmt.Errorf("%w：版本号必须大于 0", ErrInvalidArtifactCover)
	}
	if len(data) == 0 {
		return false, fmt.Errorf("%w：封面数据为空", ErrInvalidArtifactCover)
	}
	if len(data) > ArtifactMaxCoverBytes {
		return false, fmt.Errorf("%w：封面超过 %d 字节", ErrArtifactLimitExceeded, ArtifactMaxCoverBytes)
	}
	if len(data) < 3 || data[0] != 0xFF || data[1] != 0xD8 || data[2] != 0xFF {
		return false, fmt.Errorf("%w：不是 JPEG 数据", ErrInvalidArtifactCover)
	}
	c.coverMu.Lock()
	defer c.coverMu.Unlock()

	meta, err := c.LoadMeta(id)
	if err != nil {
		return false, err
	}
	if meta.Kind != protocol.ArtifactKindWeb {
		return false, fmt.Errorf("%w：%s 不是网页制品", ErrInvalidArtifactKind, id)
	}
	versionIndex := -1
	for i, item := range meta.Versions {
		if item.Version == version {
			versionIndex = i
			break
		}
	}
	if versionIndex < 0 {
		return false, fmt.Errorf("%w：%s v%d", ErrArtifactVersionNotFound, id, version)
	}
	root, err := c.existingRoot()
	if err != nil {
		return false, err
	}
	coversDir := filepath.Join(root, id, artifactCoversDirName)
	if err := validateDirUnderRoot(root, coversDir, true); err != nil {
		return false, err
	}
	coverPath := filepath.Join(coversDir, fmt.Sprintf(artifactCoverFilePattern, version))
	if info, statErr := os.Lstat(coverPath); statErr == nil {
		if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
			return false, fmt.Errorf("%w：%s", ErrInvalidArtifactPath, coverPath)
		}
		if meta.Versions[versionIndex].HasCover {
			return false, nil
		}
	} else if !os.IsNotExist(statErr) {
		return false, statErr
	}
	if err := util.WriteFileAtomic(coverPath, data, storeFilePerm); err != nil {
		return false, err
	}
	meta.Versions[versionIndex].HasCover = true
	metaPath := filepath.Join(root, id, ArtifactMetaFileName)
	if err := writeJSONAtomic(metaPath, meta, false); err != nil {
		return false, err
	}
	return true, nil
}

// ResolveCover 解析指定版本的封面文件路径，路径逐层校验不越界且不是软链。
func (c *ArtifactStore) ResolveCover(id string, version int) (string, error) {
	if !IsValidArtifactID(id) {
		return "", fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	if version <= 0 {
		return "", fmt.Errorf("%w：版本号必须大于 0", ErrInvalidArtifactCover)
	}
	root, err := c.existingRoot()
	if err != nil {
		return "", err
	}
	coverPath := filepath.Join(root, id, artifactCoversDirName, fmt.Sprintf(artifactCoverFilePattern, version))
	if err := validateRegularFileUnderRoot(root, coverPath); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("%w：%s v%d 封面", ErrArtifactNotFound, id, version)
		}
		return "", err
	}
	return coverPath, nil
}

func (c *ArtifactStore) ReadFileText(id string, version *int, relativePath string, maxBytes int) (string, bool, error) {
	if maxBytes <= 0 {
		maxBytes = ArtifactMaxReadTextBytes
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
func (c *ArtifactStore) Delete(id string) error {
	if !IsValidArtifactID(id) {
		return fmt.Errorf("%w：%s", ErrInvalidArtifactID, id)
	}
	root, err := c.existingRoot()
	if err != nil {
		if errors.Is(err, ErrArtifactNotFound) {
			return fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return err
	}
	dir := filepath.Join(root, id)
	if err := validateDirUnderRoot(root, dir, false); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%w：%s", ErrArtifactNotFound, id)
		}
		return err
	}
	return os.RemoveAll(dir)
}
func (c *ArtifactStore) DeleteByBot(botID string) int {
	if strings.TrimSpace(botID) == "" {
		return 0
	}
	deleted := 0
	for _, meta := range c.List(botID) {
		if err := c.Delete(meta.ID); err == nil {
			deleted++
		}
	}
	return deleted
}

var artifactExtPattern = regexp.MustCompile(`^[a-z0-9]{1,8}$`)

func normalizeExtension(ext string) string {
	ext = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(ext)), ".")
	if !artifactExtPattern.MatchString(ext) {
		return ""
	}
	return "." + ext
}

var artifactMIMEExtensions = map[string]string{
	"image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp",
	"video/mp4": ".mp4", "video/webm": ".webm", "video/quicktime": ".mov",
}

func extensionForMIME(mimeType string) string {
	return artifactMIMEExtensions[strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0]))]
}
func generateArtifactID(kind, title string) string {
	switch kind {
	case protocol.ArtifactKindWeb:
		return generateWebArtifactID(title)
	case protocol.ArtifactKindImage:
		return generateMediaID("img")
	case protocol.ArtifactKindVideo:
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
	var suffixBytes [artifactRandomSuffixBytes]byte
	_, _ = rand.Read(suffixBytes[:])
	return fmt.Sprintf("%s-%s-%s", prefix, time.Now().Format(mediaIDTimeFormat), hex.EncodeToString(suffixBytes[:]))
}
func generateWebArtifactID(title string) string {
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
	var suffixBytes [artifactRandomSuffixBytes]byte
	_, _ = rand.Read(suffixBytes[:])
	combined := slug + "-" + hex.EncodeToString(suffixBytes[:])
	if len(combined) > ArtifactMaxIDLength {
		combined = strings.TrimRight(combined[:ArtifactMaxIDLength], "-")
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
