package im

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// IM 渠道类型、域名、会话形态与附件类别常量。
const (
	// ChannelKindFeishu 飞书 IM 渠道标识。
	ChannelKindFeishu = "feishu"
	// FeishuDomainChina 中国版飞书服务区域标识。
	FeishuDomainChina = "feishu"
	// FeishuDomainLark 国际版 Lark 服务区域标识。
	FeishuDomainLark = "lark"
	// FeishuBaseURLChina 中国版飞书开放平台基础域名。
	FeishuBaseURLChina = "https://open.feishu.cn"
	// FeishuBaseURLLark 国际版 Lark 开放平台基础域名。
	FeishuBaseURLLark = "https://open.larksuite.com"
	// ChatTypeDirect 单聊会话形态。
	ChatTypeDirect = "direct"
	// ChatTypeGroup 群聊会话形态。
	ChatTypeGroup = "group"
	// ChatScopeDirectOnly 仅响应单聊消息策略。
	ChatScopeDirectOnly = "directOnly"
	// ChatScopeDirectAndGroupMention 响应单聊与群聊 @Bot 消息策略。
	ChatScopeDirectAndGroupMention = "directAndGroupMention"
	// AttachmentKindImage 图片附件类别。
	AttachmentKindImage = "image"
	// AttachmentKindFile 普通文件附件类别。
	AttachmentKindFile = "file"
	// AttachmentKindVideo 视频附件类别。
	AttachmentKindVideo = "video"
	// AttachmentKindAudio 音频附件类别。
	AttachmentKindAudio = "audio"
	// attachmentOnlyFallbackPrompt 纯附件无正文时提供给 Agent 的默认引导提示词。
	attachmentOnlyFallbackPrompt = "请分析附带的图片或内容并给出简明结论。"
)

// IM 驱动事件种类常量。
type DriverEventKind string

const (
	// DriverEventStateChanged 渠道连接状态变化事件。
	DriverEventStateChanged DriverEventKind = "stateChanged"
	// DriverEventMessageReceived 收到归一化后的 IM 入站消息事件。
	DriverEventMessageReceived DriverEventKind = "messageReceived"
)

// IM 通用哨兵错误。
var (
	// ErrInvalidConfiguration IM 渠道配置不完整或非法。
	ErrInvalidConfiguration = errors.New("IM 配置无效")
	// ErrUnsupportedChannel 暂不支持该 IM 渠道类型或能力。
	ErrUnsupportedChannel = errors.New("暂不支持的 IM 渠道")
	// ErrDriverNotConnected 目标 IM 渠道当前未处于连接运行态。
	ErrDriverNotConnected = errors.New("IM 渠道未连接")
	// ErrAPI 远程 IM 开放平台接口返回业务错误。
	ErrAPI = errors.New("IM 接口报错")
	// ErrNetwork 远程 IM 请求发生网络或协议层错误。
	ErrNetwork = errors.New("IM 网络错误")
)

// APIError 表示 IM 平台接口返回了非零业务错误码。
type APIError struct {
	Code    int
	Message string
}

// Error 返回中文接口报错说明。
func (e *APIError) Error() string {
	return fmt.Sprintf("接口报错（%d）：%s", e.Code, e.Message)
}

// Unwrap 支持 errors.Is 判断 ErrAPI。
func (e *APIError) Unwrap() error {
	return ErrAPI
}

// ChannelKey 标识某个 Bot 下的单个 IM 渠道实例。
type ChannelKey struct {
	BotID     string
	ChannelID string
}

// FeishuBaseURL 根据区域配置返回对应的飞书/Lark 开放平台域名。
func FeishuBaseURL(domain string) string {
	if strings.EqualFold(strings.TrimSpace(domain), FeishuDomainLark) {
		return FeishuBaseURLLark
	}
	return FeishuBaseURLChina
}

// IsFeishuConfigured 判断飞书凭据是否填写完整。
func IsFeishuConfigured(cfg *protocol.FeishuChannelConfig) bool {
	if cfg == nil {
		return false
	}
	return strings.TrimSpace(cfg.AppID) != "" && strings.TrimSpace(cfg.AppSecret) != ""
}

// IsChannelReadyToConnect 判断渠道配置是否满足启动长连接的条件（已启用且凭据完整）。
func IsChannelReadyToConnect(cfg protocol.IMChannelConfig) bool {
	if !cfg.Enabled {
		return false
	}
	switch cfg.Kind {
	case ChannelKindFeishu:
		return IsFeishuConfigured(cfg.Feishu)
	default:
		return false
	}
}

