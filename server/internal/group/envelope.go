package group

import (
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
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

// AttrOptional 构造可选字符串属性（value 为 nil 时输出阶段忽略）。
func AttrOptional(key string, value *string) Attr {
	return Attr{Key: key, Value: value}
}

// EscapeAttribute 转义 XML 属性值中的 &、<、" 与换行符。
func EscapeAttribute(value string) string {
	replacer := strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		`"`, "&quot;",
		"\n", " ",
	)
	return replacer.Replace(value)
}

// EscapeClosingTags 保留正文原样，仅转义可能提前闭合外层元素的结束标签。
func EscapeClosingTags(text string, tags ...string) string {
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
		b.WriteString(EscapeAttribute(*attr.Value))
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
	escaped := EscapeClosingTags(strings.TrimSpace(body), EnvelopeTag)
	return FormatElement(EnvelopeTag, attrs, escaped)
}

// BuildPrompt 拼装投递给群成员的消息上下文正文：
// 非补充消息附带 <members> 列表；超上限时附带 <omitted count="N"/>；每条未读发言包为 <message from="..." [mentions_you="true"]>。
func BuildPrompt(
	group protocol.BotGroup,
	recipient protocol.Bot,
	unseen []Message,
	bots []protocol.Bot,
	isFollowUp bool,
) string {
	botByID := make(map[string]protocol.Bot, len(bots))
	for _, b := range bots {
		botByID[b.ID] = b
	}

	senderName := func(senderBotID *string) string {
		if senderBotID == nil {
			return UserSenderName
		}
		if b, ok := botByID[*senderBotID]; ok {
			return b.Name
		}
		return UserSenderName
	}

	memberNames := make([]string, 0, len(group.MemberIDs))
	for _, id := range group.MemberIDs {
		b, ok := botByID[id]
		if !ok || !IsCollaborationEnabled(b) {
			continue
		}
		if b.ID == recipient.ID {
			memberNames = append(memberNames, b.Name+"（你）")
		} else {
			memberNames = append(memberNames, b.Name)
		}
	}

	shown := unseen
	omitted := 0
	if len(unseen) > MaxContextMessages {
		omitted = len(unseen) - MaxContextMessages
		shown = unseen[omitted:]
	}

	lines := make([]string, 0, len(shown)+2)
	if !isFollowUp {
		membersText := EscapeAttribute(strings.Join(memberNames, "、"))
		lines = append(lines, "<members>"+membersText+"、"+UserSenderName+"</members>")
	}
	if omitted > 0 {
		lines = append(lines, fmt.Sprintf(`<omitted count="%d"/>`, omitted))
	}
	for _, msg := range shown {
		attrs := []Attr{AttrString("from", senderName(msg.SenderBotID))}
		if MentionsBot(msg.Text, recipient) {
			attrs = append(attrs, AttrString("mentions_you", "true"))
		}
		body := EscapeClosingTags(msg.Text, MessageTag, EnvelopeTag)
		lines = append(lines, FormatElement(MessageTag, attrs, body))
	}
	return strings.Join(lines, "\n")
}

// FormatGroupTaskEnvelope 封包群成员新任务消息：<lulubot task="..." from="group" group="...">。
func FormatGroupTaskEnvelope(task protocol.DispatchTask, groupName string) string {
	resolvedGroup := groupName
	if resolvedGroup == "" && task.GroupID != nil {
		resolvedGroup = *task.GroupID
	}
	attrs := []Attr{
		AttrString("task", task.ID),
		AttrString("from", "group"),
		AttrString("group", resolvedGroup),
	}
	return WrapEnvelope(attrs, withAttachments(task.Prompt, task.Attachments))
}

// FormatGroupFollowUpEnvelope 封包群成员进行中任务的补充消息：<lulubot task="..." from="group" group="..." kind="followup">。
func FormatGroupFollowUpEnvelope(followUp protocol.TaskFollowUp, task protocol.DispatchTask, groupName string) string {
	resolvedGroup := groupName
	if resolvedGroup == "" && task.GroupID != nil {
		resolvedGroup = *task.GroupID
	}
	attrs := []Attr{
		AttrString("task", task.ID),
		AttrString("from", "group"),
		AttrString("group", resolvedGroup),
		AttrString("kind", KindFollowUp),
	}
	return WrapEnvelope(attrs, withAttachments(followUp.Prompt, followUp.Attachments))
}

// FormatGroupReminderEnvelope 封包群成员未调用 reply 时的提醒消息：<lulubot task="..." from="group" group="..." kind="reminder">。
func FormatGroupReminderEnvelope(task protocol.DispatchTask, groupName string) string {
	resolvedGroup := groupName
	if resolvedGroup == "" && task.GroupID != nil {
		resolvedGroup = *task.GroupID
	}
	attrs := []Attr{
		AttrString("task", task.ID),
		AttrString("from", "group"),
		AttrString("group", resolvedGroup),
		AttrString("kind", KindReminder),
	}
	return WrapEnvelope(attrs, reminderBody)
}

// FormatAttachmentElements 将附件中的划词、截图、文件与引用格式化为内联给 Agent 的 XML 子标签。
func FormatAttachmentElements(att *protocol.MessageAttachments) string {
	if att == nil {
		return ""
	}
	var lines []string
	if att.SelectedText != nil && *att.SelectedText != "" {
		fullText := ""
		if utf8.RuneCountInString(*att.SelectedText) > MaxInlineSelectionLength {
			fullText = EscapeClosingTags(*att.SelectedText, "selection")
		}
		if att.AppName != nil || att.WindowTitle != nil || fullText != "" {
			lines = append(lines, FormatElement("selection", []Attr{
				AttrOptional("app", att.AppName),
				AttrOptional("window", att.WindowTitle),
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
		}, EscapeClosingTags(q.Text, "quote")))
	}
	return strings.Join(lines, "\n")
}

func withAttachments(prompt string, att *protocol.MessageAttachments) string {
	elements := FormatAttachmentElements(att)
	if elements == "" {
		return prompt
	}
	return elements + "\n" + prompt
}
