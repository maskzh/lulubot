package mcp

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestArtifactToolsReadMediaMetadata(t *testing.T) {
	artifacts := store.NewArtifactStore(t.TempDir())
	width, height := 640, 480
	prompt := "一只橘猫"
	model := "test/image-model"
	source := &protocol.ArtifactSource{Type: "magpie", Tool: "artifact_image_generate", Prompt: prompt, Model: model}
	meta, err := artifacts.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{
		Data:      []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0xff},
		Extension: ".png", MimeType: "image/png", Title: "橘猫", Source: source, Width: &width, Height: &height,
	})
	if err != nil {
		t.Fatal(err)
	}

	// 关闭「生成制品」组时，发布 / 列表 / 读取 / 删除全部不可用。
	offBot := protocol.Bot{ID: "bot-artifact-off", Name: "Off", DisabledToolGroups: []string{protocol.ToolGroupArtifacts}}
	offTB := NewToolbox(ToolboxConfig{Caller: offBot, Artifacts: artifacts})
	for _, name := range []string{"artifact_publish", "artifact_list", "artifact_read", "artifact_delete"} {
		if hasTool(offTB, name) {
			t.Fatalf("关闭生成制品组后不应出现 %s: %v", name, toolNames(offTB))
		}
	}
	if _, err := offTB.Call(context.Background(), "artifact_list", `{}`); err == nil || !strings.Contains(err.Error(), "生成制品") {
		t.Fatalf("关闭生成制品组后调用应被拦截: %v", err)
	}

	tb := NewToolbox(ToolboxConfig{Caller: protocol.Bot{ID: "bot-artifact-list", Name: "List"}, Artifacts: artifacts})
	for _, name := range []string{"artifact_publish", "artifact_list", "artifact_read", "artifact_delete"} {
		if !hasTool(tb, name) {
			t.Fatalf("开启生成制品组时应可用 %s: %v", name, toolNames(tb))
		}
	}
	if out, err := tb.Call(context.Background(), "artifact_list", `{}`); err != nil || !strings.Contains(out, meta.ID) {
		t.Fatalf("artifact_list 失败: out=%q err=%v", out, err)
	}

	out, err := tb.Call(context.Background(), "artifact_read", `{"id":"`+meta.ID+`"}`)
	if err != nil {
		t.Fatalf("artifact_read 失败: %v", err)
	}
	for _, want := range []string{
		"kind: image", "width: 640", "height: 480", "bytes: 10",
		"prompt: " + prompt, "model: " + model,
		"url: artifact://" + meta.ID, "localPath: ", "仅供本机文件操作",
	} {
		if !strings.Contains(out, want) {
			t.Fatalf("artifact_read 元信息缺少 %q: %s", want, out)
		}
	}
}

func TestArtifactToolsListKindAndReadWebBinarySubfile(t *testing.T) {
	artifacts := store.NewArtifactStore(t.TempDir())
	html := "<html><body>hi</body></html>"
	meta, err := artifacts.PublishArtifact(store.ArtifactPublishParams{
		ID: "web-bin", Title: "网页", HTML: &html,
		Files: map[string][]byte{"assets/pic.bin": {1, 2, 3, 4, 5, 6, 7}},
	})
	if err != nil {
		t.Fatal(err)
	}
	tb := NewToolbox(ToolboxConfig{Caller: protocol.Bot{ID: "bot-web", Name: "Web"}, Artifacts: artifacts})

	listOut, err := tb.Call(context.Background(), "artifact_list", `{}`)
	if err != nil {
		t.Fatalf("artifact_list 失败: %v", err)
	}
	if !strings.Contains(listOut, "kind=web") {
		t.Fatalf("artifact_list 应输出 kind: %s", listOut)
	}

	readOut, err := tb.Call(context.Background(), "artifact_read", `{"id":"web-bin","file":"assets/pic.bin"}`)
	if err != nil {
		t.Fatalf("artifact_read 二进制子文件失败: %v", err)
	}
	for _, want := range []string{
		"bytes: 7",
		"url: artifact://" + meta.ID + "/assets/pic.bin",
		"mimeType: application/octet-stream",
	} {
		if !strings.Contains(readOut, want) {
			t.Fatalf("artifact_read 二进制子文件缺少 %q: %s", want, readOut)
		}
	}

	// 发布新版本后读取旧版本子文件，资源 URL 应带版本号与 assetPath
	htmlV2 := "<html><body>v2</body></html>"
	if _, err := artifacts.PublishArtifact(store.ArtifactPublishParams{
		ID: "web-bin", Title: "网页 v2", HTML: &htmlV2,
		Files: map[string][]byte{"assets/pic.bin": {9, 9}},
	}); err != nil {
		t.Fatal(err)
	}
	oldOut, err := tb.Call(context.Background(), "artifact_read", `{"id":"web-bin","version":1,"file":"assets/pic.bin"}`)
	if err != nil {
		t.Fatalf("artifact_read 旧版本子文件失败: %v", err)
	}
	for _, want := range []string{"bytes: 7", "url: artifact://" + meta.ID + "/v1/assets/pic.bin"} {
		if !strings.Contains(oldOut, want) {
			t.Fatalf("artifact_read 旧版本子文件缺少 %q: %s", want, oldOut)
		}
	}
}

