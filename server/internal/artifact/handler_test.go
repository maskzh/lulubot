package artifact

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/maskzh/lulubot/server/internal/store"
)

func TestArtifactHandlerRoutesAndSandboxHeaders(t *testing.T) {
	as := store.NewArtifactStore(t.TempDir())
	htmlV1 := "<h1>v1</h1>"
	htmlV2 := "<h1>v2</h1>"
	if _, err := as.Publish(store.PublishParams{
		ID:    "calc",
		Title: "Calc",
		HTML:  &htmlV1,
		Files: map[string][]byte{"app.js": []byte("console.log(1)")},
	}); err != nil {
		t.Fatalf("发布 v1 失败: %v", err)
	}
	if _, err := as.Publish(store.PublishParams{
		ID:    "calc",
		Title: "Calc v2",
		HTML:  &htmlV2,
	}); err != nil {
		t.Fatalf("发布 v2 失败: %v", err)
	}

	h := NewHandler(as)

	// 非 /a/ 路径返回 426 Upgrade Required
	req := httptest.NewRequest(http.MethodGet, "/health", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUpgradeRequired {
		t.Fatalf("非 /a/ 应返回 426, got %d", rec.Code)
	}

	// POST 返回 405
	req = httptest.NewRequest(http.MethodPost, "/a/calc/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /a/ 应返回 405, got %d", rec.Code)
	}

	// 缺尾斜杠 301 重定向（/a/<id> 与 /a/<id>/v1）
	for _, tc := range []struct {
		uri  string
		want string
	}{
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

	// GET 最新版本入口与安全头校验
	req = httptest.NewRequest(http.MethodGet, "/a/calc/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != htmlV2 {
		t.Fatalf("GET /a/calc/ 结果异常: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSandboxHeaders(t, rec)

	// HEAD 不返回主体但带 Content-Length 与安全头
	req = httptest.NewRequest(http.MethodHead, "/a/calc/v1/app.js", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "application/javascript; charset=utf-8" {
		t.Fatalf("HEAD /a/calc/v1/app.js 异常: code=%d body=%d ct=%s", rec.Code, rec.Body.Len(), rec.Header().Get("Content-Type"))
	}
	assertSandboxHeaders(t, rec)

	// 路径穿越返回 400 且携带沙箱头
	req = httptest.NewRequest(http.MethodGet, "/a/calc/%2e%2e/meta.json", nil)
	req.RequestURI = "/a/calc/%2e%2e/meta.json"
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("路径穿越应返回 400, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)

	// 不存在的 Artifact 返回 404 且携带沙箱头
	req = httptest.NewRequest(http.MethodGet, "/a/missing/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("不存在的 Artifact 应返回 404, got %d", rec.Code)
	}
	assertSandboxHeaders(t, rec)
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
}
