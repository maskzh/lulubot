package group

import (
	"crypto/md5"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 群聊核心约束与会话常量。
const (
	// MinMembers 群聊成员数量下限。
	MinMembers = 2
	// MaxMembers 群聊成员数量上限。
	MaxMembers = 6
	// MaxBotMessagesPerUserMessage 用户每次发言后，Bot 之间最多连续发言条数（防止无限循环接话）。
	MaxBotMessagesPerUserMessage = 12
	// MaxContextMessages 投递给成员时最多附带的未读消息条数（更早的消息折叠为 omitted）。
	MaxContextMessages = 20
	// GroupSessionMarker 群聊独立会话终端名中的标记段（<Bot 终端名>-g<群 ID 前缀>）。
	GroupSessionMarker = "-g"
	// GroupSessionIDLength 群聊终端名中截取的群 ID 前缀长度。
	GroupSessionIDLength = 6
	// EnvelopeTag 投递消息外层 XML 封包标签名。
	EnvelopeTag = "lulubot"
	// MessageTag 群聊单条发言的 XML 标签名。
	MessageTag = "message"
	// KindFollowUp 对进行中任务补充消息的类型标识。
	KindFollowUp = "followup"
	// KindReminder 本轮结束未调用 reply 时的提醒类型标识。
	KindReminder = "reminder"
	// UserSenderName 群消息中用户发言的默认显示名。
	UserSenderName = "用户"
	// BotTokenKind 内联 @ Bot 胶囊的类型标识。
	BotTokenKind = "bot"
	// BotTokenSymbol 内联 @ Bot 胶囊的默认图标标识。
	BotTokenSymbol = "person.crop.circle"
	// MaxArchiveBytes 非临时图片附件归档到 inbox 目录的最大字节数（50 MiB）。
	MaxArchiveBytes int64 = 50 * 1024 * 1024
	// MaxInlineSelectionLength 划词选区直接展开进正文的最大字符数（超出在 <selection> 附全文）。
	MaxInlineSelectionLength = 2000
	// groupsSubdirName 群聊数据目录在根目录下的子目录名。
	groupsSubdirName = "groups"
	// inboxSubdirName 任务附件归档子目录名。
	inboxSubdirName = "inbox"
	// attachmentsSubdirName 归档附件文件子目录名。
	attachmentsSubdirName = "attachments"
	// screenshotFileName 归档截图默认文件名。
	screenshotFileName = "screenshot.png"
	// screenshotAttachmentKey 截图在内联胶囊中的附件键名。
	screenshotAttachmentKey = "screenshot"
	// attachmentKindURL 链接类型附件标识（无需复制本地文件）。
	attachmentKindURL = "url"
	// attachmentKindImage 图片类型附件标识。
	attachmentKindImage = "image"
	// defaultDirPerm 创建归档目录使用的默认权限。
	defaultDirPerm os.FileMode = 0o755
	// defaultFilePerm 创建归档文件使用的默认权限。
	defaultFilePerm os.FileMode = 0o644
	// reminderBody 未调用 reply 时的提醒正文。
	reminderBody = "你结束了本轮工作，但没有调用 reply，对方看不到你的任何回复。"
)

// 群聊领域错误。
var (
	// ErrInvalidMembers 群成员数量不合法或包含不存在的 Bot。
	ErrInvalidMembers = fmt.Errorf("群聊需要 %d–%d 个已存在的 Bot", MinMembers, MaxMembers)
	// ErrCollaborationDisabled 目标 Bot 未开启协作能力。
	ErrCollaborationDisabled = errors.New("Bot 未开启协作能力，无法加入群聊")
	// ErrGroupNotFound 群聊不存在。
	ErrGroupNotFound = errors.New("群聊已不存在")
)

// CollaborationDisabledError 携带具体 Bot 名称的协作未开启错误。
type CollaborationDisabledError struct {
	BotName string
}

// Error 返回可读错误说明。
func (e *CollaborationDisabledError) Error() string {
	return fmt.Sprintf("Bot「%s」未开启协作能力，无法加入群聊", e.BotName)
}

// Unwrap 支持使用 errors.Is(err, ErrCollaborationDisabled) 匹配。
func (e *CollaborationDisabledError) Unwrap() error {
	return ErrCollaborationDisabled
}

// IsCollaborationEnabled 判断 Bot 是否开启了协作工具组。
func IsCollaborationEnabled(bot protocol.Bot) bool {
	return !slices.Contains(bot.DisabledToolGroups, protocol.ToolGroupCollaboration)
}

// IsGroupPost 判断任务是否为用户在群里的发言（botId == groupId）。
func IsGroupPost(task protocol.DispatchTask) bool {
	return task.GroupID != nil && *task.GroupID != "" && task.BotID == *task.GroupID
}

// IsGroupMemberTask 判断任务是否为投递给群成员的处理任务（botId != groupId）。
func IsGroupMemberTask(task protocol.DispatchTask) bool {
	return task.GroupID != nil && *task.GroupID != "" && task.BotID != *task.GroupID
}

// SessionName 生成 Bot 在指定群聊中的独立终端名：<Bot 终端名>-g<群 ID 前缀>。
func SessionName(baseSessionName, groupID string) string {
	prefix := groupID
	if len(prefix) > GroupSessionIDLength {
		prefix = prefix[:GroupSessionIDLength]
	}
	return baseSessionName + GroupSessionMarker + prefix
}

// IsGroupSessionName 判断终端名是否属于指定 Bot 的群聊独立会话。
func IsGroupSessionName(name, baseSessionName string) bool {
	return strings.HasPrefix(name, baseSessionName+GroupSessionMarker)
}

// DerivedSessionID 基于 botId 与 scope 计算确定性的 RFC 4122 v3（MD5）小写 UUID。
func DerivedSessionID(botID, scope string) string {
	sum := md5.Sum([]byte(botID + "/" + scope))
	// 标为 RFC 4122 第 3 版（基于名字的 MD5）UUID
	sum[6] = (sum[6] & 0x0f) | 0x30
	sum[8] = (sum[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", sum[0:4], sum[4:6], sum[6:8], sum[8:10], sum[10:16])
}

// GroupSession 派生该 Bot 在指定群聊中的独立会话副本（不改 Bot ID、工作目录与记忆命名空间）。
func GroupSession(bot protocol.Bot, groupID string, hasConversation bool) protocol.Bot {
	session := bot
	session.HerdrSessionName = SessionName(bot.HerdrSessionName, groupID)
	derived := DerivedSessionID(bot.ID, groupID)
	session.SessionID = &derived
	session.HasConversation = hasConversation
	return session
}

// DataDir 返回指定群聊在根目录下的归档数据目录路径（<rootDir>/groups/<groupID>）。
func DataDir(rootDir, groupID string) string {
	return filepath.Join(rootDir, groupsSubdirName, groupID)
}

// InboxDir 返回单条任务或补充消息的附件归档目录（<baseDir>/inbox/<id>）。
func InboxDir(baseDir, id string) string {
	return filepath.Join(baseDir, inboxSubdirName, id)
}

// HasAttachments 判断附件结构是否包含任何实质内容。
func HasAttachments(att *protocol.MessageAttachments) bool {
	if att == nil {
		return false
	}
	return att.AppName != nil ||
		att.BundleIdentifier != nil ||
		att.WindowTitle != nil ||
		(att.SelectedText != nil && *att.SelectedText != "") ||
		(att.ScreenshotPath != nil && *att.ScreenshotPath != "") ||
		len(att.Items) > 0 ||
		len(att.QuotedMessages) > 0
}

// ArchiveAttachments 将截图、临时附件与图片副本归档到 <baseDir>/inbox/<id>，并同步重映射消息片段中的路径。
func ArchiveAttachments(
	attachments *protocol.MessageAttachments,
	id string,
	baseDir string,
	segments []protocol.MessageSegment,
) (*protocol.MessageAttachments, []protocol.MessageSegment, error) {
	if !HasAttachments(attachments) {
		return nil, cloneSegments(segments), nil
	}

	inbox := InboxDir(baseDir, id)
	persisted := cloneAttachments(*attachments)
	persistedPathsByKey := make(map[string]string)

	if persisted.ScreenshotPath != nil && fileExists(*persisted.ScreenshotPath) {
		if err := os.MkdirAll(inbox, defaultDirPerm); err != nil {
			return nil, nil, err
		}
		dest := filepath.Join(inbox, screenshotFileName)
		if err := copyFileReplace(*persisted.ScreenshotPath, dest); err != nil {
			return nil, nil, err
		}
		persisted.ScreenshotPath = &dest
		persistedPathsByKey[screenshotAttachmentKey] = dest
	}

	if len(persisted.Items) > 0 {
		attachmentsDir := filepath.Join(inbox, attachmentsSubdirName)
		for i, item := range persisted.Items {
			if !shouldArchiveItem(item) {
				persistedPathsByKey[item.ID] = item.PathOrURL
				continue
			}
			if err := os.MkdirAll(attachmentsDir, defaultDirPerm); err != nil {
				return nil, nil, err
			}
			preferredName := filepath.Base(item.PathOrURL)
			if preferredName == "" || preferredName == "." || preferredName == string(filepath.Separator) {
				ext := filepath.Ext(item.PathOrURL)
				if ext == "" {
					preferredName = item.ID
				} else {
					preferredName = item.ID + ext
				}
			}
			dest := filepath.Join(attachmentsDir, preferredName)
			if fileExists(dest) {
				dest = filepath.Join(attachmentsDir, item.ID+"-"+preferredName)
			}
			if err := copyFileReplace(item.PathOrURL, dest); err != nil {
				return nil, nil, err
			}
			persisted.Items[i].PathOrURL = dest
			persisted.Items[i].IsTemporary = false
			persistedPathsByKey[item.ID] = dest
		}
	}

	persistedSegments := remapSegmentPaths(segments, persistedPathsByKey)
	return &persisted, persistedSegments, nil
}

func shouldArchiveItem(item protocol.AttachmentItem) bool {
	if item.Kind == attachmentKindURL || item.PathOrURL == "" {
		return false
	}
	info, err := os.Stat(item.PathOrURL)
	if err != nil || info.IsDir() {
		return false
	}
	if item.IsTemporary {
		return true
	}
	if item.Kind != attachmentKindImage {
		return false
	}
	return info.Size() > 0 && info.Size() <= MaxArchiveBytes
}

func copyFileReplace(srcPath, dstPath string) error {
	src, err := os.Open(srcPath)
	if err != nil {
		return err
	}
	defer src.Close()

	dst, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, defaultFilePerm)
	if err != nil {
		return err
	}
	if _, err := io.Copy(dst, src); err != nil {
		_ = dst.Close()
		_ = os.Remove(dstPath)
		return err
	}
	return dst.Close()
}

func fileExists(path string) bool {
	if path == "" {
		return false
	}
	_, err := os.Stat(path)
	return err == nil
}

func remapSegmentPaths(segments []protocol.MessageSegment, pathsByKey map[string]string) []protocol.MessageSegment {
	if segments == nil {
		return nil
	}
	out := cloneSegments(segments)
	for i := range out {
		if out[i].Type != protocol.SegmentTypeToken || out[i].Token == nil || out[i].Token.AttachmentKey == nil {
			continue
		}
		permanentPath, ok := pathsByKey[*out[i].Token.AttachmentKey]
		if !ok {
			continue
		}
		tok := *out[i].Token
		if strPtrEqual(tok.Detail, tok.OpenPathOrURL) {
			p := permanentPath
			tok.Detail = &p
		}
		p := permanentPath
		tok.OpenPathOrURL = &p
		out[i].Token = &tok
	}
	return out
}

func cloneSegments(segments []protocol.MessageSegment) []protocol.MessageSegment {
	if segments == nil {
		return nil
	}
	out := make([]protocol.MessageSegment, len(segments))
	for i, seg := range segments {
		copied := protocol.MessageSegment{Type: seg.Type}
		if seg.Text != nil {
			s := *seg.Text
			copied.Text = &s
		}
		if seg.Token != nil {
			tok := *seg.Token
			copied.Token = &tok
		}
		out[i] = copied
	}
	return out
}

func cloneAttachments(att protocol.MessageAttachments) protocol.MessageAttachments {
	out := att
	if att.Items != nil {
		out.Items = append([]protocol.AttachmentItem(nil), att.Items...)
	}
	if att.QuotedMessages != nil {
		out.QuotedMessages = append([]protocol.QuotedMessage(nil), att.QuotedMessages...)
	}
	return out
}

func strPtrEqual(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

// newUUID 生成随机 UUID v4 小写字符串。
func newUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%s-%s-%s-%s-%s",
		hex.EncodeToString(b[0:4]),
		hex.EncodeToString(b[4:6]),
		hex.EncodeToString(b[6:8]),
		hex.EncodeToString(b[8:10]),
		hex.EncodeToString(b[10:16]),
	)
}
