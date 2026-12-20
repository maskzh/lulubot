package mcp

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/gif"
	"image/jpeg"
	"image/png"
	"io"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/magpie"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Magpie provider 相关常量。
const (
	// magpieToolTimeout 单次 Magpie 工具调用超时时间。
	magpieToolTimeout = 120 * time.Second
	// magpieMaxDownloadBytes 生成媒体文件下载大小上限（200 MiB）。
	magpieMaxDownloadBytes = 200 << 20
)

// magpieURLPattern 匹配 Magpie 返回文本中的媒体下载地址。
var magpieURLPattern = regexp.MustCompile(`https?://[^\s)\]>"'，。]+`)

// MagpieProviderConfig Magpie provider 连接配置（仅在 Magpie 扩展启用时由引擎传入）。
type MagpieProviderConfig struct {
	// BaseURL Magpie 网关根地址。
	BaseURL string
	// APIKey 返回可选的 Magpie API Key（调用工具时再读取，避免在引擎锁内访问钥匙串）。
	APIKey func() string
}

// magpieGenerationProvider Magpie 作为生成类能力 provider 的实现。
type magpieGenerationProvider struct {
	cfg *MagpieProviderConfig
}

// NewMagpieGenerationProvider 创建 Magpie 生成类 provider（配置为空时返回 nil）。
func NewMagpieGenerationProvider(cfg *MagpieProviderConfig) GenerationProvider {
	if cfg == nil || strings.TrimSpace(cfg.BaseURL) == "" {
		return nil
	}
	return &magpieGenerationProvider{cfg: cfg}
}

// Name 返回提供者名称。
func (p *magpieGenerationProvider) Name() string { return "magpie" }

// GenerateImage 调用 Magpie 生图工具。
func (p *magpieGenerationProvider) GenerateImage(ctx context.Context, args map[string]any) (*GenerationOutcome, error) {
	return p.call(ctx, "generate_image", args)
}

// GenerateVideo 调用 Magpie 生视频工具。
func (p *magpieGenerationProvider) GenerateVideo(ctx context.Context, args map[string]any) (*GenerationOutcome, error) {
	return p.call(ctx, "generate_video", args)
}

// GenerationResult 按任务 id 获取 Magpie 异步生成结果。
func (p *magpieGenerationProvider) GenerationResult(ctx context.Context, id string) (*GenerationOutcome, error) {
	args := map[string]any{"id": id}
	return p.call(ctx, "generation_result", args)
}

func (p *magpieGenerationProvider) call(ctx context.Context, toolName string, args map[string]any) (*GenerationOutcome, error) {
	result, err := callMagpieTool(ctx, p.cfg, magpie.MCPServerImage, toolName, args)
	if err != nil {
		return nil, err
	}
	return p.formatOutcome(ctx, result)
}

func (p *magpieGenerationProvider) formatOutcome(ctx context.Context, result *sdkmcp.CallToolResult) (*GenerationOutcome, error) {
	if result == nil {
		return nil, ToolError{Message: "生成服务未返回结果"}
	}
	var texts []string
	var media []GeneratedMedia
	for _, content := range result.Content {
		switch c := content.(type) {
		case *sdkmcp.TextContent:
			if strings.TrimSpace(c.Text) != "" {
				texts = append(texts, c.Text)
			}
		case *sdkmcp.ImageContent:
			if converted, ok := decodeMagpieImage(c); ok {
				media = append(media, converted)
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
			joined = "生成服务执行失败"
		}
		return nil, ToolError{Message: joined}
	}
	if len(media) == 0 && joined != "" {
		media = p.downloadMedia(ctx, joined)
	}
	duration := extractDurationMs(joined)
	if duration != nil {
		for i := range media {
			if media[i].Kind == protocol.GeneratedContentKindVideo && media[i].DurationMs == nil {
				media[i].DurationMs = duration
			}
		}
	}
	if joined == "" && len(media) == 0 {
		if result.StructuredContent != nil {
			if data, err := json.Marshal(result.StructuredContent); err == nil {
				joined = string(data)
			}
		}
	}
	if joined == "" && len(media) == 0 {
		joined = "完成"
	}
	return &GenerationOutcome{Text: joined, Media: media}, nil
}

// downloadMedia 下载 Magpie 返回文本里指向 Magpie 网关自身的图片/视频 URL。
func (p *magpieGenerationProvider) downloadMedia(ctx context.Context, text string) []GeneratedMedia {
	gateway, err := url.Parse(magpie.GatewayBaseURL(p.cfg.BaseURL))
	if err != nil || gateway.Host == "" {
		return nil
	}
	apiKey := ""
	if p.cfg.APIKey != nil {
		apiKey = strings.TrimSpace(p.cfg.APIKey())
	}
	client := &http.Client{
		Transport: &magpieAuthTransport{base: http.DefaultTransport, token: apiKey},
		Timeout:   magpieToolTimeout,
	}
	seen := map[string]struct{}{}
	var media []GeneratedMedia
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
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
		if err != nil {
			continue
		}
		resp, err := client.Do(request)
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
		mediaType, _, _ := mime.ParseMediaType(contentType)
		item := GeneratedMedia{Data: data, MIMEType: mediaType}
		if strings.HasPrefix(mediaType, "image/") {
			item.Kind = protocol.GeneratedContentKindImage
			item.Width, item.Height = imageDimensions(data)
		} else if strings.HasPrefix(mediaType, "video/") {
			item.Kind = protocol.GeneratedContentKindVideo
		} else {
			continue
		}
		media = append(media, item)
	}
	return media
}

