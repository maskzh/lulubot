package envelope

import (
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 消息封包与附件内联格式化常量。
const (
	// envelopeTag 投递消息外层 XML 封包标签名。
	envelopeTag = "lulubot"
	// maxInlineSelectionLength 划词选区直接展开进正文的最大字符数（超出在 <selection> 附全文）。
	maxInlineSelectionLength = 2000
	// screenshotFileName 归档截图默认文件名。
	screenshotFileName = "screenshot.png"
	// attachmentKindImage 图片类型附件标识。
	attachmentKindImage = "image"
)

// Attr XML 标签键值对；Value 为 nil 时省略该属性。
type Attr struct {
	Key   string
	Value *string
}

// AttrString 构造非空字符串属性。
func AttrString(key, value string) Attr {
	v := value
	return Attr{Key: key, Value: &v}
}

// attrOptional 构造可选字符串属性（value 为 nil 时输出阶段忽略）。
func attrOptional(key string, value *string) Attr {
	return Attr{Key: key, Value: value}
}

// escapeAttribute 转义 XML 属性值中的 &、<、" 与换行符。
func escapeAttribute(value string) string {
	replacer := strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		`"`, "&quot;",
		"\n", " ",
	)
	return replacer.Replace(value)
}

// escapeClosingTags 保留正文原样，仅转义可能提前闭合外层元素的结束标签。
func escapeClosingTags(text string, tags ...string) string {
	out := text
	for _, tag := range tags {
		out = strings.ReplaceAll(out, "</"+tag, "&lt;/"+tag)
	}
	return out
}

// FormatElement 拼装单个 XML 元素；正文为空时自闭合，正文由调用方负责转义。
func FormatElement(name string, attrs []Attr, body string) string {
	var b strings.Builder
	b.WriteByte('<')
	b.WriteString(name)
	for _, attr := range attrs {
		if attr.Value == nil {
			continue
		}
		b.WriteByte(' ')
		b.WriteString(attr.Key)
		b.WriteString(`="`)
		b.WriteString(escapeAttribute(*attr.Value))
		b.WriteByte('"')
	}
	if body == "" {
		b.WriteString("/>")
		return b.String()
	}
	b.WriteString(">\n")
	b.WriteString(body)
	b.WriteString("\n</")
	b.WriteString(name)
	b.WriteByte('>')
	return b.String()
}

// WrapEnvelope 使用 <lulubot ...> 外层标签包裹正文，自动裁剪首尾空白并转义 </lulubot。
func WrapEnvelope(attrs []Attr, body string) string {
	escaped := escapeClosingTags(strings.TrimSpace(body), envelopeTag)
	return FormatElement(envelopeTag, attrs, escaped)
}

// FormatAttachmentElements 将附件中的划词、截图、文件与引用格式化为内联给 Agent 的 XML 子标签。
func FormatAttachmentElements(att *protocol.MessageAttachments) string {
	if att == nil {
		return ""
	}
	var lines []string
	if att.SelectedText != nil && *att.SelectedText != "" {
		fullText := ""
		if utf8.RuneCountInString(*att.SelectedText) > maxInlineSelectionLength {
			fullText = escapeClosingTags(*att.SelectedText, "selection")
		}
		if att.AppName != nil || att.WindowTitle != nil || fullText != "" {
			lines = append(lines, FormatElement("selection", []Attr{
				attrOptional("app", att.AppName),
				attrOptional("window", att.WindowTitle),
			}, fullText))
		}
	}
	if att.ScreenshotPath != nil && *att.ScreenshotPath != "" {
		lines = append(lines, FormatElement("attachment", []Attr{
			AttrString("kind", attachmentKindImage),
			AttrString("name", screenshotFileName),
			AttrString("path", *att.ScreenshotPath),
		}, ""))
	}
	for _, item := range att.Items {
		lines = append(lines, FormatElement("attachment", []Attr{
			AttrString("kind", item.Kind),
			AttrString("name", item.DisplayName),
			AttrString("path", item.PathOrURL),
		}, ""))
	}
	for _, q := range att.QuotedMessages {
		lines = append(lines, FormatElement("quote", []Attr{
			AttrString("from", q.Source),
		}, escapeClosingTags(q.Text, "quote")))
	}
	return strings.Join(lines, "\n")
}
