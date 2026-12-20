package mcp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestMagpieToolsGating(t *testing.T) {
	bot := protocol.Bot{ID: "bot-magpie", Name: "M", WorkspacePath: t.TempDir()}

	// 未传 Magpie 配置时不出现任何 Magpie 工具。
	tb := NewToolbox(ToolboxConfig{Caller: bot})
	for _, tool := range tb.Tools() {
		if strings.HasPrefix(tool.Name, "magpie_") {
			t.Fatalf("未启用 Magpie 扩展不应出现工具 %s", tool.Name)
		}
	}

	cfg := &MagpieConfig{BaseURL: "http://127.0.0.1:3425"}
	tb = NewToolbox(ToolboxConfig{Caller: bot, Magpie: cfg})
	if !hasTool(tb, "magpie_generate_image") || !hasTool(tb, "magpie_generate_video") || !hasTool(tb, "magpie_generation_result") || !hasTool(tb, "magpie_web_search") || !hasTool(tb, "magpie_web_fetch") {
		t.Fatalf("启用 Magpie 后应列出全部工具: %v", toolNames(tb))
	}

	// 关闭生视频：generate_video 消失，但 generation_result 因生图仍开启而保留。
	botNoVideo := bot
	botNoVideo.DisabledToolGroups = []string{protocol.ToolGroupMagpieVideo}
	tb = NewToolbox(ToolboxConfig{Caller: botNoVideo, Magpie: cfg})
	if hasTool(tb, "magpie_generate_video") {
		t.Fatal("关闭生视频后不应出现 magpie_generate_video")
	}
	if !hasTool(tb, "magpie_generation_result") {
		t.Fatal("生图仍开启时应保留 magpie_generation_result")
	}

	// 生图和生视频都关闭：generation_result 也消失。
	botNoGen := bot
	botNoGen.DisabledToolGroups = []string{protocol.ToolGroupMagpieImage, protocol.ToolGroupMagpieVideo}
	tb = NewToolbox(ToolboxConfig{Caller: botNoGen, Magpie: cfg})
	if hasTool(tb, "magpie_generation_result") || hasTool(tb, "magpie_generate_image") {
		t.Fatal("生图和生视频都关闭时不应出现生成相关工具")
	}
	if !hasTool(tb, "magpie_web_search") {
		t.Fatal("搜索能力不应受生图/生视频开关影响")
	}
	if _, err := tb.Call(context.Background(), "magpie_generate_image", `{"prompt":"x"}`); err == nil || !strings.Contains(err.Error(), "未对当前 Bot 开启") {
		t.Fatalf("关闭的能力调用应被拦截: %v", err)
	}
}

func TestMagpieProxyAndSaveImage(t *testing.T) {
	pngData := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 1, 2, 3, 4}
	var gotAuth string
	mcpSrv := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "fake-magpie", Version: "1"}, nil)
	mcpSrv.AddTool(
		&sdkmcp.Tool{Name: "generate_image", Description: "fake", InputSchema: json.RawMessage(`{"type":"object"}`)},
		func(_ context.Context, req *sdkmcp.CallToolRequest) (*sdkmcp.CallToolResult, error) {
			return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{
				&sdkmcp.TextContent{Text: "图片已生成"},
				&sdkmcp.ImageContent{Data: pngData, MIMEType: "image/png"},
			}}, nil
		},
	)
	handler := sdkmcp.NewStreamableHTTPHandler(func(*http.Request) *sdkmcp.Server { return mcpSrv }, &sdkmcp.StreamableHTTPOptions{Stateless: true})
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.URL.Path, "/mcp/magpie/") {
			http.NotFound(w, r)
			return
		}
		gotAuth = r.Header.Get("Authorization")
		handler.ServeHTTP(w, r)
	}))
	defer httpSrv.Close()

	bot := protocol.Bot{ID: "bot-magpie-proxy", Name: "M", WorkspacePath: t.TempDir()}
	cfg := &MagpieConfig{BaseURL: httpSrv.URL, APIKey: func() string { return "sk-magpie-test" }}
	tb := NewToolbox(ToolboxConfig{Caller: bot, Magpie: cfg})
	out, err := tb.Call(context.Background(), "magpie_generate_image", `{"prompt":"一只猫"}`)
	if err != nil {
		t.Fatalf("代理生图失败: %v", err)
	}
	if gotAuth != "Bearer sk-magpie-test" {
		t.Fatalf("应携带 Magpie API Key，实际=%q", gotAuth)
	}
	if !strings.Contains(out, "图片已生成") || !strings.Contains(out, "已保存到本地") {
		t.Fatalf("返回文本不完整: %s", out)
	}
	matches := strings.SplitAfter(out, "- `")
	if len(matches) < 2 {
		t.Fatalf("未返回保存路径: %s", out)
	}
	path := strings.TrimSuffix(strings.SplitN(matches[1], "`", 2)[0], "`")
	data, err := os.ReadFile(path)
	if err != nil || string(data) != string(pngData) {
		t.Fatalf("保存的图片内容不符: path=%s err=%v len=%d", path, err, len(data))
	}
}

func hasTool(tb *Toolbox, name string) bool {
	for _, tool := range tb.Tools() {
		if tool.Name == name {
			return true
		}
	}
	return false
}

func toolNames(tb *Toolbox) []string {
	names := make([]string, 0, len(tb.Tools()))
	for _, tool := range tb.Tools() {
		names = append(names, tool.Name)
	}
	return names
}
