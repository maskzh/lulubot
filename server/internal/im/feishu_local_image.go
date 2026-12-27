package im

import (
	"context"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 飞书本地图片识别与上传常量。
const (
	// FeishuMaxUploadImageBytes 飞书 IM 图片上传接口支持的单文件最大字节数（10 MiB）。
	FeishuMaxUploadImageBytes = 10 * 1024 * 1024
	// feishuImageKeyPrefix 飞书已上传图片 key 的统一前缀。
	feishuImageKeyPrefix = "img_"
	// fileSchemePrefix 本地 file URL 协议前缀。
	fileSchemePrefix = "file://"
	// httpSchemePrefix HTTP 协议前缀。
	httpSchemePrefix = "http://"
	// httpsSchemePrefix HTTPS 协议前缀。
	httpsSchemePrefix = "https://"
	// artifactSchemePrefix 制品跨端引用协议前缀。
	artifactSchemePrefix = "artifact://"
	// minFenceChars Markdown 围栏代码块定界符最小连续字符数。
	minFenceChars = 3
)

// SupportedFeishuImageMimeTypes 飞书 IM 图片上传接口支持的文件扩展名与 MIME 类型映射。
var SupportedFeishuImageMimeTypes = map[string]string{
	"png":  "image/png",
	"jpg":  "image/jpeg",
	"jpeg": "image/jpeg",
	"gif":  "image/gif",
	"webp": "image/webp",
	"bmp":  "image/bmp",
	"ico":  "image/x-icon",
	"tif":  "image/tiff",
	"tiff": "image/tiff",
}

// FeishuImageMimeType 根据文件扩展名返回飞书上传所需的 MIME 类型；不支持时返回 ("", false)。
func FeishuImageMimeType(path string) (string, bool) {
	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
	if ext == "" {
		return "", false
	}
	mime, ok := SupportedFeishuImageMimeTypes[ext]
	return mime, ok
}

// ResolveLocalImagePath 将 Markdown 或 A2UI 中的图片地址解析为标准化本地绝对路径；
// 远程 URL、飞书 img_key 或相对路径返回 ("", false)。
func ResolveLocalImagePath(rawDestination string) (string, bool) {
	trimmed := strings.TrimSpace(rawDestination)
	if trimmed == "" {
		return "", false
	}

	lowered := strings.ToLower(trimmed)
	if strings.HasPrefix(lowered, artifactSchemePrefix) {
		artifactStore := store.NewArtifactStore(store.ResolveHomeDir())
		localPath, err := artifactStore.ResolveArtifactURI(trimmed)
		if err != nil {
			return "", false
		}
		return localPath, true
	}
	if strings.HasPrefix(lowered, httpSchemePrefix) ||
		strings.HasPrefix(lowered, httpsSchemePrefix) ||
		strings.HasPrefix(lowered, feishuImageKeyPrefix) {
		return "", false
	}

	if strings.HasPrefix(lowered, fileSchemePrefix) {
		if parsed, err := url.Parse(trimmed); err == nil && strings.EqualFold(parsed.Scheme, "file") && strings.HasPrefix(parsed.Path, "/") {
			// url.Parse 已完成一次路径百分号解码，直接使用 parsed.Path 避免二次解码误伤含字面 %20 的文件名。
			return filepath.Clean(parsed.Path), true
		}
		// 兼容未做百分号编码的 file:///path/含空格或中文.png。
		remainder := trimmed[len(fileSchemePrefix):]
		if strings.HasPrefix(strings.ToLower(remainder), "localhost/") {
			remainder = remainder[len("localhost"):]
		}
		if !strings.HasPrefix(remainder, "/") {
			return "", false
		}
		if decoded, err := url.PathUnescape(remainder); err == nil {
			remainder = decoded
		}
		return filepath.Clean(remainder), true
	}

	if strings.HasPrefix(trimmed, "/") {
		return filepath.Clean(trimmed), true
	}

	if strings.HasPrefix(trimmed, "~/") {
		home, err := os.UserHomeDir()
		if err != nil || !strings.HasPrefix(home, "/") {
			return "", false
		}
		return filepath.Clean(filepath.Join(home, trimmed[2:])), true
	}

	return "", false
}

// ResolveMarkdownImages 扫描 Markdown 中的本地图片语法并上传替换为飞书 image_key
// （跳过代码块与行内代码、按路径去重上传、上传失败降级保留原文）。
func ResolveMarkdownImages(
	ctx context.Context,
	markdown string,
	upload func(ctx context.Context, localPath string) (string, error),
) string {
	matches := scanMarkdownImageMatches(markdown)
	if len(matches) == 0 {
		return markdown
	}

	type replacement struct {
		start int
		end   int
		value string
	}

	uploadCache := make(map[string]string)
	attempted := make(map[string]bool)
	replacements := make([]replacement, 0, len(matches))

	for _, match := range matches {
		localPath, ok := ResolveLocalImagePath(match.destination)
		if !ok {
			continue
		}
		var resolvedKey string
		if attempted[localPath] {
			resolvedKey = uploadCache[localPath]
		} else {
			attempted[localPath] = true
			if info, err := os.Stat(localPath); err == nil && !info.IsDir() {
				if key, err := upload(ctx, localPath); err == nil && key != "" {
					uploadCache[localPath] = key
					resolvedKey = key
				}
			}
		}
		if resolvedKey != "" {
			replacements = append(replacements, replacement{
				start: match.targetStart,
				end:   match.targetEnd,
				value: resolvedKey,
			})
		}
	}

	if len(replacements) == 0 {
		return markdown
	}

	var b strings.Builder
	b.Grow(len(markdown))
	cursor := 0
	for _, r := range replacements {
		b.WriteString(markdown[cursor:r.start])
		b.WriteString(r.value)
		cursor = r.end
	}
	b.WriteString(markdown[cursor:])
	return b.String()
}

// ResolveSurfaceImageKeys 解析 A2UI BotSurface 中所有 Image 组件的本地路径并上传，返回「原始 url -> image_key」映射。
func ResolveSurfaceImageKeys(
	ctx context.Context,
	surface protocol.BotSurface,
	upload func(ctx context.Context, localPath string) (string, error),
) map[string]string {
	rawURLs := ExtractSurfaceImageURLs(surface)
	if len(rawURLs) == 0 {
		return nil
	}

	uploadCache := make(map[string]string)
	attempted := make(map[string]bool)
	resolvedByRaw := make(map[string]string)

	for _, rawURL := range rawURLs {
		if _, done := resolvedByRaw[rawURL]; done {
			continue
		}
		localPath, ok := ResolveLocalImagePath(rawURL)
		if !ok {
			continue
		}
		var resolvedKey string
		if attempted[localPath] {
			resolvedKey = uploadCache[localPath]
		} else {
			attempted[localPath] = true
			if info, err := os.Stat(localPath); err == nil && !info.IsDir() {
				if key, err := upload(ctx, localPath); err == nil && key != "" {
					uploadCache[localPath] = key
					resolvedKey = key
				}
			}
		}
		if resolvedKey != "" {
			resolvedByRaw[rawURL] = resolvedKey
		}
	}
	return resolvedByRaw
}

type markdownImageMatch struct {
	targetStart int
	targetEnd   int
	destination string
}

type fenceHeader struct {
	ch            byte
	length        int
	isClosingOnly bool
}

func scanMarkdownImageMatches(markdown string) []markdownImageMatch {
	var matches []markdownImageMatch
	n := len(markdown)
	i := 0
	atLineStart := true
	var activeFenceChar byte
	activeFenceLen := 0

	for i < n {
		if atLineStart {
			if fence, ok := parseFenceHeader(markdown, i); ok {
				if activeFenceChar != 0 {
					if fence.ch == activeFenceChar && fence.length >= activeFenceLen && fence.isClosingOnly {
						activeFenceChar = 0
						activeFenceLen = 0
					}
				} else {
					activeFenceChar = fence.ch
					activeFenceLen = fence.length
				}
				i = advancePastLine(markdown, i)
				atLineStart = true
				continue
			}
			if activeFenceChar != 0 {
				i = advancePastLine(markdown, i)
				atLineStart = true
				continue
			}
		}

		ch := markdown[i]
		if ch == '\n' {
			i++
			atLineStart = true
			continue
		}
		atLineStart = false

		// 跳过反斜杠转义字符。
		if ch == '\\' {
			i += 2
			if i > n {
				i = n
			}
			continue
		}

		// 跳过行内代码（按反引号长度精确配对）。
		if ch == '`' {
			openEnd := skipRepeatedByte(markdown, i, '`')
			tickCount := openEnd - i
			if closeEnd, found := findClosingBackticks(markdown, openEnd, tickCount); found {
				i = closeEnd
			} else {
				i = openEnd
			}
			continue
		}

		// 匹配图片语法 ![alt](destination)。
		if ch == '!' && i+1 < n && markdown[i+1] == '[' {
			if match, nextIdx, ok := parseImageSyntax(markdown, i+1); ok {
				matches = append(matches, match)
				i = nextIdx
				continue
			}
		}

		i++
	}
	return matches
}

func parseFenceHeader(text string, lineStart int) (fenceHeader, bool) {
	n := len(text)
	cursor := lineStart
	leadingSpaces := 0
	for cursor < n && text[cursor] == ' ' && leadingSpaces < 3 {
		leadingSpaces++
		cursor++
	}
	if cursor >= n {
		return fenceHeader{}, false
	}
	fenceChar := text[cursor]
	if fenceChar != '`' && fenceChar != '~' {
		return fenceHeader{}, false
	}
	fenceEnd := skipRepeatedByte(text, cursor, fenceChar)
	length := fenceEnd - cursor
	if length < minFenceChars {
		return fenceHeader{}, false
	}

	tail := fenceEnd
	hasNonWS := false
	for tail < n && text[tail] != '\n' && text[tail] != '\r' {
		if text[tail] != ' ' && text[tail] != '\t' {
			hasNonWS = true
		}
		tail++
	}
	return fenceHeader{
		ch:            fenceChar,
		length:        length,
		isClosingOnly: !hasNonWS,
	}, true
}

func advancePastLine(text string, start int) int {
	n := len(text)
	for i := start; i < n; i++ {
		if text[i] == '\n' {
			return i + 1
		}
	}
	return n
}

func skipRepeatedByte(text string, start int, target byte) int {
	n := len(text)
	i := start
	for i < n && text[i] == target {
		i++
	}
	return i
}

func findClosingBackticks(text string, start, count int) (int, bool) {
	n := len(text)
	i := start
	for i < n {
		if text[i] == '`' {
			end := skipRepeatedByte(text, i, '`')
			if end-i == count {
				return end, true
			}
			i = end
		} else {
			i++
		}
	}
	return 0, false
}

func parseImageSyntax(text string, openBracket int) (markdownImageMatch, int, bool) {
	n := len(text)
	// 1. 扫描 [alt]。
	cursor := openBracket + 1
	bracketDepth := 1
	for cursor < n && bracketDepth > 0 {
		ch := text[cursor]
		if ch == '\\' {
			cursor += 2
			continue
		}
		if ch == '\n' {
			return markdownImageMatch{}, 0, false
		}
		if ch == '[' {
			bracketDepth++
		} else if ch == ']' {
			bracketDepth--
			if bracketDepth == 0 {
				break
			}
		}
		cursor++
	}
	if bracketDepth != 0 || cursor >= n {
		return markdownImageMatch{}, 0, false
	}

	openParen := cursor + 1
	if openParen >= n || text[openParen] != '(' {
		return markdownImageMatch{}, 0, false
	}

	// 2. 扫描 (destination [title])。
	destCursor := openParen + 1
	for destCursor < n && (text[destCursor] == ' ' || text[destCursor] == '\t') {
		destCursor++
	}
	if destCursor >= n {
		return markdownImageMatch{}, 0, false
	}

	targetStart := destCursor
	var destination string

	if text[destCursor] == '<' {
		innerStart := destCursor + 1
		scan := innerStart
		for scan < n && text[scan] != '>' && text[scan] != '\n' {
			scan++
		}
		if scan >= n || text[scan] != '>' {
			return markdownImageMatch{}, 0, false
		}
		destination = text[innerStart:scan]
		destCursor = scan + 1
	} else {
		scan := destCursor
		parenDepth := 0
		for scan < n {
			ch := text[scan]
			if ch == '\n' || ch == '\r' {
				return markdownImageMatch{}, 0, false
			}
			if ch == ' ' || ch == '\t' {
				break
			}
			if ch == '(' {
				parenDepth++
			} else if ch == ')' {
				if parenDepth == 0 {
					break
				}
				parenDepth--
			}
			scan++
		}
		destination = text[targetStart:scan]
		destCursor = scan
	}

	// 跳过目标与闭括号之间的可选空白/title，寻找匹配的 ')'。
	for destCursor < n && text[destCursor] != ')' {
		if text[destCursor] == '\n' {
			return markdownImageMatch{}, 0, false
		}
		destCursor++
	}
	if destCursor >= n || text[destCursor] != ')' || destination == "" {
		return markdownImageMatch{}, 0, false
	}

	return markdownImageMatch{
		targetStart: targetStart,
		targetEnd:   destCursor,
		destination: destination,
	}, destCursor + 1, true
}
