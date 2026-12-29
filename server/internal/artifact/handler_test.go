package artifact

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/store"
)

func TestArtifactHandlerRoutesWebSandbox(t *testing.T) {
	cs := store.NewArtifactStore(t.TempDir())
	htmlV1 := "<h1>v1</h1>"
	htmlV2 := "<h1>v2</h1>"
	if _, err := cs.PublishArtifact(store.ArtifactPublishParams{
		ID:    "calc",
		Title: "Calc",
		HTML:  &htmlV1,
		Files: map[string][]byte{"app.js": []byte("console.log(1)")},
	}); err != nil {
		t.Fatalf("发布 v1 失败: %v", err)
	}
	if _, err := cs.PublishArtifact(store.ArtifactPublishParams{
		ID:    "calc",
		Title: "Calc v2",
		HTML:  &htmlV2,
	}); err != nil {
		t.Fatalf("发布 v2 失败: %v", err)
	}

	h := NewHandler(cs)

	// 非 /artifacts/ 路径（含旧 /a/ 前缀）返回 426 Upgrade Required
	for _, uri := range []string{"/health", "/other/calc/", "/a/calc/"} {
		req := httptest.NewRequest(http.MethodGet, uri, nil)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusUpgradeRequired {
			t.Fatalf("%s 应返回 426, got %d", uri, rec.Code)
		}
	}

	// POST 返回 405
	req := httptest.NewRequest(http.MethodPost, "/artifacts/calc/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /artifacts/ 应返回 405, got %d", rec.Code)
	}

	// 缺尾斜杠 301 重定向
	for _, tc := range []struct {
		uri  string
		want string
	}{
		{"/artifacts/calc", "/artifacts/calc/"},
		{"/artifacts/calc/v1", "/artifacts/calc/v1/"},
	} {
		req = httptest.NewRequest(http.MethodGet, tc.uri, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusMovedPermanently || rec.Header().Get("Location") != tc.want {
			t.Fatalf("%s 应 301 重定向至 %s: code=%d loc=%q", tc.uri, tc.want, rec.Code, rec.Header().Get("Location"))
		}
	}

	// GET /artifacts/ 最新版本入口与安全头校验
	req = httptest.NewRequest(http.MethodGet, "/artifacts/calc/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != htmlV2 {
		t.Fatalf("GET /artifacts/calc/ 结果异常: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSandboxHeaders(t, rec)

	// HEAD 不返回主体但带 Content-Length 与安全头
	req = httptest.NewRequest(http.MethodHead, "/artifacts/calc/v1/app.js", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "application/javascript; charset=utf-8" {
		t.Fatalf("HEAD /artifacts/calc/v1/app.js 异常: code=%d body=%d ct=%s", rec.Code, rec.Body.Len(), rec.Header().Get("Content-Type"))
	}
	assertSandboxHeaders(t, rec)

	// 路径穿越返回 400 且携带沙箱头
	req = httptest.NewRequest(http.MethodGet, "/artifacts/calc/%2e%2e/meta.json", nil)
	req.RequestURI = "/artifacts/calc/%2e%2e/meta.json"
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("路径穿越应返回 400, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)

	// 不存在的内容返回 404 且携带安全头
	req = httptest.NewRequest(http.MethodGet, "/artifacts/missing/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("不存在的内容应返回 404, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)
}

func TestArtifactHandlerMediaMIMEAndRangeStreaming(t *testing.T) {
	cs := store.NewArtifactStore(t.TempDir())
	h := NewHandler(cs)

	video, err := cs.CreateSingleFile("video", store.ArtifactMediaParams{
		Data: []byte("0123456789"), Extension: ".mp4", MimeType: "video/mp4", Title: "视频",
	})
	if err != nil {
		t.Fatalf("创建视频失败: %v", err)
	}
	videoPath := "/artifacts/" + video.ID + "/v1/content.mp4"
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
	image, err := cs.CreateSingleFile("image", store.ArtifactMediaParams{Data: []byte("png"), Extension: ".png", MimeType: "image/png", Title: "图片"})
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}
	req = httptest.NewRequest(http.MethodGet, "/artifacts/"+image.ID+"/v1/content.png", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "image/png" || rec.Body.String() != "png" {
		t.Fatalf("图片响应异常: code=%d ct=%q body=%q", rec.Code, rec.Header().Get("Content-Type"), rec.Body.String())
	}
	custom, err := cs.CreateSingleFile("model-3d", store.ArtifactMediaParams{Data: []byte("glb"), Extension: ".glb", Title: "模型"})
	if err != nil {
		t.Fatalf("创建扩展类型失败: %v", err)
	}
	req = httptest.NewRequest(http.MethodGet, "/artifacts/"+custom.ID+"/v1/content.glb", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/octet-stream" || rec.Body.String() != "glb" {
		t.Fatalf("扩展类型响应异常: code=%d ct=%q body=%q", rec.Code, rec.Header().Get("Content-Type"), rec.Body.String())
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

func TestArtifactHandlerCoverReadOnlyRoute(t *testing.T) {
	cs := store.NewArtifactStore(t.TempDir())
	html := "<h1>cover</h1>"
	if _, err := cs.PublishArtifact(store.ArtifactPublishParams{ID: "calc", Title: "Calc", HTML: &html}); err != nil {
		t.Fatalf("发布网页失败: %v", err)
	}
	cover := []byte{0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 0xFF, 0xD9}
	if saved, err := cs.SaveCover("calc", 1, cover); err != nil || !saved {
		t.Fatalf("保存封面失败: saved=%v err=%v", saved, err)
	}
	h := NewHandler(cs)

	// GET 流式返回 JPEG，不带沙箱 CSP，保留 nosniff 与 Referrer-Policy
	req := httptest.NewRequest(http.MethodGet, "/artifacts/calc/.covers/v1.jpg", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Equal(rec.Body.Bytes(), cover) {
		t.Fatalf("GET 封面异常: code=%d body=%v", rec.Code, rec.Body.Bytes())
	}
	if rec.Header().Get("Content-Type") != "image/jpeg" || rec.Header().Get("X-Content-Type-Options") != headerNoSniff ||
		rec.Header().Get("Referrer-Policy") != headerNoReferrer || rec.Header().Get("Content-Security-Policy") != "" {
		t.Fatalf("封面响应头不符: %+v", rec.Header())
	}

	// HEAD 带 Content-Length 且无主体
	req = httptest.NewRequest(http.MethodHead, "/artifacts/calc/.covers/v1.jpg", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "image/jpeg" ||
		rec.Header().Get("Content-Length") != strconv.Itoa(len(cover)) {
		t.Fatalf("HEAD 封面异常: code=%d body=%d header=%+v", rec.Code, rec.Body.Len(), rec.Header())
	}

	// 写操作仍 405
	req = httptest.NewRequest(http.MethodPost, "/artifacts/calc/.covers/v1.jpg", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST 封面应 405, got %d", rec.Code)
	}
	req = httptest.NewRequest(http.MethodPut, "/artifacts/calc/.covers/v1.jpg", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("PUT 封面应 405, got %d", rec.Code)
	}

	// 非法版本名、越界路径、缺失封面一律拒绝
	for _, uri := range []string{
		"/artifacts/calc/.covers/v0.jpg",
		"/artifacts/calc/.covers/v-1.jpg",
		"/artifacts/calc/.covers/v01.jpg",
		"/artifacts/calc/.covers/v1.png",
		"/artifacts/calc/.covers/v1.jpg/extra",
		"/artifacts/calc/.covers/../meta.json",
		"/artifacts/calc/.covers/v2.jpg",
	} {
		req = httptest.NewRequest(http.MethodGet, uri, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code == http.StatusOK {
			t.Fatalf("%s 不应返回 200: code=%d body=%q", uri, rec.Code, rec.Body.String())
		}
	}
	// 编码路径穿越不能绕过
	req = httptest.NewRequest(http.MethodGet, "/artifacts/calc/.covers/%2e%2e/meta.json", nil)
	req.RequestURI = "/artifacts/calc/.covers/%2e%2e/meta.json"
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("编码路径穿越应返回 400, got %d", rec.Code)
	}
}
