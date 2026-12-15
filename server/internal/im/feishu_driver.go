package im

import (
	"context"
	"path/filepath"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 飞书渠道驱动行为常量。
const (
	// feishuProcessingEmojiType 收到飞书消息时先贴上的「正在处理」表情类型（飞书标准枚举：正在输入）。
	feishuProcessingEmojiType = "Typing"
	// feishuMaxPendingReactionsPerChat 单会话最多缓存的未清理表情条数上限。
	feishuMaxPendingReactionsPerChat = 32
)

type pendingFeishuReaction struct {
	messageID  string
	done       chan struct{}
	reactionID string
}

// FeishuChannelDriver 飞书 IM 渠道驱动：封装长连接接收、消息解析、媒体下载、处理中表情反馈与回复/卡片发送。
type FeishuChannelDriver struct {
	channelID string
	config    protocol.FeishuChannelConfig
	policy    protocol.IMChannelPolicy
	api       *FeishuAPIClient
	wsClient  *FeishuWebSocketClient

	mu                     sync.Mutex
	cachedBotOpenID        string
	driverCtx              context.Context
	driverCancel           context.CancelFunc
	pendingReactionsByChat map[string][]*pendingFeishuReaction
}

// NewFeishuChannelDriver 构造飞书 IM 渠道驱动实例。
func NewFeishuChannelDriver(
	channelID string,
	cfg protocol.FeishuChannelConfig,
	policy protocol.IMChannelPolicy,
	apiOpts ...FeishuAPIOption,
) *FeishuChannelDriver {
	api := NewFeishuAPIClient(cfg, apiOpts...)
	return &FeishuChannelDriver{
		channelID:              channelID,
		config:                 cfg,
		policy:                 policy,
		api:                    api,
		wsClient:               NewFeishuWebSocketClient(api),
		pendingReactionsByChat: make(map[string][]*pendingFeishuReaction),
	}
}

// Kind 返回渠道类型标识 feishu。
func (d *FeishuChannelDriver) Kind() string {
	return ChannelKindFeishu
}

// Start 预取机器人 open_id 并启动飞书 WebSocket 长连接。
func (d *FeishuChannelDriver) Start(
	ctx context.Context,
	onEvent func(DriverEvent),
	onCardAction func(context.Context, CardActionEvent) *CardActionResponse,
) error {
	driverCtx, cancel := context.WithCancel(ctx)
	d.mu.Lock()
	d.driverCtx = driverCtx
	d.driverCancel = cancel
	d.mu.Unlock()

	// 由后台长连接循环拉取机器人 open_id 后异步回填，避免 Start 同步阻塞启动与配置 RPC。
	d.wsClient.SetOnBotInfo(func(info FeishuBotInfo) {
		if info.OpenID == "" {
			return
		}
		d.mu.Lock()
		d.cachedBotOpenID = info.OpenID
		d.mu.Unlock()
	})

	d.wsClient.Start(
		driverCtx,
		func(state protocol.IMConnectionState) {
			if onEvent != nil {
				onEvent(DriverEvent{Kind: DriverEventStateChanged, State: state})
			}
		},
		func(payload []byte) {
			go d.handleEventPayload(driverCtx, payload, onEvent)
		},
		func(cbCtx context.Context, payload []byte) []byte {
			return d.handleCardPayload(cbCtx, payload, onCardAction)
		},
	)
	return nil
}

// Stop 停止飞书长连接并清理待移除表情状态。
func (d *FeishuChannelDriver) Stop(_ context.Context) error {
	d.mu.Lock()
	cancel := d.driverCancel
	d.driverCancel = nil
	d.pendingReactionsByChat = make(map[string][]*pendingFeishuReaction)
	d.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	d.wsClient.Stop()
	return nil
}

// SendReply 将 Markdown 回复发送至目标飞书会话，并在返回前收尾「处理中」表情。
func (d *FeishuChannelDriver) SendReply(ctx context.Context, message OutgoingMessage, target ReplyTarget) error {
	defer d.FinishReply(ctx, target)
	return d.api.SendMarkdownReply(ctx, message.Markdown, target)
}

// FinishReply 撤掉用户消息上「处理中」的表情（回复结论并进卡片、不单独发文字时也要调用）。
func (d *FeishuChannelDriver) FinishReply(ctx context.Context, target ReplyTarget) {
	pending := d.takePendingReactions(target.ChatID, target.ReplyToMessageID)
	if len(pending) == 0 {
		return
	}
	go func() {
		for _, item := range pending {
			select {
			case <-item.done:
				if item.reactionID != "" {
					_ = d.api.DeleteReaction(ctx, item.messageID, item.reactionID)
				}
			case <-ctx.Done():
				return
			}
		}
	}()
}

// SendCard 解析卡片内本地图片并发送飞书 Card 2.0，返回生成的 message_id。
func (d *FeishuChannelDriver) SendCard(ctx context.Context, surface protocol.BotSurface, target ReplyTarget) (string, error) {
	imageKeys := ResolveSurfaceImageKeys(ctx, surface, func(uploadCtx context.Context, localPath string) (string, error) {
		return d.api.UploadImage(uploadCtx, localPath)
	})
	cardJSON, err := TranslateA2UIToJSON(surface, imageKeys)
	if err != nil {
		return "", err
	}
	return d.api.SendInteractiveCard(ctx, cardJSON, target)
}

// UpdateCard 解析卡片内本地图片并原地更新已发送的飞书交互卡片。
func (d *FeishuChannelDriver) UpdateCard(ctx context.Context, messageID string, surface protocol.BotSurface) error {
	imageKeys := ResolveSurfaceImageKeys(ctx, surface, func(uploadCtx context.Context, localPath string) (string, error) {
		return d.api.UploadImage(uploadCtx, localPath)
	})
	cardJSON, err := TranslateA2UIToJSON(surface, imageKeys)
	if err != nil {
		return err
	}
	return d.api.UpdateInteractiveCard(ctx, messageID, cardJSON)
}

func (d *FeishuChannelDriver) handleCardPayload(
	ctx context.Context,
	payload []byte,
	onCardAction func(context.Context, CardActionEvent) *CardActionResponse,
) []byte {
	event, ok := ParseFeishuCardAction(payload, d.channelID)
	if !ok || onCardAction == nil {
		return nil
	}
	resp := onCardAction(ctx, *event)
	if resp == nil {
		return nil
	}
	encoded, err := EncodeFeishuCardActionResponse(*resp)
	if err != nil {
		return nil
	}
	return encoded
}

func (d *FeishuChannelDriver) handleEventPayload(
	ctx context.Context,
	payload []byte,
	onEvent func(DriverEvent),
) {
	d.mu.Lock()
	botOpenID := d.cachedBotOpenID
	d.mu.Unlock()

	if botOpenID == "" {
		if info, err := d.api.FetchBotInfo(ctx); err == nil && info.OpenID != "" {
			botOpenID = info.OpenID
			d.mu.Lock()
			d.cachedBotOpenID = botOpenID
			d.mu.Unlock()
		}
	}

	parsed, ok := ParseFeishuMessageEvent(payload, botOpenID, d.policy)
	if !ok {
		return
	}

	var attachments []IncomingAttachment
	if d.policy.ReceiveImages {
		for _, imgKey := range parsed.ImageKeys {
			if localPath, err := d.api.DownloadImage(ctx, parsed.MessageID, imgKey); err == nil {
				attachments = append(attachments, IncomingAttachment{
					Kind:      AttachmentKindImage,
					LocalPath: localPath,
					FileName:  filepath.Base(localPath),
				})
			}
		}
	}
	for _, f := range parsed.Files {
		if localPath, err := d.api.DownloadFile(ctx, parsed.MessageID, f.FileKey, f.FileName); err == nil {
			attachments = append(attachments, IncomingAttachment{
				Kind:      f.Kind,
				LocalPath: localPath,
				FileName:  f.FileName,
			})
		}
	}

	// 若纯附件消息且全部下载失败且无正文，跳过投递避免空消息。
	if parsed.Text == "" && len(attachments) == 0 {
		return
	}

	// 异步给原消息贴上「输入中」表情，不阻塞任务入队。
	d.addProcessingReaction(ctx, parsed.ChatID, parsed.MessageID)

	incoming := IncomingMessage{
		ChannelID:   d.channelID,
		ChannelKind: ChannelKindFeishu,
		MessageID:   parsed.MessageID,
		ChatID:      parsed.ChatID,
		ChatType:    parsed.ChatType,
		SenderID:    parsed.SenderID,
		Text:        parsed.Text,
		Attachments: attachments,
		ReceivedAt:  time.Now(),
	}
	if onEvent != nil {
		onEvent(DriverEvent{
			Kind:    DriverEventMessageReceived,
			Message: &incoming,
		})
	}
}

func (d *FeishuChannelDriver) addProcessingReaction(ctx context.Context, chatID, messageID string) {
	entry := &pendingFeishuReaction{
		messageID: messageID,
		done:      make(chan struct{}),
	}

	d.mu.Lock()
	list := append(d.pendingReactionsByChat[chatID], entry)
	if len(list) > feishuMaxPendingReactionsPerChat {
		list = list[len(list)-feishuMaxPendingReactionsPerChat:]
	}
	d.pendingReactionsByChat[chatID] = list
	d.mu.Unlock()

	go func() {
		defer close(entry.done)
		if reactionID, err := d.api.AddReaction(ctx, messageID, feishuProcessingEmojiType); err == nil {
			entry.reactionID = reactionID
		}
	}()
}

func (d *FeishuChannelDriver) takePendingReactions(chatID, replyToMessageID string) []*pendingFeishuReaction {
	d.mu.Lock()
	defer d.mu.Unlock()

	taken := d.pendingReactionsByChat[chatID]
	delete(d.pendingReactionsByChat, chatID)

	if replyToMessageID == "" {
		return taken
	}
	for _, item := range taken {
		if item.messageID == replyToMessageID {
			return taken
		}
	}
	// 兜底：若历史记录按其他 chatId 键入，也一并找出移除。
	for key, list := range d.pendingReactionsByChat {
		var remaining []*pendingFeishuReaction
		for _, item := range list {
			if item.messageID == replyToMessageID {
				taken = append(taken, item)
			} else {
				remaining = append(remaining, item)
			}
		}
		if len(remaining) == 0 {
			delete(d.pendingReactionsByChat, key)
		} else {
			d.pendingReactionsByChat[key] = remaining
		}
	}
	return taken
}
