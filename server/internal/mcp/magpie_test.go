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
	"github.com/maskzh/lulubot/server/internal/store"
)

func newMagpieProviders(baseURL string, apiKey func() string) *ProviderRegistry {
	cfg := &MagpieProviderConfig{BaseURL: baseURL, APIKey: apiKey}
	registry := NewProviderRegistry()
	registry.RegisterGeneration(NewMagpieGenerationProvider(cfg))
	registry.RegisterSearch(NewMagpieSearchProvider(cfg))
	return registry
}

func TestGenerationAndSearchToolsGating(t *testing.T) {
	bot := protocol.Bot{ID: "bot-gen", Name: "M", WorkspacePath: t.TempDir()}

	// 未注册 provider 时不出现生成 / 搜索工具。
	tb := NewToolbox(ToolboxConfig{Caller: bot})
	for _, name := range []string{"artifact_image_generate", "artifact_video_generate", "artifact_generation_wait", "web_search", "web_fetch"} {
		if hasTool(tb, name) {
			t.Fatalf("未注册 provider 不应出现工具 %s", name)
		}
	}
	for _, tool := range tb.Tools() {
		if strings.HasPrefix(tool.Name, "magpie_") {
			t.Fatalf("公共工具层不应暴露 magpie_ 前缀工具 %s", tool.Name)
		}
	}

	providers := newMagpieProviders("http://127.0.0.1:3425", nil)
	tb = NewToolbox(ToolboxConfig{Caller: bot, Providers: providers})
	for _, name := range []string{"artifact_image_generate", "artifact_video_generate", "artifact_generation_wait", "web_search", "web_fetch"} {
		if !hasTool(tb, name) {
			t.Fatalf("注册 provider 后应列出工具 %s: %v", name, toolNames(tb))
		}
	}
	for _, tool := range tb.Tools() {
		if strings.HasPrefix(tool.Name, "magpie_") {
			t.Fatalf("公共工具层不应暴露 magpie_ 前缀工具 %s", tool.Name)
		}
	}

	// 关闭生视频：generate_video 消失，但 generation_result 因生图仍开启而保留。
	botNoVideo := bot
	botNoVideo.DisabledToolGroups = []string{protocol.ToolGroupArtifactVideo}
	tb = NewToolbox(ToolboxConfig{Caller: botNoVideo, Providers: providers})
	if hasTool(tb, "artifact_video_generate") {
		t.Fatal("关闭生视频后不应出现 artifact_video_generate")
	}
	if !hasTool(tb, "artifact_generation_wait") {
		t.Fatal("生图仍开启时应保留 artifact_generation_wait")
	}

	// 生图和生视频都关闭：generation_result 也消失。
	botNoGen := bot
	botNoGen.DisabledToolGroups = []string{protocol.ToolGroupArtifactImage, protocol.ToolGroupArtifactVideo}
	tb = NewToolbox(ToolboxConfig{Caller: botNoGen, Providers: providers})
	if hasTool(tb, "artifact_generation_wait") || hasTool(tb, "artifact_image_generate") || hasTool(tb, "artifact_video_generate") {
		t.Fatal("生图和生视频都关闭时不应出现生成相关工具")
	}
	if !hasTool(tb, "web_search") || !hasTool(tb, "web_fetch") {
		t.Fatal("搜索能力不应受生图/生视频开关影响")
	}
	if _, err := tb.Call(context.Background(), "artifact_image_generate", `{"prompt":"x"}`); err == nil || !strings.Contains(err.Error(), "未对当前 Bot 开启") {
		t.Fatalf("关闭的能力调用应被拦截: %v", err)
	}
}

