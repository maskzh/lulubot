package mcp

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/magpie"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Magpie 工具代理相关常量。
const (
	// magpieToolTimeout 单次 Magpie 工具调用超时时间。
	magpieToolTimeout = 120 * time.Second
	// magpieMaxDownloadBytes 生成媒体文件下载大小上限（200 MiB）。
	magpieMaxDownloadBytes = 200 << 20
	// magpieOutputDirName 生成文件在 Bot 工作区下的保存目录名。
	magpieOutputDirName = "magpie"
)

// magpieURLPattern 匹配 Magpie 返回文本中的媒体下载地址。
var magpieURLPattern = regexp.MustCompile(`https?://[^\s)\]>"'，。]+`)

// magpieTools 构造 Magpie 扩展提供的生图、生视频与搜索工具。
func magpieTools(cfg *MagpieConfig, caller protocol.Bot) []Tool {
	if cfg == nil || strings.TrimSpace(cfg.BaseURL) == "" {
		return nil
	}
	callImage := func(ctx context.Context, args map[string]any) (string, error) {
		return callMagpieTool(ctx, cfg, caller, magpie.MCPServerImage, "generate_image", args, true)
	}
	callVideo := func(ctx context.Context, args map[string]any) (string, error) {
		return callMagpieTool(ctx, cfg, caller, magpie.MCPServerImage, "generate_video", args, true)
	}
	callResult := func(ctx context.Context, args map[string]any) (string, error) {
		return callMagpieTool(ctx, cfg, caller, magpie.MCPServerImage, "generation_result", args, true)
	}
	callSearch := func(ctx context.Context, args map[string]any) (string, error) {
		return callMagpieTool(ctx, cfg, caller, magpie.MCPServerWebSearch, "web_search", args, false)
	}
	callFetch := func(ctx context.Context, args map[string]any) (string, error) {
		return callMagpieTool(ctx, cfg, caller, magpie.MCPServerWebSearch, "web_fetch", args, false)
	}

	return []Tool{
		{
			Name:        "magpie_generate_image",
			Group:       protocol.ToolGroupMagpieImage,
			Description: "通过 Magpie 根据文字提示生成图片（或用参考图编辑图片）。图片会保存到本地并返回路径；约 20 秒未完成时返回任务 id，用 magpie_generation_result 继续等待。",
			Properties: map[string]map[string]any{
				"prompt":           strProp("要画什么，或如何修改参考图"),
				"size":             strProp("尺寸：WIDTHxHEIGHT（如 1024x1024）或比例（如 16:9）"),
				"quality":          strProp("可选 low / medium / high / xhigh / max / auto"),
				"resolution":       {"type": "string", "enum": []string{"1K", "2K", "4K", "auto"}, "description": "长边分辨率"},
				"n":                {"type": "integer", "minimum": 1, "maximum": 4, "description": "生成张数（默认 1）"},
				"background":       strProp("可选 transparent / opaque / auto"),
				"reference_images": {"type": "array", "items": map[string]any{"type": "string"}, "description": "参考图：http(s) URL、data URL 或本机绝对路径"},
				"model":            strProp("可选指定图片模型（provider/model），留空用 Magpie 当前设置"),
				"complexity":       strProp("可选 low / medium / high"),
			},
			Required: []string{"prompt"},
			Handler:  callImage,
		},
		{
			Name:        "magpie_generate_video",
			Group:       protocol.ToolGroupMagpieVideo,
			Description: "通过 Magpie 根据文字提示生成短视频（可指定首帧图片）。耗时十秒到几分钟；未就绪时返回任务 id，用 magpie_generation_result 继续等待。",
			Properties: map[string]map[string]any{
				"prompt":           strProp("视频内容：主体、动作与镜头"),
				"image":            strProp("可选首帧图片：http(s) URL、data URL 或本机绝对路径"),
				"seconds":          {"type": "integer", "minimum": 1, "maximum": 15, "description": "视频时长（秒，1-15）"},
				"size":             strProp("比例（16:9 / 9:16 / 1:1 等）或 WIDTHxHEIGHT"),
				"model":            strProp("可选指定视频模型（provider/model）"),
				"reference_images": {"type": "array", "items": map[string]any{"type": "string"}, "description": "参考图列表"},
			},
			Required: []string{"prompt"},
			Handler:  callVideo,
		},
		{
			Name:        "magpie_generation_result",
			Group:       protocol.ToolGroupMagpieImage,
			AltGroups:   []string{protocol.ToolGroupMagpieVideo},
			Description: "按 magpie_generate_image / magpie_generate_video 返回的 id 等待并获取生成结果；仍未就绪时继续用同一个 id 调用，不要重新生成。",
			Properties: map[string]map[string]any{
				"id": strProp("生成任务 id"),
			},
			Required: []string{"id"},
			Handler:  callResult,
		},
		{
			Name:        "magpie_web_search",
			Group:       protocol.ToolGroupMagpieSearch,
			Description: "通过 Magpie 联网搜索最新信息，返回相关页面内容与 URL；引用时请注明来源 URL。",
			Properties: map[string]map[string]any{
				"query":               strProp("搜索关键词"),
				"count":               {"type": "integer", "minimum": 1, "maximum": 20, "description": "返回条数（默认 6）"},
				"allowed_domains":     {"type": "array", "items": map[string]any{"type": "string"}, "description": "只返回这些站点的结果"},
				"blocked_domains":     {"type": "array", "items": map[string]any{"type": "string"}, "description": "排除这些站点"},
				"recency_days":        {"type": "integer", "minimum": 1, "description": "只返回最近 N 天的页面"},
				"images":              boolProp("true 表示搜索图片"),
				"search_context_size": {"type": "string", "enum": []string{"low", "medium", "high"}, "description": "每个结果返回多少内容"},
			},
			Required: []string{"query"},
			Handler:  callSearch,
		},
		{
			Name:        "magpie_web_fetch",
			Group:       protocol.ToolGroupMagpieSearch,
			Description: "通过 Magpie 抓取 http(s) 网页并转为 Markdown 文本。",
			Properties: map[string]map[string]any{
				"url":       strProp("网页 http:// 或 https:// 地址"),
				"max_chars": intProp("最多返回的字符数（默认 20000，最大 100000）"),
				"offset":    intProp("从第几个字符开始（默认 0）"),
			},
			Required: []string{"url"},
			Handler:  callFetch,
		},
	}
}