type artifactArgsCaptureProvider struct {
	image          string
	referencePaths []string
}

func (p *artifactArgsCaptureProvider) Name() string { return "capture" }

func (p *artifactArgsCaptureProvider) GenerateImage(context.Context, map[string]any) (*GenerationOutcome, error) {
	return &GenerationOutcome{Text: "ok"}, nil
}

func (p *artifactArgsCaptureProvider) GenerateVideo(_ context.Context, args map[string]any) (*GenerationOutcome, error) {
	p.image, _ = args["image"].(string)
	switch list := args["reference_images"].(type) {
	case []string:
		p.referencePaths = append([]string{}, list...)
	case []any:
		for _, item := range list {
			if text, ok := item.(string); ok {
				p.referencePaths = append(p.referencePaths, text)
			}
		}
	}
	return &GenerationOutcome{Text: "queued"}, nil
}

func (p *artifactArgsCaptureProvider) GenerationResult(context.Context, string) (*GenerationOutcome, error) {
	return &GenerationOutcome{Text: "ok"}, nil
}

func TestGenerationArgsResolveArtifactURI(t *testing.T) {
	artifacts := store.NewArtifactStore(t.TempDir())
	meta, err := artifacts.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{
		Data: []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}, Extension: ".png", MimeType: "image/png", Title: "参考图",
	})
	if err != nil {
		t.Fatal(err)
	}
	expected := filepath.Join(artifacts.Dir(), meta.ID, "v1", "content.png")
	if resolved, err := filepath.EvalSymlinks(expected); err == nil {
		expected = resolved
	}
	provider := &artifactArgsCaptureProvider{}
	registry := NewProviderRegistry()
	registry.RegisterGeneration(provider)
	bot := protocol.Bot{ID: "bot-uri", Name: "URI"}
	tb := NewToolbox(ToolboxConfig{Caller: bot, Artifacts: artifacts, Providers: registry})
	if _, err := tb.Call(context.Background(), "artifact_video_generate",
		`{"prompt":"p","image":"artifact://`+meta.ID+`","reference_images":["artifact://`+meta.ID+`/v1/content.png"]}`); err != nil {
		t.Fatalf("生成调用不应因 artifact:// 引用失败: %v", err)
	}
	if provider.image != expected {
		t.Fatalf("image 应解析为制品库本地路径 %s，实际 %q", expected, provider.image)
	}
	if len(provider.referencePaths) != 1 || provider.referencePaths[0] != expected {
		t.Fatalf("reference_images 应解析为制品库本地路径 %s，实际 %v", expected, provider.referencePaths)
	}
	if _, err := tb.Call(context.Background(), "artifact_video_generate", `{"prompt":"p","image":"artifact://not-found-id"}`); err == nil {
		t.Fatal("不存在的 artifact:// 引用应返回错误")
	}
}
