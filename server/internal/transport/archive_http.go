package transport

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/archive"
)

// Bot 归档 HTTP 接口路径与限制常量。
const (
	// ArchiveBotsAPIPrefix Bot 归档管理 HTTP API 路径前缀。
	ArchiveBotsAPIPrefix = "/api/v1/bots/"
	// archiveImportPath Bot 归档导入端点完整路径。
	archiveImportPath = "/api/v1/bots/import"
	// archiveExportSuffix Bot 归档导出端点后缀。
	archiveExportSuffix = "/export"
	// maxArchiveUploadBytes HTTP 导入接口允许接收的最大归档压缩包体积（256 MiB）。
	maxArchiveUploadBytes int64 = 256 * 1024 * 1024
	// bearerAuthPrefix HTTP Bearer 鉴权头前缀。
	bearerAuthPrefix = "Bearer "
)

// ArchiveHandler 由业务引擎实现的 Bot 归档导出与导入能力接口。
type ArchiveHandler interface {
	ExportBotArchive(ctx context.Context, botID string, w io.Writer, opts archive.ExportOptions) (archive.Manifest, error)
	ImportBotArchive(ctx context.Context, r io.Reader, opts archive.ImportOptions) (archive.ImportResult, error)
}

func (s *Server) serveArchiveHTTP(w http.ResponseWriter, r *http.Request) {
	if s.cfg.ArchiveHandler == nil {
		writeArchiveJSONError(w, http.StatusNotImplemented, "当前服务端未启用 Bot 归档能力")
		return
	}
	// 与 /v1 WebSocket 一致：拒绝浏览器跨站请求
	if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" {
		writeArchiveJSONError(w, http.StatusForbidden, "forbidden origin")
		return
	}
	if !s.authorizeArchiveRequest(r) {
		writeArchiveJSONError(w, http.StatusUnauthorized, errMsgInvalidToken)
		return
	}

	rawPath := r.URL.Path
	if rawPath == archiveImportPath {
		if r.Method != http.MethodPost {
			writeArchiveJSONError(w, http.StatusMethodNotAllowed, "仅支持 POST 方法")
			return
		}
		s.handleBotImportHTTP(w, r)
		return
	}

	if strings.HasPrefix(rawPath, ArchiveBotsAPIPrefix) && strings.HasSuffix(rawPath, archiveExportSuffix) {
		if r.Method != http.MethodGet {
			writeArchiveJSONError(w, http.StatusMethodNotAllowed, "仅支持 GET 方法")
			return
		}
		rawBotID := strings.TrimSuffix(strings.TrimPrefix(rawPath, ArchiveBotsAPIPrefix), archiveExportSuffix)
		botID, err := url.PathUnescape(rawBotID)
		if err != nil || strings.TrimSpace(botID) == "" || strings.Contains(botID, "/") {
			writeArchiveJSONError(w, http.StatusBadRequest, "无效的 Bot ID")
			return
		}
		s.handleBotExportHTTP(w, r, botID)
		return
	}

	writeArchiveJSONError(w, http.StatusNotFound, "未找到对应的归档接口")
}

func (s *Server) authorizeArchiveRequest(r *http.Request) bool {
	if s.cfg.Token == "" {
		return true
	}
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(auth, bearerAuthPrefix) {
		return false
	}
	provided := strings.TrimSpace(strings.TrimPrefix(auth, bearerAuthPrefix))
	return subtle.ConstantTimeCompare([]byte(provided), []byte(s.cfg.Token)) == 1
}

func (s *Server) handleBotExportHTTP(w http.ResponseWriter, r *http.Request, botID string) {
	q := r.URL.Query()
	includeGeneratedContentsRaw := q.Get("generatedContents")
	if includeGeneratedContentsRaw == "" {
		// 兼容旧客户端 artifacts 查询参数
		includeGeneratedContentsRaw = q.Get("artifacts")
	}
	includeGeneratedContents := parseBoolQueryDefault(includeGeneratedContentsRaw, true)
	includeSecrets := parseBoolQueryDefault(q.Get("includeSecrets"), false)

	tmp, err := os.CreateTemp("", "lulubot-export-*.tar.gz")
	if err != nil {
		writeArchiveJSONError(w, http.StatusInternalServerError, "创建导出临时文件失败")
		return
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)

	_, exportErr := s.cfg.ArchiveHandler.ExportBotArchive(r.Context(), botID, tmp, archive.ExportOptions{
		IncludeGeneratedContents: includeGeneratedContents,
		IncludeSecrets:           includeSecrets,
	})
	if exportErr != nil {
		_ = tmp.Close()
		status := http.StatusInternalServerError
		if errors.Is(exportErr, archive.ErrBotNotFound) {
			status = http.StatusNotFound
		}
		writeArchiveJSONError(w, status, exportErr.Error())
		return
	}
	info, statErr := tmp.Stat()
	if statErr != nil {
		_ = tmp.Close()
		writeArchiveJSONError(w, http.StatusInternalServerError, "读取导出文件信息失败")
		return
	}
	if _, seekErr := tmp.Seek(0, io.SeekStart); seekErr != nil {
		_ = tmp.Close()
		writeArchiveJSONError(w, http.StatusInternalServerError, "重置导出文件读取位置失败")
		return
	}
	defer tmp.Close()

	fileName := sanitizeExportFileName(botID) + archive.ArchiveFileExtension
	w.Header().Set("Content-Type", "application/gzip")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"`, fileName))
	w.Header().Set("Content-Length", strconv.FormatInt(info.Size(), 10))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, tmp)
}

func (s *Server) handleBotImportHTTP(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	opts := archive.ImportOptions{
		Mode:             archive.ImportMode(strings.TrimSpace(q.Get("mode"))),
		TargetAgentID:    strings.TrimSpace(q.Get("agent")),
		NewName:          strings.TrimSpace(q.Get("name")),
		EnableSchedules:  parseBoolQueryDefault(q.Get("enableSchedules"), false),
		EnableIMChannels: parseBoolQueryDefault(q.Get("enableIM"), false),
	}
	limitedBody := http.MaxBytesReader(w, r.Body, maxArchiveUploadBytes)
	defer limitedBody.Close()

	result, err := s.cfg.ArchiveHandler.ImportBotArchive(r.Context(), limitedBody, opts)
	if err != nil {
		status := http.StatusInternalServerError
		switch {
		case errors.Is(err, archive.ErrBotAlreadyExists):
			status = http.StatusConflict
		case errors.Is(err, archive.ErrInvalidArchive), errors.Is(err, archive.ErrInvalidImportMode):
			status = http.StatusBadRequest
		case errors.Is(err, archive.ErrNoAvailableAgent):
			status = http.StatusUnprocessableEntity
		}
		writeArchiveJSONError(w, status, err.Error())
		return
	}
	writeArchiveJSON(w, http.StatusOK, result)
}

func parseBoolQueryDefault(raw string, def bool) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return def
	}
	v, err := strconv.ParseBool(trimmed)
	if err != nil {
		return def
	}
	return v
}

func sanitizeExportFileName(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "bot"
	}
	return b.String()
}

func writeArchiveJSONError(w http.ResponseWriter, status int, message string) {
	writeArchiveJSON(w, status, map[string]string{"error": message})
}

func writeArchiveJSON(w http.ResponseWriter, status int, payload any) {
	data, _ := json.Marshal(payload)
	data = append(data, '\n')
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}