// magpieAuthTransport 给发往 Magpie 的请求附加可选 Bearer 令牌。
type magpieAuthTransport struct {
	base  http.RoundTripper
	token string
}

// RoundTrip 为请求克隆一份并附带 Authorization 头。
func (t *magpieAuthTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if t.token != "" {
		clone := req.Clone(req.Context())
		clone.Header.Set("Authorization", "Bearer "+t.token)
		req = clone
	}
	base := t.base
	if base == nil {
		base = http.DefaultTransport
	}
	return base.RoundTrip(req)
}

// callMagpieTool 通过 Streamable HTTP MCP 调用 Magpie 工具并返回文本结果。
func callMagpieTool(ctx context.Context, cfg *MagpieConfig, caller protocol.Bot, mcpServer, toolName string, args map[string]any, saveOutputs bool) (string, error) {
	if cfg == nil || strings.TrimSpace(cfg.BaseURL) == "" {
		return "", ToolError{Message: "Magpie 扩展未启用"}
	}
	apiKey := ""
	if cfg.APIKey != nil {
		apiKey = strings.TrimSpace(cfg.APIKey())
	}
	callCtx, cancel := context.WithTimeout(ctx, magpieToolTimeout)
	defer cancel()
	httpClient := &http.Client{
		Transport: &magpieAuthTransport{base: http.DefaultTransport, token: apiKey},
		Timeout:   magpieToolTimeout,
	}
	transport := &sdkmcp.StreamableClientTransport{
		Endpoint:             magpie.MCPURL(cfg.BaseURL, mcpServer),
		HTTPClient:           httpClient,
		DisableStandaloneSSE: true,
	}
	client := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "lulubot-magpie", Version: ServerVersion}, nil)
	session, err := client.Connect(callCtx, transport, nil)
	if err != nil {
		return "", ToolError{Message: fmt.Sprintf("连接 Magpie 失败：%v", err)}
	}
	defer func() { _ = session.Close() }()
	result, err := session.CallTool(callCtx, &sdkmcp.CallToolParams{Name: toolName, Arguments: args})
	if err != nil {
		return "", ToolError{Message: fmt.Sprintf("调用 Magpie 工具失败：%v", err)}
	}
	return formatMagpieResult(callCtx, cfg, caller, result, saveOutputs)
}