// magpieSearchProvider Magpie 作为搜索类能力 provider 的实现。
type magpieSearchProvider struct {
	cfg *MagpieProviderConfig
}

// NewMagpieSearchProvider 创建 Magpie 搜索类 provider（配置为空时返回 nil）。
func NewMagpieSearchProvider(cfg *MagpieProviderConfig) SearchProvider {
	if cfg == nil || strings.TrimSpace(cfg.BaseURL) == "" {
		return nil
	}
	return &magpieSearchProvider{cfg: cfg}
}

// Name 返回提供者名称。
func (p *magpieSearchProvider) Name() string { return "magpie" }

// Search 调用 Magpie 联网搜索工具。
func (p *magpieSearchProvider) Search(ctx context.Context, args map[string]any) (string, error) {
	return p.callText(ctx, "web_search", args)
}

// Fetch 调用 Magpie 网页抓取工具。
func (p *magpieSearchProvider) Fetch(ctx context.Context, args map[string]any) (string, error) {
	return p.callText(ctx, "web_fetch", args)
}

func (p *magpieSearchProvider) callText(ctx context.Context, toolName string, args map[string]any) (string, error) {
	result, err := callMagpieTool(ctx, p.cfg, magpie.MCPServerWebSearch, toolName, args)
	if err != nil {
		return "", err
	}
	if result == nil {
		return "", ToolError{Message: "搜索服务未返回结果"}
	}
	var texts []string
	for _, content := range result.Content {
		switch c := content.(type) {
		case *sdkmcp.TextContent:
			if strings.TrimSpace(c.Text) != "" {
				texts = append(texts, c.Text)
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
			joined = "搜索服务执行失败"
		}
		return "", ToolError{Message: joined}
	}
	if joined == "" {
		if result.StructuredContent != nil {
			if data, err := json.Marshal(result.StructuredContent); err == nil {
				return string(data), nil
			}
		}
		return "完成", nil
	}
	return joined, nil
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

// callMagpieTool 通过 Streamable HTTP MCP 调用 Magpie 工具并返回原始结果。
func callMagpieTool(ctx context.Context, cfg *MagpieProviderConfig, mcpServer, toolName string, args map[string]any) (*sdkmcp.CallToolResult, error) {
	if cfg == nil || strings.TrimSpace(cfg.BaseURL) == "" {
		return nil, ToolError{Message: "服务提供者未配置"}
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
		return nil, ToolError{Message: fmt.Sprintf("连接服务失败：%v", err)}
	}
	defer func() { _ = session.Close() }()
	result, err := session.CallTool(callCtx, &sdkmcp.CallToolParams{Name: toolName, Arguments: args})
	if err != nil {
		return nil, ToolError{Message: fmt.Sprintf("调用服务工具失败：%v", err)}
	}
	return result, nil
}

// decodeMagpieImage 解码 MCP ImageContent 为媒体载荷（兼容原始字节与 Base64 文本）。
func decodeMagpieImage(img *sdkmcp.ImageContent) (GeneratedMedia, bool) {
	data := img.Data
	if !hasImageMagic(data) {
		if decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(data))); err == nil {
			data = decoded
		}
	}
	if len(data) == 0 {
		return GeneratedMedia{}, false
	}
	mimeType := strings.TrimSpace(img.MIMEType)
	if mimeType == "" || mediaKindFromMIME(mimeType) == "" {
		mimeType = inferImageMIME(data)
	}
	width, height := imageDimensions(data)
	return GeneratedMedia{
		Kind:     protocol.GeneratedContentKindImage,
		Data:     data,
		MIMEType: mimeType,
		Width:    width,
		Height:   height,
	}, true
}

// imageDimensions 用标准库读取 png/jpeg/gif 宽高，读不到返回 nil。
func imageDimensions(data []byte) (*int, *int) {
	reader := bytes.NewReader(data)
	var cfg image.Config
	var err error
	switch {
	case bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G'}):
		cfg, err = png.DecodeConfig(reader)
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8}):
		cfg, err = jpeg.DecodeConfig(reader)
	case bytes.HasPrefix(data, []byte("GIF8")):
		cfg, err = gif.DecodeConfig(reader)
	default:
		return nil, nil
	}
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return nil, nil
	}
	width, height := cfg.Width, cfg.Height
	return &width, &height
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

// inferImageMIME 按图片魔数推断 MIME 类型。
func inferImageMIME(data []byte) string {
	switch {
	case bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G'}):
		return "image/png"
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8}):
		return "image/jpeg"
	case bytes.HasPrefix(data, []byte("GIF8")):
		return "image/gif"
	case len(data) >= 12 && string(data[8:12]) == "WEBP":
		return "image/webp"
	default:
		return "application/octet-stream"
	}
}

// isMediaContentType 判断响应是否为图片或视频类型。
func isMediaContentType(contentType string) bool {
	return strings.HasPrefix(contentType, "image/") || strings.HasPrefix(contentType, "video/")
}