func TestMagpieProviderProxyAndSaveToArtifactStore(t *testing.T) {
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

	artifacts := store.NewArtifactStore(t.TempDir())
	bot := protocol.Bot{ID: "bot-magpie-proxy", Name: "M", WorkspacePath: t.TempDir()}
	providers := newMagpieProviders(httpSrv.URL, func() string { return "sk-magpie-test" })
	tb := NewToolbox(ToolboxConfig{Caller: bot, Artifacts: artifacts, Providers: providers})
	out, err := tb.Call(context.Background(), "artifact_image_generate", `{"prompt":"一只橘猫坐在窗台上看日落，光线温暖柔和","model":"test/image-model"}`)
	if err != nil {
		t.Fatalf("代理生图失败: %v", err)
	}
	if gotAuth != "Bearer sk-magpie-test" {
		t.Fatalf("应携带 Magpie API Key，实际=%q", gotAuth)
	}
	if !strings.Contains(out, "图片已生成") || !strings.Contains(out, "已生成制品") || !strings.Contains(out, "![") || !strings.Contains(out, "](artifact://") || !strings.Contains(out, "仅供文件操作") {
		t.Fatalf("返回文本不完整: %s", out)
	}
	matches := strings.SplitAfter(out, "本机路径：`")
	if len(matches) < 2 {
		t.Fatalf("未返回保存路径: %s", out)
	}
	path := strings.SplitN(matches[1], "`", 2)[0]
	if !strings.HasPrefix(path, artifacts.Dir()+string(os.PathSeparator)) {
		t.Fatalf("保存路径应位于统一制品库: %s", path)
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != string(pngData) {
		t.Fatalf("保存的图片内容不符: path=%s err=%v len=%d", path, err, len(data))
	}
	items := artifacts.List(bot.ID)
	if len(items) != 1 {
		t.Fatalf("应写入 1 条制品: %+v", items)
	}
	meta := items[0]
	if meta.Kind != protocol.ArtifactKindImage || meta.CurrentVersion != 1 || len(meta.Versions) != 1 {
		t.Fatalf("图片内容元数据不符: %+v", meta)
	}
	if meta.Title != "一只橘猫坐在窗台上看日落，光线温暖柔和" && len([]rune(meta.Title)) > generationTitleMaxRunes+1 {
		t.Fatalf("图片标题应截断约 24 字: %q", meta.Title)
	}
	if meta.Description == nil || *meta.Description != "一只橘猫坐在窗台上看日落，光线温暖柔和" {
		t.Fatalf("描述应保存完整 prompt: %+v", meta.Description)
	}
	if meta.Source == nil || meta.Source.Tool != "artifact_image_generate" || meta.Source.Type != "magpie" || meta.Source.Model != "test/image-model" {
		t.Fatalf("来源信息不符: %+v", meta.Source)
	}
	if meta.BotID == nil || *meta.BotID != bot.ID || meta.BotName == nil || *meta.BotName != bot.Name {
		t.Fatalf("Bot 归属不符: botId=%v botName=%v", meta.BotID, meta.BotName)
	}
	if meta.Versions[0].MimeType == nil || *meta.Versions[0].MimeType != "image/png" || meta.Versions[0].EntryFile != "content.png" {
		t.Fatalf("版本 MIME/入口文件不符: %+v", meta.Versions[0])
	}
}

func TestGenerationResultUsesPendingPromptByTaskID(t *testing.T) {
	pngData := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 1, 2, 3, 4}
	mcpSrv := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "fake-magpie", Version: "1"}, nil)
	mcpSrv.AddTool(
		&sdkmcp.Tool{Name: "generate_image", Description: "fake", InputSchema: json.RawMessage(`{"type":"object"}`)},
		func(_ context.Context, req *sdkmcp.CallToolRequest) (*sdkmcp.CallToolResult, error) {
			return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{
				&sdkmcp.TextContent{Text: `{"task_id":"job-123","status":"pending"}`},
			}}, nil
		},
	)
	mcpSrv.AddTool(
		&sdkmcp.Tool{Name: "generation_result", Description: "fake", InputSchema: json.RawMessage(`{"type":"object"}`)},
		func(_ context.Context, req *sdkmcp.CallToolRequest) (*sdkmcp.CallToolResult, error) {
			return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{
				&sdkmcp.ImageContent{Data: pngData, MIMEType: "image/png"},
			}}, nil
		},
	)
	handler := sdkmcp.NewStreamableHTTPHandler(func(*http.Request) *sdkmcp.Server { return mcpSrv }, &sdkmcp.StreamableHTTPOptions{Stateless: true})
	httpSrv := httptest.NewServer(handler)
	defer httpSrv.Close()

	artifacts := store.NewArtifactStore(t.TempDir())
	bot := protocol.Bot{ID: "bot-async", Name: "Async"}
	tb := NewToolbox(ToolboxConfig{Caller: bot, Artifacts: artifacts, Providers: newMagpieProviders(httpSrv.URL, nil)})
	prompt := "一只在月亮上跳舞的兔子"
	out, err := tb.Call(context.Background(), "artifact_image_generate", `{"prompt":"`+prompt+`"}`)
	if err != nil || !strings.Contains(out, "job-123") {
		t.Fatalf("首次生成应返回任务 id: out=%q err=%v", out, err)
	}
	if len(artifacts.List(bot.ID)) != 0 {
		t.Fatal("未就绪时不应提前写入内容")
	}
	out, err = tb.Call(context.Background(), "artifact_generation_wait", `{"id":"job-123"}`)
	if err != nil || !strings.Contains(out, "已生成制品") || !strings.Contains(out, "](artifact://") {
		t.Fatalf("异步取结果并保存失败: out=%q err=%v", out, err)
	}
	items := artifacts.List(bot.ID)
	if len(items) != 1 {
		t.Fatalf("应写入 1 条图片内容: %+v", items)
	}
	if items[0].Title != prompt || items[0].Description == nil || *items[0].Description != prompt {
		t.Fatalf("异步结果应通过任务 id 找回首次 prompt: %+v", items[0])
	}
	if items[0].Source == nil || items[0].Source.Tool != "artifact_image_generate" {
		t.Fatalf("异步结果 source.tool 应记录首次生成工具: %+v", items[0].Source)
	}

	// 重启 / 缺失任务映射时回退默认标题「图片 · MM-DD HH:mm」
	prompt2 := "不存在的任务"
	_ = prompt2
	out, err = tb.Call(context.Background(), "artifact_generation_wait", `{"id":"job-unknown"}`)
	if err != nil || !strings.Contains(out, "已生成制品") || !strings.Contains(out, "](artifact://") {
		t.Fatalf("缺失映射的异步结果仍应保存: out=%q err=%v", out, err)
	}
	items = artifacts.List(bot.ID)
	if len(items) != 2 {
		t.Fatalf("应写入第 2 条内容: %d", len(items))
	}
	foundDefault := false
	for _, item := range items {
		if strings.HasPrefix(item.Title, "图片 · ") {
			foundDefault = true
		}
	}
	if !foundDefault {
		t.Fatalf("缺失任务映射时应回退默认标题，实际: %+v", items)
	}
}

