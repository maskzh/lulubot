package generatedcontent

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/store"
)

func TestGeneratedContentHandlerRoutesWebSandboxAndLegacyAlias(t *testing.T) {
	cs := store.NewGeneratedContentStore(t.TempDir())
	htmlV1 := "<h1>v1</h1>"
	htmlV2 := "<h1>v2</h1>"
	if _, err := cs.PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:    "calc",
		Title: "Calc",
		HTML:  &htmlV1,
		Files: map[string][]byte{"app.js": []byte("console.log(1)")},
	}); err != nil {
		t.Fatalf("发布 v1 失败: %v", err)
	}
	if _, err := cs.PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:    "calc",
		Title: "Calc v2",
		HTML:  &htmlV2,
	}); err != nil {
		t.Fatalf("发布 v2 失败: %v", err)
	}

	h := NewHandler(cs)

	// 非 /generated-content/、/a/ 路径返回 426 Upgrade Required
	for _, uri := range []string{"/health", "/other/calc/"} {
		req := httptest.NewRequest(http.MethodGet, uri, nil)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusUpgradeRequired {
			t.Fatalf("%s 应返回 426, got %d", uri, rec.Code)
		}
	}

	// POST 返回 405
	req := httptest.NewRequest(http.MethodPost, "/generated-content/calc/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /generated-content/ 应返回 405, got %d", rec.Code)
	}

	// 缺尾斜杠 301 重定向（/generated-content 与兼容 /a）
	for _, tc := range []struct {
		uri  string
		want string
	}{
		{"/generated-content/calc", "/generated-content/calc/"},
		{"/generated-content/calc/v1", "/generated-content/calc/v1/"},
		{"/a/calc", "/a/calc/"},
		{"/a/calc/v1", "/a/calc/v1/"},
	} {
		req = httptest.NewRequest(http.MethodGet, tc.uri, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusMovedPermanently || rec.Header().Get("Location") != tc.want {
			t.Fatalf("%s 应 301 重定向至 %s: code=%d loc=%q", tc.uri, tc.want, rec.Code, rec.Header().Get("Location"))
		}
	}

	// GET /generated-content/ 最新版本入口与安全头校验
	req = httptest.NewRequest(http.MethodGet, "/generated-content/calc/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != htmlV2 {
		t.Fatalf("GET /generated-content/calc/ 结果异常: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSandboxHeaders(t, rec)

	// 旧 /a/ 链接为兼容别名，继续从统一内容库读取
	req = httptest.NewRequest(http.MethodGet, "/a/calc/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != htmlV2 {
		t.Fatalf("GET /a/calc/ 别名异常: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSandboxHeaders(t, rec)

	// HEAD 不返回主体但带 Content-Length 与安全头
	req = httptest.NewRequest(http.MethodHead, "/generated-content/calc/v1/app.js", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "application/javascript; charset=utf-8" {
		t.Fatalf("HEAD /generated-content/calc/v1/app.js 异常: code=%d body=%d ct=%s", rec.Code, rec.Body.Len(), rec.Header().Get("Content-Type"))
	}
	assertSandboxHeaders(t, rec)

	// 路径穿越返回 400 且携带沙箱头
	req = httptest.NewRequest(http.MethodGet, "/generated-content/calc/%2e%2e/meta.json", nil)
	req.RequestURI = "/generated-content/calc/%2e%2e/meta.json"
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("路径穿越应返回 400, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)

	// 不存在的内容返回 404 且携带安全头
	req = httptest.NewRequest(http.MethodGet, "/generated-content/missing/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("不存在的内容应返回 404, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)
}

func TestGeneratedContentHandlerMediaMIMEAndRangeStreaming(t *testing.T) {
	cs := store.NewGeneratedContentStore(t.TempDir())
	h := NewHandler(cs)

	video, err := cs.CreateSingleFile("video", store.GeneratedContentMediaParams{
		Data: []byte("0123456789"), Extension: ".mp4", MimeType: "video/mp4", Title: "视频",
	})
	if err != nil {
		t.Fatalf("创建视频失败: %v", err)
	}
	videoPath := "/generated-content/" + video.ID + "/v1/content.mp4"
	req := httptest.NewRequest(http.MethodGet, videoPath, nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "0123456789" {
		t.Fatalf("GET 视频异常: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Content-Type") != "video/mp4" || rec.Header().Get("Accept-Ranges") != "bytes" {
		t.Fatalf("视频响应头不符: ct=%q accept-ranges=%q", rec.Header().Get("Content-Type"), rec.Header().Get("Accept-Ranges"))
	}
	if rec.Header().Get("Content-Security-Policy") != "" {
		t.Fatalf("非网页媒体不应附加沙箱 CSP: %q", rec.Header().Get("Content-Security-Policy"))
	}

	// HTTP Range 206 / Content-Range / Accept-Ranges
	req = httptest.NewRequest(http.MethodGet, videoPath, nil)
	req.Header.Set("Range", "bytes=2-5")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusPartialContent || rec.Body.String() != "2345" {
		t.Fatalf("Range 请求应返回 206 与对应片段: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Content-Range") != "bytes 2-5/10" || rec.Header().Get("Content-Length") != "4" {
		t.Fatalf("Range 响应头不符: content-range=%q length=%q", rec.Header().Get("Content-Range"), rec.Header().Get("Content-Length"))
	}

	// 开放式 Range bytes=7-
	req = httptest.NewRequest(http.MethodGet, videoPath, nil)
	req.Header.Set("Range", "bytes=7-")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusPartialContent || rec.Body.String() != "789" || rec.Header().Get("Content-Range") != "bytes 7-9/10" {
		t.Fatalf("开放式 Range 结果不符: code=%d body=%q range=%q", rec.Code, rec.Body.String(), rec.Header().Get("Content-Range"))
	}

	// 越界 Range 返回 416
	req = httptest.NewRequest(http.MethodGet, videoPath, nil)
	req.Header.Set("Range", "bytes=100-200")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestedRangeNotSatisfiable {
		t.Fatalf("越界 Range 应返回 416, got %d", rec.Code)
	}

	// 图片按 MIME 返回；未知 kind 也走同一路由并可读取
	image, err := cs.CreateSingleFile("image", store.GeneratedContentMediaParams{Data: []byte("png"), Extension: ".png", MimeType: "image/png", Title: "图片"})
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}
	req = httptest.NewRequest(http.MethodGet, "/generated-content/"+image.ID+"/v1/content.png", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "image/png" || rec.Body.String() != "png" {
		t.Fatalf("图片响应异常: code=%d ct=%q body=%q", rec.Code, rec.Header().Get("Content-Type"), rec.Body.String())
	}
	custom, err := cs.CreateSingleFile("model-3d", store.GeneratedContentMediaParams{Data: []byte("glb"), Extension: ".glb", Title: "模型"})
	if err != nil {
		t.Fatalf("创建扩展类型失败: %v", err)
	}
	req = httptest.NewRequest(http.MethodGet, "/generated-content/"+custom.ID+"/v1/content.glb", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/octet-stream" || rec.Body.String() != "glb" {
		t.Fatalf("扩展类型响应异常: code=%d ct=%q body=%q", rec.Code, rec.Header().Get("Content-Type"), rec.Body.String())
	}
}

func TestGeneratedContentHandlerLazyMigratesLegacyArtifactOnFirstAccess(t *testing.T) {
	root := t.TempDir()
	legacyDir := filepath.Join(root, "artifacts", "legacy-page", "v1")
	if err := os.MkdirAll(legacyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyDir, "index.html"), []byte("<h1>legacy</h1>"), 0o644); err != nil {
		t.Fatal(err)
	}
	meta := map[string]any{
		"id": "legacy-page", "title": "旧网页", "currentVersion": 1,
		"versions":  []map[string]any{{"version": 1, "createdAt": "2026-12-01T08:00:00Z", "entryFile": "index.html", "fileCount": 1, "totalBytes": 18}},
		"createdAt": "2026-12-01T08:00:00Z", "updatedAt": "2026-12-01T08:00:00Z",
	}
	data, _ := json.Marshal(meta)
	if err := os.WriteFile(filepath.Join(root, "artifacts", "legacy-page", "meta.json"), data, 0o644); err != nil {
		t.Fatal(err)
	}

	cs := store.NewGeneratedContentStore(root)
	h := NewHandler(cs)
	req := httptest.NewRequest(http.MethodGet, "/a/legacy-page/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "<h1>legacy</h1>" {
		t.Fatalf("旧链接首次访问应懒迁移并正常返回: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if _, err := os.Stat(filepath.Join(root, "generated-content", "legacy-page", "meta.json")); err != nil {
		t.Fatalf("首次访问应迁移到 generated-content/: %v", err)
	}
	migrated, err := cs.LoadMeta("legacy-page")
	if err != nil || migrated.Kind != "web" {
		t.Fatalf("懒迁移后应补齐 kind=web: meta=%+v err=%v", migrated, err)
	}
}

func assertSandboxHeaders(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	if rec.Header().Get("Content-Security-Policy") != SandboxCSP {
		t.Fatalf("CSP 头不符: %q", rec.Header().Get("Content-Security-Policy"))
	}
	if rec.Header().Get("X-Content-Type-Options") != headerNoSniff {
		t.Fatalf("X-Content-Type-Options 不符: %q", rec.Header().Get("X-Content-Type-Options"))
	}
	if rec.Header().Get("Referrer-Policy") != headerNoReferrer {
		t.Fatalf("Referrer-Policy 不符: %q", rec.Header().Get("Referrer-Policy"))
	}
	if rec.Header().Get("Cache-Control") != headerNoStore {
		t.Fatalf("Cache-Control 不符: %q", rec.Header().Get("Cache-Control"))
	}
	if !strings.Contains(rec.Header().Get("Content-Type"), "text/html") && rec.Code == http.StatusOK && rec.Body.Len() > 0 {
		t.Fatalf("HTML 响应 Content-Type 不符: %q", rec.Header().Get("Content-Type"))
	}
}
