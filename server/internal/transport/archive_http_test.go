package transport

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/maskzh/lulubot/server/internal/archive"
)

type stubArchiveHandler struct {
	exportErr  error
	exportData []byte
	importRes  archive.ImportResult
	importErr  error
	lastBotID  string
	lastExport archive.ExportOptions
	lastImport archive.ImportOptions
}

func (s *stubArchiveHandler) ExportBotArchive(_ context.Context, botID string, w io.Writer, opts archive.ExportOptions) (archive.Manifest, error) {
	s.lastBotID = botID
	s.lastExport = opts
	if s.exportErr != nil {
		return archive.Manifest{}, s.exportErr
	}
	_, _ = w.Write(s.exportData)
	return archive.Manifest{FormatVersion: archive.FormatVersion, BotID: botID}, nil
}

func (s *stubArchiveHandler) ImportBotArchive(_ context.Context, r io.Reader, opts archive.ImportOptions) (archive.ImportResult, error) {
	_, _ = io.ReadAll(r)
	s.lastImport = opts
	if s.importErr != nil {
		return archive.ImportResult{}, s.importErr
	}
	return s.importRes, nil
}

func TestArchiveHTTP_AuthAndRoutes(t *testing.T) {
	stub := &stubArchiveHandler{
		exportData: []byte("GZIPBYTES"),
		importRes: archive.ImportResult{
			Bot:  archive.BotSummary{ID: "bot-1", Name: "Lumi", AgentID: "pi"},
			Mode: archive.ImportModeClone,
		},
	}
	srv := NewServer(ServerConfig{
		Token:          "secret-123",
		ArchiveHandler: stub,
	})
	handler := srv.HTTPHandler()

	// 1. 拒绝浏览器 Origin
	req := httptest.NewRequest(http.MethodGet, "/api/v1/bots/bot-1/export", nil)
	req.Header.Set("Origin", "https://evil.example")
	req.Header.Set("Authorization", "Bearer secret-123")
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("携带 Origin 应返回 403，实际 %d", rec.Code)
	}

	// 2. 拒绝缺失/错误 Token
	req = httptest.NewRequest(http.MethodGet, "/api/v1/bots/bot-1/export", nil)
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("缺少 Token 应返回 401，实际 %d", rec.Code)
	}

	// 3. 导出成功
	req = httptest.NewRequest(http.MethodGet, "/api/v1/bots/bot-1/export?generatedContents=true&includeSecrets=false", nil)
	req.Header.Set("Authorization", "Bearer secret-123")
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "GZIPBYTES" {
		t.Fatalf("导出失败：code=%d body=%q", rec.Code, rec.Body.String())
	}
	if stub.lastBotID != "bot-1" || !stub.lastExport.IncludeGeneratedContents || stub.lastExport.IncludeSecrets {
		t.Fatalf("导出参数解析错误：bot=%s opts=%+v", stub.lastBotID, stub.lastExport)
	}

	// 4. 导出不存在返回 404
	stub.exportErr = archive.ErrBotNotFound
	req = httptest.NewRequest(http.MethodGet, "/api/v1/bots/missing/export", nil)
	req.Header.Set("Authorization", "Bearer secret-123")
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("导出不存在应返回 404，实际 %d", rec.Code)
	}
	stub.exportErr = nil

	// 5. 导入成功
	req = httptest.NewRequest(http.MethodPost, "/api/v1/bots/import?mode=clone&agent=pi&name=LumiCopy", bytes.NewReader([]byte("BODY")))
	req.Header.Set("Authorization", "Bearer secret-123")
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("导入失败：code=%d body=%s", rec.Code, rec.Body.String())
	}
	var got archive.ImportResult
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("解析导入响应 JSON 失败：%v", err)
	}
	if stub.lastImport.Mode != archive.ImportModeClone || stub.lastImport.TargetAgentID != "pi" || stub.lastImport.NewName != "LumiCopy" {
		t.Fatalf("导入参数解析错误：%+v", stub.lastImport)
	}

	// 6. 导入冲突返回 409
	stub.importErr = archive.ErrBotAlreadyExists
	req = httptest.NewRequest(http.MethodPost, "/api/v1/bots/import", bytes.NewReader([]byte("BODY")))
	req.Header.Set("Authorization", "Bearer secret-123")
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict {
		t.Fatalf("重复导入应返回 409，实际 %d", rec.Code)
	}
}