// formatMagpieResult 把 Magpie MCP 结果整理成文本，并把图片/视频保存到 Bot 工作区。
func formatMagpieResult(ctx context.Context, cfg *MagpieConfig, caller protocol.Bot, result *sdkmcp.CallToolResult, saveOutputs bool) (string, error) {
	if result == nil {
		return "", ToolError{Message: "Magpie 未返回结果"}
	}
	var texts []string
	var saved []string
	for _, content := range result.Content {
		switch c := content.(type) {
		case *sdkmcp.TextContent:
			if strings.TrimSpace(c.Text) != "" {
				texts = append(texts, c.Text)
			}
		case *sdkmcp.ImageContent:
			if saveOutputs {
				if path, err := saveMagpieImage(caller, c); err == nil {
					saved = append(saved, path)
				}
			}
		case *sdkmcp.ResourceLink:
			if c.URI != "" {
				texts = append(texts, c.URI)
			}
		case *sdkmcp.EmbeddedResource:
			if c.Resource != nil && strings.TrimSpace(c.Resource.Text) != "" {
				texts = append(texts, c.Resource.Text)
			}
		}
	}
	joined := strings.TrimSpace(strings.Join(texts, "\n"))
	if result.IsError {
		if joined == "" {
			joined = "Magpie 工具执行失败"
		}
		return "", ToolError{Message: joined}
	}
	if saveOutputs && len(saved) == 0 && joined != "" {
		saved = append(saved, downloadMagpieMedia(ctx, cfg, caller, joined)...)
	}
	var parts []string
	if joined != "" {
		parts = append(parts, joined)
	}
	if len(saved) > 0 {
		lines := make([]string, 0, len(saved))
		for _, path := range dedupeStrings(saved) {
			lines = append(lines, "- `"+path+"`")
		}
		parts = append(parts, "已保存到本地：\n"+strings.Join(lines, "\n"))
	}
	if len(parts) == 0 {
		if result.StructuredContent != nil {
			if data, err := json.Marshal(result.StructuredContent); err == nil {
				return string(data), nil
			}
		}
		return "完成", nil
	}
	return strings.Join(parts, "\n\n"), nil
}

// saveMagpieImage 把 MCP ImageContent 解码后保存到 Bot 工作区。
func saveMagpieImage(caller protocol.Bot, img *sdkmcp.ImageContent) (string, error) {
	data := img.Data
	if !hasImageMagic(data) {
		if decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(data))); err == nil {
			data = decoded
		}
	}
	if len(data) == 0 {
		return "", fmt.Errorf("空图片数据")
	}
	path, err := magpieOutputPath(caller, "image", imageExtension(img.MIMEType, data))
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		return "", err
	}
	return path, nil
}