// StateDisconnected 构造未连接状态。
func StateDisconnected() protocol.IMConnectionState {
	return protocol.IMConnectionState{State: protocol.IMStateDisconnected}
}

// StateConnecting 构造连接中状态。
func StateConnecting() protocol.IMConnectionState {
	return protocol.IMConnectionState{State: protocol.IMStateConnecting}
}

// StateConnected 构造已连接状态（botDisplayName 为空时不携带该字段）。
func StateConnected(botDisplayName string) protocol.IMConnectionState {
	trimmed := strings.TrimSpace(botDisplayName)
	if trimmed == "" {
		return protocol.IMConnectionState{State: protocol.IMStateConnected}
	}
	return protocol.IMConnectionState{
		State:          protocol.IMStateConnected,
		BotDisplayName: &trimmed,
	}
}

// StateFailed 构造连接失败状态。
func StateFailed(message string) protocol.IMConnectionState {
	return protocol.IMConnectionState{
		State:   protocol.IMStateFailed,
		Message: &message,
	}
}

// ConnectionStateEqual 比较两个 IMConnectionState 是否完全相等。
func ConnectionStateEqual(a, b protocol.IMConnectionState) bool {
	if a.State != b.State {
		return false
	}
	if !strPtrEqual(a.BotDisplayName, b.BotDisplayName) {
		return false
	}
	return strPtrEqual(a.Message, b.Message)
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

// IncomingAttachment 从 IM 渠道下载到本地临时目录的媒体附件。
type IncomingAttachment struct {
	Kind      string
	LocalPath string
	FileName  string
}

// InboxPayload IM 入站消息转换后的投递载荷（用于写入任务、气泡内联胶囊与投递给 Agent）。
type InboxPayload struct {
	Attachments     protocol.MessageAttachments
	Segments        []protocol.MessageSegment
	DisplayPrompt   string
	EffectivePrompt string
}

// IncomingMessage 归一化后的 IM 入站消息（屏蔽各平台事件结构差异）。
type IncomingMessage struct {
	ChannelID   string
	ChannelKind string
	MessageID   string
	ChatID      string
	ChatType    string
	SenderID    string
	SenderName  *string
	// Text 去除 @Bot 占位符后的纯文本内容。
	Text        string
	Attachments []IncomingAttachment
	ReceivedAt  time.Time
}

// MessageSource 转换为持久化在 DispatchTask 上的来源标记。
func (m IncomingMessage) MessageSource(showInDesktopTranscript bool) protocol.IMMessageSource {
	return protocol.IMMessageSource{
		ChannelID:               m.ChannelID,
		ChannelKind:             m.ChannelKind,
		ChatID:                  m.ChatID,
		MessageID:               m.MessageID,
		ChatType:                m.ChatType,
		SenderName:              m.SenderName,
		ShowInDesktopTranscript: showInDesktopTranscript,
	}
}

// BuildInboxPayload 组装消息附件、气泡内联附件胶囊与投递提示词。
func (m IncomingMessage) BuildInboxPayload() InboxPayload {
	attachments := protocol.MessageAttachments{
		Items:          []protocol.AttachmentItem{},
		QuotedMessages: []protocol.QuotedMessage{},
	}
	var segments []protocol.MessageSegment

	for _, att := range m.Attachments {
		fileName := strings.TrimSpace(att.FileName)
		if fileName == "" {
			fileName = filepath.Base(att.LocalPath)
		}
		resolvedKind := resolveAttachmentKind(att.Kind, fileName, att.LocalPath)
		itemID := "att-" + shortHexID()
		item := protocol.AttachmentItem{
			ID:          itemID,
			Kind:        resolvedKind,
			DisplayName: fileName,
			PathOrURL:   att.LocalPath,
			IsTemporary: true,
		}
		attachments.Items = append(attachments.Items, item)
		if len(segments) > 0 {
			space := " "
			segments = append(segments, protocol.MessageSegment{
				Type: protocol.SegmentTypeText,
				Text: &space,
			})
		}
		tok := inlineTokenFromAttachment(item)
		segments = append(segments, protocol.MessageSegment{
			Type:  protocol.SegmentTypeToken,
			Token: &tok,
		})
	}

	displayPrompt := strings.TrimSpace(m.Text)
	if displayPrompt != "" {
		txt := displayPrompt
		if len(segments) > 0 {
			txt = " " + displayPrompt
		}
		segments = append(segments, protocol.MessageSegment{
			Type: protocol.SegmentTypeText,
			Text: &txt,
		})
	}

	effectivePrompt := displayPrompt
	if effectivePrompt == "" {
		effectivePrompt = attachmentOnlyFallbackPrompt
	}

	return InboxPayload{
		Attachments:     attachments,
		Segments:        segments,
		DisplayPrompt:   displayPrompt,
		EffectivePrompt: effectivePrompt,
	}
}

// ReplyTarget 出站回复目标（回传给对应会话或引用原消息回复）。
type ReplyTarget struct {
	ChatID           string
	ReplyToMessageID string
	ChatType         string
}

// ReplyTargetFromSource 从任务的 IMMessageSource 构造回复目标。
func ReplyTargetFromSource(src protocol.IMMessageSource) ReplyTarget {
	return ReplyTarget{
		ChatID:           src.ChatID,
		ReplyToMessageID: src.MessageID,
		ChatType:         src.ChatType,
	}
}

// OutgoingMessage 归一化后的 IM 出站消息。
type OutgoingMessage struct {
	Markdown string
}

// CardActionEvent 归一化后的 IM 交互卡片回调事件（如飞书 card.action.trigger）。
type CardActionEvent struct {
	ChannelID      string
	ChannelKind    string
	SurfaceID      string
	BotID          string
	ActionName     string
	Mode           string
	Context        map[string]protocol.A2UIValue
	FormData       map[string]protocol.A2UIValue
	MessageID      string
	ChatID         string
	OperatorOpenID string
}

// CardActionResponse IM 卡片回调的即时响应（用于在飞书 3 秒 ACK 内返回 toast 与可选原地更新卡片）。
type CardActionResponse struct {
	ToastType      string
	ToastContent   string
	UpdatedSurface *protocol.BotSurface
}

// DriverEvent 驱动向管理器上报的运行态或消息事件。
type DriverEvent struct {
	Kind    DriverEventKind
	State   protocol.IMConnectionState
	Message *IncomingMessage
}

// Driver 单个 IM 平台接入驱动接口（每个 Bot 的每个已启用渠道对应一个驱动实例）。
type Driver interface {
	Kind() string
	Start(
		ctx context.Context,
		onEvent func(DriverEvent),
		onCardAction func(context.Context, CardActionEvent) *CardActionResponse,
	) error
	Stop(ctx context.Context) error
	SendReply(ctx context.Context, message OutgoingMessage, target ReplyTarget) error
	SendCard(ctx context.Context, surface protocol.BotSurface, target ReplyTarget) (string, error)
	UpdateCard(ctx context.Context, messageID string, surface protocol.BotSurface) error
	// FinishReply 回复结束但不单独发文字时（结论并进卡片），收尾「处理中」提示。
	FinishReply(ctx context.Context, target ReplyTarget)
}

func resolveAttachmentKind(kind, fileName, localPath string) string {
	switch kind {
	case AttachmentKindImage, AttachmentKindVideo, AttachmentKindAudio:
		return kind
	default:
		if byName := classifyMediaByPath(fileName); byName != AttachmentKindFile {
			return byName
		}
		return classifyMediaByPath(localPath)
	}
}

func classifyMediaByPath(path string) string {
	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
	switch ext {
	case "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp", "svg", "ico":
		return AttachmentKindImage
	case "mp4", "mov", "m4v", "webm", "mkv", "avi", "mpeg", "mpg":
		return AttachmentKindVideo
	case "mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff", "aif", "opus":
		return AttachmentKindAudio
	default:
		return AttachmentKindFile
	}
}

func mediaSymbolForKind(kind, path string) string {
	switch kind {
	case AttachmentKindImage:
		return "photo"
	case AttachmentKindVideo:
		return "film"
	case AttachmentKindAudio:
		return "waveform"
	case "url":
		return "link"
	default:
		ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
		switch ext {
		case "pdf":
			return "doc.richtext"
		case "zip", "tar", "gz", "tgz", "rar", "7z", "dmg":
			return "doc.zipper"
		case "md", "txt", "json", "yaml", "yml", "swift", "ts", "js", "py", "rs", "go", "html", "css":
			return "doc.text"
		default:
			return "doc"
		}
	}
}

func inlineTokenFromAttachment(item protocol.AttachmentItem) protocol.InlineToken {
	detail := item.PathOrURL
	openPath := item.PathOrURL
	attKey := item.ID
	return protocol.InlineToken{
		ID:            "tok-" + shortHexID(),
		Kind:          item.Kind,
		Title:         item.DisplayName,
		Symbol:        mediaSymbolForKind(item.Kind, item.PathOrURL),
		Detail:        &detail,
		OpenPathOrURL: &openPath,
		AttachmentKey: &attKey,
	}
}

func shortHexID() string {
	var buf [4]byte
	_, _ = rand.Read(buf[:])
	return hex.EncodeToString(buf[:])
}
