package mcp

import (
	"context"
	"fmt"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 生成类工具常量。
const (
	// generationTitleMaxRunes 制品标题最大字数（约 24 字）。
	generationTitleMaxRunes = 24
	// generationKindUnknown 无法判断媒体类型时的兜底 kind。
	generationKindUnknown = "file"
)

// GenerationProvider 生图 / 生视频能力提供者接口：新增服务只需实现该接口并注入 ToolboxConfig。
type GenerationProvider interface {
	// Name 返回提供者名称（写入内容 source.type）。
	Name() string
	// GenerateImage 根据参数生成图片或返回异步任务信息。
	GenerateImage(ctx context.Context, args map[string]any) (*GenerationOutcome, error)
	// GenerateVideo 根据参数生成视频或返回异步任务信息。
	GenerateVideo(ctx context.Context, args map[string]any) (*GenerationOutcome, error)
	// GenerationResult 按任务 id 等待并获取生成结果。
	GenerationResult(ctx context.Context, id string) (*GenerationOutcome, error)
}

// GenerationOutcome 提供者单次生成结果（文本回复 + 待入库的媒体文件）。
type GenerationOutcome struct {
	Text  string
	Media []GeneratedMedia
}

// GeneratedMedia 单个生成媒体文件载荷。
type GeneratedMedia struct {
	Kind       string
	Data       []byte
	MIMEType   string
	Width      *int
	Height     *int
	DurationMs *int
}

// pendingGeneration 记在进程内的首次生成参数，供异步 artifact_generation_wait 找回原始 prompt 等信息。
type pendingGeneration struct {
	Kind     string
	Tool     string
	Prompt   string
	Model    string
	Provider string
	Created  time.Time
}

var (
	// pendingGenerationMu 保护 pendingGenerations 并发读写。
	pendingGenerationMu sync.Mutex
	// pendingGenerations 按「提供者 + 任务 id」记录的异步生成上下文（进程重启后自然丢失，回退默认标题）。
	pendingGenerations = map[string]pendingGeneration{}
)

// taskIDPatterns 从生成服务返回文本中提取异步任务 id 的常见写法。
var taskIDPatterns = []*regexp.Regexp{
	regexp.MustCompile(`(?i)"(?:task_?id|id)"\s*:\s*"([A-Za-z0-9_.:-]+)"`),
	regexp.MustCompile(`(?i)(?:task[_\s-]?id|任务\s*(?:id|ID))\s*[:：=]\s*([A-Za-z0-9_.:-]+)`),
}

// durationMsPattern 从返回文本中提取可选的时长毫秒值。
var durationMsPattern = regexp.MustCompile(`(?i)"?duration_?ms"?\s*[:：=]\s*(\d+)`)

// buildGenerationTools 构造 LuluBot 自身的生成工具（artifact_image_generate / artifact_video_generate / artifact_generation_wait）。
func buildGenerationTools(caller protocol.Bot, artifacts *store.ArtifactStore, onChanged func(), provider GenerationProvider) []Tool {
	if provider == nil {
		return nil
	}
	generate := func(toolName, kind string, call func(context.Context, map[string]any) (*GenerationOutcome, error)) func(context.Context, map[string]any) (string, error) {
		return func(ctx context.Context, args map[string]any) (string, error) {
			resolvedArgs, err := resolveGenerationMediaArgs(args, artifacts)
			if err != nil {
				return "", err
			}
			prompt := optionalTextArgValue(args, "prompt")
			model := optionalTextArgValue(args, "model")
			outcome, err := call(ctx, resolvedArgs)
			if err != nil {
				return "", err
			}
			pending := pendingGeneration{Kind: kind, Tool: toolName, Prompt: prompt, Model: model, Provider: provider.Name()}
			return finishGeneration(caller, artifacts, onChanged, provider, pending, outcome, true, "")
		}
	}
	return []Tool{
		{
			Name:        "artifact_image_generate",
			Group:       protocol.ToolGroupArtifactImage,
			Description: "根据文字提示生成图片（或用参考图编辑图片）。图片会保存到制品库并返回可直接粘贴到 reply 的 ![标题](artifact://<id>) 片段与本机路径（仅供文件操作）；约 20 秒未完成时返回任务 id，用 artifact_generation_wait 继续等待。",
			Properties: map[string]map[string]any{
				"prompt":           strProp("要画什么，或如何修改参考图"),
				"size":             strProp("尺寸：WIDTHxHEIGHT（如 1024x1024）或比例（如 16:9）"),
				"quality":          strProp("可选 low / medium / high / xhigh / max / auto"),
				"resolution":       {"type": "string", "enum": []string{"1K", "2K", "4K", "auto"}, "description": "长边分辨率"},
				"n":                {"type": "integer", "minimum": 1, "maximum": 4, "description": "生成张数（默认 1）"},
				"background":       strProp("可选 transparent / opaque / auto"),
				"reference_images": {"type": "array", "items": map[string]any{"type": "string"}, "description": "参考图：artifact://<id> 制品引用、http(s) URL、data URL 或本机绝对路径"},
				"model":            strProp("可选指定图片模型（provider/model），留空用当前设置"),
				"complexity":       strProp("可选 low / medium / high"),
			},
			Required: []string{"prompt"},
			Handler:  generate("artifact_image_generate", protocol.ArtifactKindImage, provider.GenerateImage),
		},
		{
			Name:        "artifact_video_generate",
			Group:       protocol.ToolGroupArtifactVideo,
			Description: "根据文字提示生成短视频（可指定首帧图片）。视频会保存到制品库并返回可直接粘贴到 reply 的 [标题](artifact://<id>) 片段与本机路径（仅供文件操作）；耗时十秒到几分钟，未就绪时返回任务 id，用 artifact_generation_wait 继续等待。",
			Properties: map[string]map[string]any{
				"prompt":           strProp("视频内容：主体、动作与镜头"),
				"image":            strProp("可选首帧图片：artifact://<id> 制品引用、http(s) URL、data URL 或本机绝对路径"),
				"seconds":          {"type": "integer", "minimum": 1, "maximum": 15, "description": "视频时长（秒，1-15）"},
				"size":             strProp("比例（16:9 / 9:16 / 1:1 等）或 WIDTHxHEIGHT"),
				"model":            strProp("可选指定视频模型（provider/model）"),
				"reference_images": {"type": "array", "items": map[string]any{"type": "string"}, "description": "参考图列表，支持 artifact://<id> 制品引用、http(s) URL、data URL 或本机绝对路径"},
			},
			Required: []string{"prompt"},
			Handler:  generate("artifact_video_generate", protocol.ArtifactKindVideo, provider.GenerateVideo),
		},
		{
			Name:        "artifact_generation_wait",
			Group:       protocol.ToolGroupArtifactImage,
			AltGroups:   []string{protocol.ToolGroupArtifactVideo},
			Description: "按 artifact_image_generate / artifact_video_generate 返回的 id 等待并获取生成结果；仍未就绪时继续用同一个 id 调用，不要重新生成。",
			Properties: map[string]map[string]any{
				"id": strProp("生成任务 id"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				pending, ok := loadPendingGeneration(provider.Name(), id)
				if !ok {
					pending = pendingGeneration{Provider: provider.Name(), Tool: "artifact_generation_wait"}
				}
				outcome, err := provider.GenerationResult(ctx, id)
				if err != nil {
					return "", err
				}
				return finishGeneration(caller, artifacts, onChanged, provider, pending, outcome, false, id)
			},
		},
	}
}

// finishGeneration 统一保存生成媒体到内容库、维护异步任务映射并拼接输出文本。
func finishGeneration(
	caller protocol.Bot,
	artifacts *store.ArtifactStore,
	onChanged func(),
	provider GenerationProvider,
	pending pendingGeneration,
	outcome *GenerationOutcome,
	isGenerate bool,
	taskID string,
) (string, error) {
	if outcome == nil {
		outcome = &GenerationOutcome{}
	}
	now := time.Now()
	if isGenerate {
		if id := extractGenerationTaskID(outcome.Text); id != "" {
			taskID = id
		}
	}
	type savedArtifact struct {
		id    string
		kind  string
		title string
		path  string
	}
	var saved []savedArtifact
	for _, media := range outcome.Media {
		if artifacts == nil {
			return "", ToolError{Message: "制品存储未初始化"}
		}
		kind := media.Kind
		if kind == "" {
			kind = pending.Kind
		}
		if kind == "" {
			kind = mediaKindFromMIME(media.MIMEType)
		}
		if kind == "" {
			kind = generationKindUnknown
		}
		prompt := strings.TrimSpace(pending.Prompt)
		title := generationTitle(prompt, kind, now)
		var desc *string
		if prompt != "" {
			descCopy := pending.Prompt
			desc = &descCopy
		}
		source := &protocol.ArtifactSource{
			Type:   provider.Name(),
			Tool:   pending.Tool,
			Prompt: pending.Prompt,
			Model:  strings.TrimSpace(pending.Model),
		}
		var botIDPtr, botNamePtr *string
		if caller.ID != "" {
			botID := caller.ID
			botIDPtr = &botID
		}
		if caller.Name != "" {
			botName := caller.Name
			botNamePtr = &botName
		}
		meta, err := artifacts.CreateSingleFile(kind, store.ArtifactMediaParams{
			Data:        media.Data,
			MimeType:    media.MIMEType,
			Title:       title,
			Description: desc,
			BotID:       botIDPtr,
			BotName:     botNamePtr,
			Source:      source,
			Width:       media.Width,
			Height:      media.Height,
			DurationMs:  media.DurationMs,
		})
		if err != nil {
			return "", err
		}
		entryFile := ""
		if len(meta.Versions) > 0 {
			entryFile = meta.Versions[len(meta.Versions)-1].EntryFile
		}
		if entryFile == "" {
			entryFile = store.ArtifactEntryFileName
		}
		saved = append(saved, savedArtifact{
			id: meta.ID, kind: kind, title: meta.Title,
			path: filepath.Join(artifacts.Dir(), meta.ID, fmt.Sprintf("v%d", meta.CurrentVersion), entryFile),
		})
	}

	if len(saved) > 0 {
		if onChanged != nil {
			onChanged()
		}
		if taskID != "" {
			removePendingGeneration(provider.Name(), taskID)
		}
	} else if isGenerate && taskID != "" {
		pending.Provider = provider.Name()
		savePendingGeneration(provider.Name(), taskID, pending, now)
	}

	var parts []string
	if text := strings.TrimSpace(outcome.Text); text != "" {
		parts = append(parts, text)
	}
	if len(saved) > 0 {
		lines := make([]string, 0, len(saved))
		for _, item := range saved {
			link := fmt.Sprintf("[%s](artifact://%s)", item.title, item.id)
			if item.kind == protocol.ArtifactKindImage {
				link = fmt.Sprintf("![%s](artifact://%s)", item.title, item.id)
			}
			lines = append(lines, fmt.Sprintf("- %s（本机路径：`%s`，仅供文件操作）", link, item.path))
		}
		parts = append(parts, "已生成制品（可直接放到 reply 中）：\n"+strings.Join(lines, "\n"))
	}
	if len(parts) == 0 {
		return "完成", nil
	}
	return strings.Join(parts, "\n\n"), nil
}

// resolveGenerationMediaArgs 将 image / reference_images 中的 artifact:// 引用解析为本地制品文件路径。
func resolveGenerationMediaArgs(args map[string]any, artifactStore *store.ArtifactStore) (map[string]any, error) {
	resolved := make(map[string]any, len(args))
	for key, value := range args {
		resolved[key] = value
	}
	resolveOne := func(value string) (string, error) {
		trimmed := strings.TrimSpace(value)
		if !strings.HasPrefix(strings.ToLower(trimmed), store.ArtifactURLScheme+"://") {
			return value, nil
		}
		if artifactStore == nil {
			return "", ToolError{Message: "制品存储未初始化"}
		}
		localPath, err := artifactStore.ResolveArtifactURI(trimmed)
		if err != nil {
			return "", ToolError{Message: fmt.Sprintf("解析制品引用 %s 失败：%v", trimmed, err)}
		}
		return localPath, nil
	}
	if rawImage, ok := resolved["image"].(string); ok {
		next, err := resolveOne(rawImage)
		if err != nil {
			return nil, err
		}
		resolved["image"] = next
	}
	resolveList := func(raw any) (any, error) {
		switch list := raw.(type) {
		case []any:
			out := make([]any, len(list))
			for i, item := range list {
				if text, ok := item.(string); ok {
					next, err := resolveOne(text)
					if err != nil {
						return nil, err
					}
					out[i] = next
				} else {
					out[i] = item
				}
			}
			return out, nil
		case []string:
			out := make([]string, len(list))
			for i, item := range list {
				next, err := resolveOne(item)
				if err != nil {
					return nil, err
				}
				out[i] = next
			}
			return out, nil
		default:
			return raw, nil
		}
	}
	if list, ok := resolved["reference_images"]; ok {
		next, err := resolveList(list)
		if err != nil {
			return nil, err
		}
		resolved["reference_images"] = next
	}
	return resolved, nil
}

// extractGenerationTaskID 从服务返回文本中提取异步任务 id；提取不到返回空串。
func extractGenerationTaskID(text string) string {
	for _, pattern := range taskIDPatterns {
		if match := pattern.FindStringSubmatch(text); len(match) >= 2 {
			return strings.TrimSpace(match[1])
		}
	}
	return ""
}

// extractDurationMs 从服务返回文本中提取时长毫秒值（无则返回 nil）。
func extractDurationMs(text string) *int {
	match := durationMsPattern.FindStringSubmatch(text)
	if len(match) < 2 {
		return nil
	}
	value, err := strconv.Atoi(match[1])
	if err != nil || value <= 0 {
		return nil
	}
	return &value
}

// generationTitle 制品标题：优先取 prompt 截断约 24 字，留空时回退「图片/视频 · MM-DD HH:mm」默认标题。
func generationTitle(prompt, kind string, now time.Time) string {
	collapsed := strings.Join(strings.Fields(strings.TrimSpace(prompt)), " ")
	if collapsed != "" {
		runes := []rune(collapsed)
		if len(runes) > generationTitleMaxRunes {
			return string(runes[:generationTitleMaxRunes]) + "…"
		}
		return collapsed
	}
	return fmt.Sprintf("%s · %s", contentKindLabel(kind), now.Local().Format("01-02 15:04"))
}

// contentKindLabel 返回内容类型的中文展示名（未知类型原样展示标识）。
func contentKindLabel(kind string) string {
	switch kind {
	case protocol.ArtifactKindWeb:
		return "网页"
	case protocol.ArtifactKindImage:
		return "图片"
	case protocol.ArtifactKindVideo:
		return "视频"
	default:
		if strings.TrimSpace(kind) == "" {
			return "制品"
		}
		return kind
	}
}

// mediaKindFromMIME 根据 MIME 前缀推断内容类型。
func mediaKindFromMIME(mimeType string) string {
	normalized := strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0]))
	switch {
	case strings.HasPrefix(normalized, "image/"):
		return protocol.ArtifactKindImage
	case strings.HasPrefix(normalized, "video/"):
		return protocol.ArtifactKindVideo
	default:
		return ""
	}
}