// downloadMagpieMedia 下载 Magpie 返回文本里指向 Magpie 网关自身的图片/视频 URL。
func downloadMagpieMedia(ctx context.Context, cfg *MagpieConfig, caller protocol.Bot, text string) []string {
	gateway, err := url.Parse(magpie.GatewayBaseURL(cfg.BaseURL))
	if err != nil || gateway.Host == "" {
		return nil
	}
	apiKey := ""
	if cfg.APIKey != nil {
		apiKey = strings.TrimSpace(cfg.APIKey())
	}
	client := &http.Client{
		Transport: &magpieAuthTransport{base: http.DefaultTransport, token: apiKey},
		Timeout:   magpieToolTimeout,
	}
	seen := map[string]struct{}{}
	var saved []string
	for _, raw := range magpieURLPattern.FindAllString(text, -1) {
		raw = strings.TrimRight(raw, ".,;:")
		if _, ok := seen[raw]; ok {
			continue
		}
		seen[raw] = struct{}{}
		parsed, err := url.Parse(raw)
		if err != nil || parsed.Host != gateway.Host {
			continue
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
		if err != nil {
			continue
		}
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		contentType := resp.Header.Get("Content-Type")
		if resp.StatusCode < 200 || resp.StatusCode >= 300 || !isMediaContentType(contentType) {
			_ = resp.Body.Close()
			continue
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, magpieMaxDownloadBytes+1))
		_ = resp.Body.Close()
		if readErr != nil || len(data) == 0 || len(data) > magpieMaxDownloadBytes {
			continue
		}
		prefix := "media"
		if strings.HasPrefix(contentType, "image/") {
			prefix = "image"
		} else if strings.HasPrefix(contentType, "video/") {
			prefix = "video"
		}
		path, err := magpieOutputPath(caller, prefix, mediaExtension(contentType, parsed.Path))
		if err != nil {
			continue
		}
		if err := os.WriteFile(path, data, 0o644); err != nil {
			continue
		}
		saved = append(saved, path)
	}
	return saved
}

// magpieOutputPath 在 Bot 工作区 magpie/ 目录下生成不重名的输出文件路径。
func magpieOutputPath(caller protocol.Bot, prefix, ext string) (string, error) {
	dir := filepath.Join(os.TempDir(), "lulubot-"+magpieOutputDirName)
	if workspace := strings.TrimSpace(caller.WorkspacePath); workspace != "" {
		dir = filepath.Join(workspace, magpieOutputDirName)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	name := fmt.Sprintf("%s-%s%s", prefix, time.Now().Format("20060102-150405.000"), ext)
	return filepath.Join(dir, name), nil
}

// hasImageMagic 判断字节是否已是常见图片格式。
func hasImageMagic(data []byte) bool {
	if len(data) < 4 {
		return false
	}
	if bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G'}) || bytes.HasPrefix(data, []byte{0xFF, 0xD8}) {
		return true
	}
	if bytes.HasPrefix(data, []byte("GIF8")) {
		return true
	}
	return len(data) >= 12 && string(data[8:12]) == "WEBP"
}

// imageExtension 根据图片内容与 MIME 类型推断扩展名。
func imageExtension(mimeType string, data []byte) string {
	switch {
	case bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G'}):
		return ".png"
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8}):
		return ".jpg"
	case bytes.HasPrefix(data, []byte("GIF8")):
		return ".gif"
	case len(data) >= 12 && string(data[8:12]) == "WEBP":
		return ".webp"
	}
	return mediaExtension(mimeType, "")
}

// isMediaContentType 判断响应是否为图片或视频类型。
func isMediaContentType(contentType string) bool {
	return strings.HasPrefix(contentType, "image/") || strings.HasPrefix(contentType, "video/")
}

// mediaExtension 根据 Content-Type 与 URL 路径推断媒体文件扩展名。
func mediaExtension(contentType, path string) string {
	switch mediaType, _, _ := mime.ParseMediaType(contentType); mediaType {
	case "image/png":
		return ".png"
	case "image/jpeg":
		return ".jpg"
	case "image/gif":
		return ".gif"
	case "image/webp":
		return ".webp"
	case "video/mp4":
		return ".mp4"
	case "video/webm":
		return ".webm"
	case "video/quicktime":
		return ".mov"
	}
	if ext := strings.ToLower(filepath.Ext(path)); ext != "" && len(ext) <= 6 {
		return ext
	}
	return ".bin"
}

// dedupeStrings 保序去重字符串切片。
func dedupeStrings(items []string) []string {
	seen := make(map[string]struct{}, len(items))
	out := make([]string, 0, len(items))
	for _, item := range items {
		if _, ok := seen[item]; ok {
			continue
		}
		seen[item] = struct{}{}
		out = append(out, item)
	}
	return out
}
