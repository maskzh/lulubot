package artifact

import (
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// HTTP 沙箱安全响应头常量。
const (
	// SandboxCSP 与 Swift 客户端完全一致的严格沙箱 CSP 策略（仅用于网页内容）。
	SandboxCSP = "sandbox allow-scripts allow-downloads allow-popups allow-forms; default-src 'unsafe-inline' 'unsafe-eval' data: blob: http: https:; connect-src 'none'; form-action 'none';"
	// headerNoSniff 禁止浏览器嗅探响应 MIME 类型。
	headerNoSniff = "nosniff"
	// headerNoReferrer 禁止携带来源 Referer 头。
	headerNoReferrer = "no-referrer"
	// headerNoStore 禁止缓存响应内容。
	headerNoStore = "no-store"
	// headerConnectionClose 短连接响应后关闭连接。
	headerConnectionClose = "close"
	// contentTypeTextPlain 文本错误响应的内容类型。
	contentTypeTextPlain = "text/plain; charset=utf-8"
	// artifactCoverSegmentName 封面只读路由的路径段名。
	artifactCoverSegmentName = ".covers"
	// contentTypeImageJPEG 封面响应的内容类型。
	contentTypeImageJPEG = "image/jpeg"
)

// Handler 同端口托管 /artifacts/<id>[/v<N>][/<path>] 制品：
// 网页返回严格沙箱头；图片 / 视频等媒体按文件 MIME 流式返回并支持 HTTP Range。
type Handler struct {
	store *store.ArtifactStore
}

// NewHandler 创建制品 HTTP 处理器。
func NewHandler(artifactStore *store.ArtifactStore) *Handler {
	return &Handler{store: artifactStore}
}

// ServeHTTP 处理 HTTP 请求。
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	rawPath := extractRawPath(r)
	if h.store == nil {
		writeEmpty(w, http.StatusUpgradeRequired)
		return
	}
	prefix := protocol.ArtifactHTTPPrefix
	if !strings.HasPrefix(rawPath, prefix) {
		writeEmpty(w, http.StatusUpgradeRequired)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeEmpty(w, http.StatusMethodNotAllowed)
		return
	}

	isHead := r.Method == http.MethodHead
	decodedPath, err := url.PathUnescape(rawPath)
	if err != nil {
		writeText(w, "Invalid path encoding", http.StatusBadRequest, isHead)
		return
	}
	tail := strings.TrimPrefix(decodedPath, prefix)
	hasTrailingSlash := strings.HasSuffix(decodedPath, "/")
	segments := splitNonEmptySegments(tail)

	if len(segments) == 0 || !store.IsValidArtifactID(segments[0]) {
		writeText(w, "Invalid content ID", http.StatusBadRequest, isHead)
		return
	}
	id := segments[0]

	// /artifacts/<id> 规范化 301 重定向到 /artifacts/<id>/，确保相对路径资源正确解析
	if len(segments) == 1 && !hasTrailingSlash {
		writeRedirect(w, prefix+id+"/")
		return
	}

	remaining := segments[1:]
	if len(remaining) > 0 && remaining[0] == artifactCoverSegmentName {
		h.serveCover(w, r, id, remaining, isHead)
		return
	}
	var version *int
	if len(remaining) > 0 && strings.HasPrefix(remaining[0], "v") && len(remaining[0]) > 1 {
		if parsed, err := parsePositiveVersion(remaining[0][1:]); err == nil {
			version = &parsed
			remaining = remaining[1:]
			if len(remaining) == 0 && !hasTrailingSlash {
				writeRedirect(w, prefix+id+"/v"+strconv.Itoa(parsed)+"/")
				return
			}
		}
	}

	assetPath := ""
	if len(remaining) > 0 {
		assetPath = strings.Join(remaining, "/")
		if !store.IsSafeRelativePath(assetPath) {
			writeText(w, "Forbidden path", http.StatusBadRequest, isHead)
			return
		}
	}

	meta, metaErr := h.store.LoadMeta(id)
	if metaErr != nil {
		if errors.Is(metaErr, store.ErrInvalidArtifactID) {
			writeText(w, metaErr.Error(), http.StatusBadRequest, isHead)
			return
		}
		writeText(w, metaErr.Error(), http.StatusNotFound, isHead)
		return
	}
	filePath, mimeType, err := h.store.ResolveFile(id, version, assetPath)
	if err != nil {
		if errors.Is(err, store.ErrInvalidArtifactID) || errors.Is(err, store.ErrInvalidArtifactPath) {
			writeText(w, err.Error(), http.StatusBadRequest, isHead)
			return
		}
		writeText(w, err.Error(), http.StatusNotFound, isHead)
		return
	}

	file, err := os.Open(filePath)
	if err != nil {
		writeText(w, "Not Found", http.StatusNotFound, isHead)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.IsDir() {
		writeText(w, "Not Found", http.StatusNotFound, isHead)
		return
	}

	setFileHeaders(w, meta.Kind, mimeType)
	// ServeContent 负责 Range / 206 / 416 / HEAD 与流式输出，避免整文件读入内存
	http.ServeContent(w, r, info.Name(), time.Time{}, file)
}

// serveCover 只读返回 `/artifacts/<id>/.covers/v<N>.jpg` 网页封面（不加网页沙箱 CSP）。
func (h *Handler) serveCover(w http.ResponseWriter, r *http.Request, id string, remaining []string, isHead bool) {
	if len(remaining) != 2 {
		writeText(w, "Forbidden path", http.StatusBadRequest, isHead)
		return
	}
	version, ok := parseCoverFileName(remaining[1])
	if !ok {
		writeText(w, "Invalid cover version", http.StatusBadRequest, isHead)
		return
	}
	filePath, err := h.store.ResolveCover(id, version)
	if err != nil {
		if errors.Is(err, store.ErrInvalidArtifactID) || errors.Is(err, store.ErrInvalidArtifactPath) || errors.Is(err, store.ErrInvalidArtifactCover) {
			writeText(w, err.Error(), http.StatusBadRequest, isHead)
			return
		}
		writeText(w, err.Error(), http.StatusNotFound, isHead)
		return
	}
	file, err := os.Open(filePath)
	if err != nil {
		writeText(w, "Not Found", http.StatusNotFound, isHead)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.IsDir() {
		writeText(w, "Not Found", http.StatusNotFound, isHead)
		return
	}
	hdr := w.Header()
	hdr.Set("Content-Type", contentTypeImageJPEG)
	hdr.Set("X-Content-Type-Options", headerNoSniff)
	hdr.Set("Referrer-Policy", headerNoReferrer)
	hdr.Set("Cache-Control", headerNoStore)
	hdr.Set("Connection", headerConnectionClose)
	http.ServeContent(w, r, info.Name(), time.Time{}, file)
}

// parseCoverFileName 严格匹配 `v<正整数>.jpg`，返回对应版本号。
func parseCoverFileName(name string) (int, bool) {
	if !strings.HasPrefix(name, "v") || !strings.HasSuffix(name, ".jpg") {
		return 0, false
	}
	version, err := parsePositiveVersion(strings.TrimSuffix(strings.TrimPrefix(name, "v"), ".jpg"))
	if err != nil {
		return 0, false
	}
	return version, name == fmt.Sprintf("v%d.jpg", version)
}

func setFileHeaders(w http.ResponseWriter, kind, mimeType string) {
	h := w.Header()
	h.Set("Content-Type", mimeType)
	if kind == protocol.ArtifactKindWeb {
		h.Set("Content-Security-Policy", SandboxCSP)
	}
	h.Set("X-Content-Type-Options", headerNoSniff)
	h.Set("Referrer-Policy", headerNoReferrer)
	h.Set("Cache-Control", headerNoStore)
	h.Set("Connection", headerConnectionClose)
}

func extractRawPath(r *http.Request) string {
	raw := r.RequestURI
	if raw == "" {
		raw = r.URL.EscapedPath()
	}
	if idx := strings.IndexByte(raw, '?'); idx >= 0 {
		return raw[:idx]
	}
	return raw
}

func splitNonEmptySegments(s string) []string {
	parts := strings.Split(s, "/")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func parsePositiveVersion(s string) (int, error) {
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, strconv.ErrSyntax
		}
	}
	v, err := strconv.Atoi(s)
	if err != nil || v <= 0 {
		return 0, strconv.ErrSyntax
	}
	return v, nil
}

func writeRedirect(w http.ResponseWriter, location string) {
	h := w.Header()
	h.Set("Location", location)
	h.Set("Content-Length", "0")
	h.Set("Connection", headerConnectionClose)
	w.WriteHeader(http.StatusMovedPermanently)
}

func writeEmpty(w http.ResponseWriter, status int) {
	h := w.Header()
	h.Set("Content-Length", "0")
	h.Set("Connection", headerConnectionClose)
	w.WriteHeader(status)
}

func writeText(w http.ResponseWriter, message string, status int, headOnly bool) {
	writePayload(w, []byte(message), contentTypeTextPlain, status, headOnly)
}

func writePayload(w http.ResponseWriter, data []byte, mimeType string, status int, headOnly bool) {
	h := w.Header()
	h.Set("Content-Type", mimeType)
	h.Set("Content-Length", strconv.Itoa(len(data)))
	h.Set("Content-Security-Policy", SandboxCSP)
	h.Set("X-Content-Type-Options", headerNoSniff)
	h.Set("Referrer-Policy", headerNoReferrer)
	h.Set("Cache-Control", headerNoStore)
	h.Set("Connection", headerConnectionClose)
	w.WriteHeader(status)
	if !headOnly && len(data) > 0 {
		_, _ = w.Write(data)
	}
}
