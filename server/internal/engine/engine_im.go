package engine

import (
	"context"
	"fmt"
	"reflect"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/im"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// IM 渠道管理与回传常量。
const (
	// imShutdownTimeout 停机时断开全部 IM 渠道长连接的超时上限。
	imShutdownTimeout = 2 * time.Second
	// imChannelDisplayFeishu 飞书渠道面向用户的中文展示名称。
	imChannelDisplayFeishu = "飞书"
)

func (e *Engine) startIMChannels(initialBots []protocol.Bot) {
	if e.imManager == nil {
		return
	}
	e.imManager.ConfigureHandlers(im.Handlers{
		OnStateChange:     e.handleIMStateChange,
		OnIncomingMessage: e.handleIncomingIMMessage,
		OnCardAction:      e.handleIncomingIMCardAction,
	})
	e.syncIMChannels(initialBots)
}

func (e *Engine) syncIMChannels(bots []protocol.Bot) {
	if e.imManager == nil {
		return
	}
	e.imSyncMu.Lock()
	defer e.imSyncMu.Unlock()
	if e.ctx.Err() != nil {
		return
	}
	e.imManager.Sync(e.ctx, bots)
}

func (e *Engine) syncCurrentIMChannels() {
	if e.imManager == nil {
		return
	}
	var botsSnapshot []protocol.Bot
	if !e.doSync(func() {
		botsSnapshot = append([]protocol.Bot(nil), e.bots...)
	}) {
		return
	}
	e.syncIMChannels(botsSnapshot)
}

func (e *Engine) stopIMChannels() {
	if e.imManager == nil {
		return
	}
	e.imSyncMu.Lock()
	defer e.imSyncMu.Unlock()
	stopCtx, cancel := context.WithTimeout(context.Background(), imShutdownTimeout)
	defer cancel()
	e.imManager.StopAll(stopCtx)
}

// updateIMChannel 新增或更新指定 Bot 的单个 IM 渠道配置，并立即同步连接运行态。
func (e *Engine) updateIMChannel(config protocol.IMChannelConfig, bot protocol.Bot) {
	updated := bot
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			updated = latest
		}
	})
	channels := append([]protocol.IMChannelConfig(nil), updated.IMChannels...)
	replaced := false
	for i := range channels {
		if channels[i].ID == config.ID {
			channels[i] = config
			replaced = true
			break
		}
	}
	if !replaced {
		channels = append(channels, config)
	}
	updated.IMChannels = channels
	e.updateBot(updated)
}

// removeIMChannel 删除指定 Bot 的单个 IM 渠道配置并断开其连接。
func (e *Engine) removeIMChannel(channelID string, bot protocol.Bot) {
	updated := bot
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			updated = latest
		}
	})
	kept := make([]protocol.IMChannelConfig, 0, len(updated.IMChannels))
	for _, ch := range updated.IMChannels {
		if ch.ID != channelID {
			kept = append(kept, ch)
		}
	}
	updated.IMChannels = kept
	e.updateBot(updated)
}

// testIMConnection 测试单条 IM 渠道配置的凭据与连通性。
func (e *Engine) testIMConnection(ctx context.Context, config protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	if e.imManager == nil {
		return protocol.IMTestResult{}, im.ErrUnsupportedChannel
	}
	return e.imManager.TestConnection(ctx, config)
}

func (e *Engine) handleIMStateChange(_ im.ChannelKey, _ protocol.IMConnectionState) {
	if e.imManager == nil {
		return
	}
	entries := e.imManager.StatusEntries()
	e.doSync(func() {
		if !reflect.DeepEqual(e.imStatuses, entries) {
			e.imStatuses = entries
			e.broadcastLocked(protocol.EventIMStatuses, protocol.IMStatusesEventData{IMStatuses: e.imStatuses})
		}
	})
}

func (e *Engine) handleIncomingIMMessage(botID string, message im.IncomingMessage) {
	var targetBot protocol.Bot
	var found bool
	if !e.doSync(func() {
		targetBot, found = e.findBotLocked(botID)
	}) || !found {
		return
	}

	showInDesktop := true
	for _, ch := range targetBot.IMChannels {
		if ch.ID == message.ChannelID {
			showInDesktop = ch.Policy.ShowInDesktopTranscript
			break
		}
	}
	payload := message.BuildInboxPayload()
	source := message.MessageSource(showInDesktop)

	if err := e.dispatchUserMessageWithIMSource(
		targetBot,
		payload.EffectivePrompt,
		payload.DisplayPrompt,
		payload.Segments,
		&payload.Attachments,
		false,
		&source,
	); err != nil {
		name := imChannelDisplayName(message.ChannelKind)
		e.doAsync(func() {
			e.toastLocked(fmt.Sprintf("%s消息投递失败：%v", name, err), targetBot.ID)
		})
	}
}

// forwardReplyToIMIfNeededLocked 在任务完成时将最终回复回传到触发该任务的 IM 会话。
func (e *Engine) forwardReplyToIMIfNeededLocked(task protocol.DispatchTask) {
	if e.imManager == nil || task.IMSource == nil || task.Reply == nil {
		return
	}
	replyText := task.Reply.Text
	if strings.TrimSpace(replyText) == "" {
		return
	}
	source := *task.IMSource

	// 若回复引用了发往同一 IM 会话的卡片，则把结论并入卡片原地更新，避免重复发一条文字消息
	if card, ok := findIMReplyCard(task, e.store.LoadSurfaces()); ok {
		txt := replyText
		if merged, updatedOK := e.mutateSurface(card.ID, func(sf *protocol.BotSurface) {
			sf.IMReplyText = &txt
		}); updatedOK {
			if merged.IMMessageID != nil && *merged.IMMessageID != "" && merged.IMSource != nil {
				e.patchSurfaceToIMAsync(merged, *merged.IMSource, *merged.IMMessageID)
			}
			e.reloadSurfacesLocked(true)
			e.bgWG.Add(1)
			go func(botID string, src protocol.IMMessageSource) {
				defer e.bgWG.Done()
				e.imManager.FinishReply(e.ctx, botID, src)
			}(task.BotID, source)
			return
		}
	}

	e.bgWG.Add(1)
	go func(botID string, src protocol.IMMessageSource, md string) {
		defer e.bgWG.Done()
		if err := e.imManager.SendReply(e.ctx, botID, src, md); err != nil {
			name := imChannelDisplayName(src.ChannelKind)
			e.doAsync(func() {
				e.toastLocked(fmt.Sprintf("回传%s回复失败：%v", name, err), botID)
			})
		}
	}(task.BotID, source, replyText)
}

// forwardFailureToIMIfNeededLocked 在任务失败时向原 IM 会话发送简短失败提示，避免对端无限等待。
func (e *Engine) forwardFailureToIMIfNeededLocked(task protocol.DispatchTask, reason string) {
	if e.imManager == nil || task.IMSource == nil {
		return
	}
	source := *task.IMSource
	notice := "处理失败：" + reason
	e.bgWG.Add(1)
	go func(botID string, src protocol.IMMessageSource, msg string) {
		defer e.bgWG.Done()
		_ = e.imManager.SendReply(e.ctx, botID, src, msg)
	}(task.BotID, source, notice)
}

func imChannelDisplayName(kind string) string {
	switch kind {
	case im.ChannelKindFeishu:
		return imChannelDisplayFeishu
	default:
		if strings.TrimSpace(kind) != "" {
			return kind
		}
		return "IM"
	}
}