func savePendingGeneration(provider, taskID string, pending pendingGeneration, now time.Time) {
	if taskID == "" {
		return
	}
	pending.Provider = provider
	pending.Created = now
	pendingGenerationMu.Lock()
	defer pendingGenerationMu.Unlock()
	if len(pendingGenerations) >= 256 {
		// 简单防无限增长：超过上限时清空最旧记录
		for key, item := range pendingGenerations {
			if now.Sub(item.Created) > time.Hour {
				delete(pendingGenerations, key)
			}
		}
	}
	pendingGenerations[provider+"\x00"+taskID] = pending
}

func loadPendingGeneration(provider, taskID string) (pendingGeneration, bool) {
	if taskID == "" {
		return pendingGeneration{}, false
	}
	pendingGenerationMu.Lock()
	defer pendingGenerationMu.Unlock()
	item, ok := pendingGenerations[provider+"\x00"+taskID]
	return item, ok
}

func removePendingGeneration(provider, taskID string) {
	if taskID == "" {
		return
	}
	pendingGenerationMu.Lock()
	defer pendingGenerationMu.Unlock()
	delete(pendingGenerations, provider+"\x00"+taskID)
}

func optionalTextArgValue(args map[string]any, key string) string {
	if value := optionalTextArg(args, key); value != nil {
		return *value
	}
	return ""
}