// fakeGenerationProvider 测试用生成 provider，记录路由调用。
type fakeGenerationProvider struct {
	imagePrompt string
	videoPrompt string
	resultID    string
}

func (f *fakeGenerationProvider) Name() string { return "fake-gen" }

func (f *fakeGenerationProvider) GenerateImage(_ context.Context, args map[string]any) (*GenerationOutcome, error) {
	f.imagePrompt, _ = args["prompt"].(string)
	return &GenerationOutcome{Text: "图片完成"}, nil
}

func (f *fakeGenerationProvider) GenerateVideo(_ context.Context, args map[string]any) (*GenerationOutcome, error) {
	f.videoPrompt, _ = args["prompt"].(string)
	return &GenerationOutcome{Text: "视频排队中", Media: []GeneratedMedia{{Kind: protocol.ArtifactKindVideo, Data: []byte("video"), MIMEType: "video/mp4"}}}, nil
}

func (f *fakeGenerationProvider) GenerationResult(_ context.Context, id string) (*GenerationOutcome, error) {
	f.resultID = id
	return &GenerationOutcome{Text: "完成"}, nil
}

// fakeSearchProvider 测试用搜索 provider。
type fakeSearchProvider struct {
	query string
	url   string
}

func (f *fakeSearchProvider) Name() string { return "fake-search" }

func (f *fakeSearchProvider) Search(_ context.Context, args map[string]any) (string, error) {
	f.query, _ = args["query"].(string)
	return "搜索结果", nil
}

func (f *fakeSearchProvider) Fetch(_ context.Context, args map[string]any) (string, error) {
	f.url, _ = args["url"].(string)
	return "网页内容", nil
}

func TestProviderRouting(t *testing.T) {
	gen := &fakeGenerationProvider{}
	search := &fakeSearchProvider{}
	registry := NewProviderRegistry()
	registry.RegisterGeneration(gen)
	registry.RegisterSearch(search)
	artifacts := store.NewArtifactStore(t.TempDir())
	bot := protocol.Bot{ID: "bot-route", Name: "Route"}
	tb := NewToolbox(ToolboxConfig{Caller: bot, Artifacts: artifacts, Providers: registry})

	if out, err := tb.Call(context.Background(), "artifact_image_generate", `{"prompt":"cat"}`); err != nil || !strings.Contains(out, "图片完成") {
		t.Fatalf("artifact_image_generate 路由失败: out=%q err=%v", out, err)
	}
	if gen.imagePrompt != "cat" {
		t.Fatalf("artifact_image_generate 未路由到 provider: %q", gen.imagePrompt)
	}
	if out, err := tb.Call(context.Background(), "artifact_video_generate", `{"prompt":"dog"}`); err != nil || !strings.Contains(out, "视频排队中") {
		t.Fatalf("artifact_video_generate 路由失败: out=%q err=%v", out, err)
	}
	if gen.videoPrompt != "dog" {
		t.Fatalf("artifact_video_generate 未路由到 provider: %q", gen.videoPrompt)
	}
	items := artifacts.List(bot.ID)
	if len(items) != 1 || items[0].Kind != protocol.ArtifactKindVideo || items[0].Source == nil || items[0].Source.Type != "fake-gen" {
		t.Fatalf("generate_video 结果未写入统一内容库: %+v", items)
	}
	if _, err := tb.Call(context.Background(), "artifact_generation_wait", `{"id":"task-9"}`); err != nil {
		t.Fatalf("artifact_generation_wait 路由失败: %v", err)
	}
	if gen.resultID != "task-9" {
		t.Fatalf("artifact_generation_wait 未路由到 provider: %q", gen.resultID)
	}
	if out, err := tb.Call(context.Background(), "web_search", `{"query":"lulu"}`); err != nil || out != "搜索结果" {
		t.Fatalf("web_search 路由失败: out=%q err=%v", out, err)
	}
	if search.query != "lulu" {
		t.Fatalf("web_search 未路由到 provider: %q", search.query)
	}
	if out, err := tb.Call(context.Background(), "web_fetch", `{"url":"https://example.com"}`); err != nil || out != "网页内容" {
		t.Fatalf("web_fetch 路由失败: out=%q err=%v", out, err)
	}
	if search.url != "https://example.com" {
		t.Fatalf("web_fetch 未路由到 provider: %q", search.url)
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
