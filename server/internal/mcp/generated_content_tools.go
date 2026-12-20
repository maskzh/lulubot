package mcp

import (
	"context"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 网页内容跨端链接协议常量（artifact:// 链接保留为独立功能）。
const (
	// ArtifactURLScheme 跨端通用 Artifact URL Scheme。
	ArtifactURLScheme = "artifact"
)

func buildGeneratedContentTools(caller protocol.Bot, generatedContents *store.GeneratedContentStore, baseURL string, onChanged func()) []Tool {
	formatURLs := func(id string, version *int) (canonical string, httpURL string) {
		canonical = ArtifactURLScheme + "://" + id
		httpPath := protocol.GeneratedContentHTTPPrefix + id + "/"
		if version != nil {
			vSeg := "v" + strconv.Itoa(*version)
			canonical += "/" + vSeg
			httpPath += vSeg + "/"
		}
		if baseURL != "" {
			httpURL = strings.TrimRight(baseURL, "/") + httpPath
		}
		return canonical, httpURL
	}

	requireStore := func() error {
		if generatedContents == nil {
			return ToolError{Message: "生成内容存储未初始化"}
		}
		return nil
	}

	return []Tool{
		{
			Name:        "artifact_publish",
			Group:       protocol.ToolGroupArtifacts,
			Description: "发布一个沙箱托管的可交互网页（生成内容 · 网页）或为已有网页发布新版本（v1 → v2 → …）。至少通过 html、files[\"index.html\"] 或 source_dir 提供入口 index.html。页面在严格 CSP 沙箱中运行（connect-src 'none'，建议内联 CSS/JS 自包含）。发布后请在 reply 中附上返回的跨端链接 [标题](artifact://<id>)，Mac 与 iPhone 均可直接在应用内打开。",
			Properties: map[string]map[string]any{
				"title":       strProp("网页标题"),
				"id":          strProp("可选。小写字母/数字/连字符标识；传入已有 id 会发布新版本（v2/v3…），留空自动生成"),
				"description": strProp("可选。一句话说明网页内容"),
				"html":        strProp("可选。入口页面 index.html 的完整 HTML 源码"),
				"files": {
					"type":                 "object",
					"description":          "可选。附加静态文件映射（相对路径 -> UTF-8 文本内容，如 {\"app.js\": \"...\", \"style.css\": \"...\"}）",
					"additionalProperties": map[string]any{"type": "string"},
				},
				"source_dir": strProp("可选。本机静态站点目录绝对路径（须含 index.html），将打包复制到新版本目录"),
			},
			Required: []string{"title"},
			Handler: func(_ context.Context, args map[string]any) (string, error) {
				if err := requireStore(); err != nil {
					return "", err
				}
				title, err := requiredTextArg(args, "title")
				if err != nil {
					return "", err
				}

				payload := make(map[string][]byte)
				if srcDir := optionalTextArg(args, "source_dir"); srcDir != nil {
					if err := collectSourceDirFiles(*srcDir, payload); err != nil {
						return "", err
					}
				}

				if rawFiles, exists := args["files"]; exists && rawFiles != nil {
					fileMap, ok := rawFiles.(map[string]any)
					if !ok {
						return "", ToolError{Message: "files 必须为相对路径到字符串内容的映射对象"}
					}
					for rel, val := range fileMap {
						content, ok := val.(string)
						if !ok {
							return "", ToolError{Message: fmt.Sprintf("files[%q] 必须为 UTF-8 字符串", rel)}
						}
						if !store.IsSafeRelativePath(rel) {
							return "", fmt.Errorf("%w：%s", store.ErrInvalidGeneratedContentPath, rel)
						}
						payload[rel] = []byte(content)
					}
				}

				var htmlPtr *string
				if rawHTML, ok := args["html"].(string); ok {
					htmlPtr = &rawHTML
				}

				var id string
				if idPtr := optionalTextArg(args, "id"); idPtr != nil {
					id = *idPtr
				}
				botID := caller.ID
				botName := caller.Name
				meta, err := generatedContents.PublishGeneratedContent(store.GeneratedContentPublishParams{
					ID:          id,
					Title:       title,
					Description: optionalTextArg(args, "description"),
					BotID:       &botID,
					BotName:     &botName,
					HTML:        htmlPtr,
					Files:       payload,
				})
				if err != nil {
					return "", err
				}
				if onChanged != nil {
					onChanged()
				}

				canonical, httpURL := formatURLs(meta.ID, nil)
				lines := []string{
					fmt.Sprintf("已发布生成网页「%s」", meta.Title),
					fmt.Sprintf("- id: %s", meta.ID),
					fmt.Sprintf("- version: v%d", meta.CurrentVersion),
					fmt.Sprintf("- 跨端链接（请放到 reply 中）: [%s](%s)", meta.Title, canonical),
				}
				if httpURL != "" {
					lines = append(lines, fmt.Sprintf("- 本机 HTTP 预览: %s", httpURL))
				}
				return strings.Join(lines, "\n"), nil
			},
		},
		{
			Name:        "artifact_list",
			Group:       protocol.ToolGroupArtifacts,
			Description: "列出已发布的生成内容（id、类型、标题、最新版本、更新时间与跨端链接），覆盖网页、图片、视频等所有类型。",
			Properties: map[string]map[string]any{
				"bot_only": boolProp("是否仅列出当前 Bot 创建的网页，默认 false"),
			},
			Required: []string{},
			Handler: func(_ context.Context, args map[string]any) (string, error) {
				if err := requireStore(); err != nil {
					return "", err
				}
				botOnly := false
				if b, ok := boolArg(args, "bot_only"); ok {
					botOnly = b
				}
				filterBotID := ""
				if botOnly {
					filterBotID = caller.ID
				}
				items := generatedContents.List(filterBotID)
				if len(items) == 0 {
					return "暂无已发布的生成内容。", nil
				}
				lines := make([]string, 0, len(items))
				for _, meta := range items {
					canonical, _ := formatURLs(meta.ID, nil)
					desc := ""
					if meta.Description != nil && *meta.Description != "" {
						desc = " — " + *meta.Description
					}
					owner := ""
					if meta.BotName != nil && *meta.BotName != "" {
						owner = " · by " + *meta.BotName
					}
					updatedAt := meta.UpdatedAt.Time.UTC().Format(time.RFC3339)
					lines = append(lines, fmt.Sprintf("- `%s` (v%d) **%s**%s%s · %s · 更新于 %s",
						meta.ID, meta.CurrentVersion, meta.Title, desc, owner, canonical, updatedAt))
				}
				return strings.Join(lines, "\n"), nil
			},
		},
		{
			Name:        "artifact_read",
			Group:       protocol.ToolGroupArtifacts,
			Description: "读取指定生成的网页内容元信息、文件列表及指定文件源码（默认入口 index.html），便于在已有版本基础上继续迭代。",
			Properties: map[string]map[string]any{
				"id":      strProp("生成内容 ID"),
				"version": intProp("可选，版本号（如 1、2）；留空读最新版本"),
				"file":    strProp("可选，相对文件路径；默认使用入口文件"),
			},
			Required: []string{"id"},
			Handler: func(_ context.Context, args map[string]any) (string, error) {
				if err := requireStore(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				meta, err := generatedContents.LoadMeta(id)
				if err != nil {
					return "", err
				}
				version := meta.CurrentVersion
				if v, ok := intArg(args, "version"); ok {
					version = v
				}
				file := store.GeneratedContentEntryFileName
				for _, v := range meta.Versions {
					if v.Version == version && v.EntryFile != "" {
						file = v.EntryFile
						break
					}
				}
				if f := optionalTextArg(args, "file"); f != nil {
					file = *f
				}
				files, err := generatedContents.ListFiles(id, &version)
				if err != nil {
					return "", err
				}
				content, truncated, err := generatedContents.ReadFileText(id, &version, file, store.GeneratedContentMaxReadTextBytes)
				if err != nil {
					return "", err
				}
				var refVersion *int
				if version != meta.CurrentVersion {
					refVersion = &version
				}
				canonical, _ := formatURLs(id, refVersion)
				truncSuffix := ""
				if truncated {
					truncSuffix = fmt.Sprintf("（已截断前 %d KB）", store.GeneratedContentMaxReadTextBytes/1024)
				}
				lines := []string{
					fmt.Sprintf("# %s (`%s` · v%d/v%d)", meta.Title, meta.ID, version, meta.CurrentVersion),
				}
				if meta.Description != nil && *meta.Description != "" {
					lines = append(lines, fmt.Sprintf("说明: %s", *meta.Description))
				}
				lines = append(lines,
					fmt.Sprintf("链接: %s", canonical),
					fmt.Sprintf("文件: %s", strings.Join(files, ", ")),
					"",
					fmt.Sprintf("## %s%s", file, truncSuffix),
					"```",
					content,
					"```",
				)
				return strings.Join(lines, "\n"), nil
			},
		},
		{
			Name:        "artifact_delete",
			Group:       protocol.ToolGroupArtifacts,
			Description: "永久删除指定 ID 的生成内容及其所有历史版本。",
			Properties: map[string]map[string]any{
				"id": strProp("要删除的生成内容 ID"),
			},
			Required: []string{"id"},
			Handler: func(_ context.Context, args map[string]any) (string, error) {
				if err := requireStore(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				if err := generatedContents.Delete(id); err != nil {
					return "", err
				}
				if onChanged != nil {
					onChanged()
				}
				return fmt.Sprintf("已删除生成内容：%s", id), nil
			},
		},
	}
}

// collectSourceDirFiles 递归收集静态目录中的非隐藏常规文件，忽略软链并阻止逃逸与超限。
func collectSourceDirFiles(rawDir string, payload map[string][]byte) error {
	expanded := expandTilde(rawDir)
	realRoot, err := filepath.EvalSymlinks(expanded)
	if err != nil {
		return fmt.Errorf("%w：%s", store.ErrInvalidGeneratedContentPath, rawDir)
	}
	info, err := os.Stat(realRoot)
	if err != nil || !info.IsDir() {
		return fmt.Errorf("%w：%s", store.ErrInvalidGeneratedContentPath, rawDir)
	}

	prefix := realRoot
	if !strings.HasSuffix(prefix, string(filepath.Separator)) {
		prefix += string(filepath.Separator)
	}
	runningBytes := 0
	for _, b := range payload {
		runningBytes += len(b)
	}

	return filepath.WalkDir(realRoot, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if path != realRoot && strings.HasPrefix(d.Name(), ".") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if !d.Type().IsRegular() {
			return nil
		}
		realPath, err := filepath.EvalSymlinks(path)
		if err != nil || !strings.HasPrefix(realPath, prefix) {
			return nil
		}
		rel := filepath.ToSlash(strings.TrimPrefix(realPath, prefix))
		if !store.IsSafeRelativePath(rel) {
			return nil
		}
		if len(payload) >= store.GeneratedContentMaxFileCount {
			return fmt.Errorf("%w：文件数量超过上限（最多 %d 个）", store.ErrGeneratedContentLimitExceeded, store.GeneratedContentMaxFileCount)
		}
		fi, err := d.Info()
		if err != nil {
			return err
		}
		if runningBytes+int(fi.Size()) > store.GeneratedContentMaxPublishBytes {
			return fmt.Errorf("%w：总体积超过上限（最大 %d MB）", store.ErrGeneratedContentLimitExceeded, store.GeneratedContentMaxPublishBytes/1024/1024)
		}
		data, err := os.ReadFile(realPath)
		if err != nil {
			return err
		}
		runningBytes += len(data)
		payload[rel] = data
		return nil
	})
}

func expandTilde(path string) string {
	if path == "~" || strings.HasPrefix(path, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if path == "~" {
				return home
			}
			return filepath.Join(home, path[2:])
		}
	}
	return path
}
