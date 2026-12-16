package im

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"sync"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// DriverFactory 驱动工厂：将渠道配置实例化为对应的平台驱动，并支持凭据连通性测试。
type DriverFactory interface {
	MakeDriver(botID string, cfg protocol.IMChannelConfig) (Driver, error)
	TestConnection(ctx context.Context, cfg protocol.IMChannelConfig) (protocol.IMTestResult, error)
}

// DefaultDriverFactory 默认驱动工厂（当前内置飞书，后续扩展其他平台在此注册分支）。
type DefaultDriverFactory struct {
	// FeishuOptions 透传给新建飞书 API 客户端的可选项（例如自定义 HTTP 客户端或测试用 BaseURL）。
	FeishuOptions []FeishuAPIOption
}

// MakeDriver 根据渠道配置创建平台驱动。
func (f DefaultDriverFactory) MakeDriver(_ string, cfg protocol.IMChannelConfig) (Driver, error) {
	switch cfg.Kind {
	case ChannelKindFeishu:
		if !IsFeishuConfigured(cfg.Feishu) {
			return nil, fmt.Errorf("%w：请填写 App ID 和 App Secret", ErrInvalidConfiguration)
		}
		return NewFeishuChannelDriver(cfg.ID, *cfg.Feishu, cfg.Policy, f.FeishuOptions...), nil
	default:
		return nil, fmt.Errorf("%w：%s", ErrUnsupportedChannel, cfg.Kind)
	}
}

// TestConnection 测试单条 IM 渠道凭据连通性（不影响正在运行的长连接）。
func (f DefaultDriverFactory) TestConnection(ctx context.Context, cfg protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	switch cfg.Kind {
	case ChannelKindFeishu:
		if !IsFeishuConfigured(cfg.Feishu) {
			return protocol.IMTestResult{}, fmt.Errorf("%w：请填写 App ID 和 App Secret", ErrInvalidConfiguration)
		}
		api := NewFeishuAPIClient(*cfg.Feishu, f.FeishuOptions...)
		info, err := api.FetchBotInfo(ctx)
		if err != nil {
			return protocol.IMTestResult{}, err
		}
		display := strings.TrimSpace(info.AppName)
		if display == "" {
			display = strings.TrimSpace(cfg.Feishu.AppID)
		}
		return protocol.IMTestResult{
			BotDisplayName: &display,
			Detail:         "连接成功：" + display,
		}, nil
	default:
		return protocol.IMTestResult{}, fmt.Errorf("%w：%s", ErrUnsupportedChannel, cfg.Kind)
	}
}

// Handlers IM 渠道管理器对外上报状态、入站消息与卡片回调的回调函数集合。
type Handlers struct {
	OnStateChange     func(key ChannelKey, state protocol.IMConnectionState)
	OnIncomingMessage func(botID string, message IncomingMessage)
	OnCardAction      func(ctx context.Context, botID string, action CardActionEvent) *CardActionResponse
}

type activeChannel struct {
	gen    uint64
	config protocol.IMChannelConfig
	driver Driver
}

// Manager IM 渠道统一管理器：按 (botId, channelId) 启停渠道、去重入站消息、路由出站回复与卡片。
type Manager struct {
	mu           sync.Mutex
	factory      DriverFactory
	active       map[ChannelKey]*activeChannel
	states       map[ChannelKey]protocol.IMConnectionState
	deduplicator *Deduplicator
	handlers     Handlers
	nextGen      uint64
}

// NewManager 构造 IM 渠道管理器（factory 为 nil 时使用 DefaultDriverFactory）。
func NewManager(factory DriverFactory) *Manager {
	if factory == nil {
		factory = DefaultDriverFactory{}
	}
	return &Manager{
		factory:      factory,
		active:       make(map[ChannelKey]*activeChannel),
		states:       make(map[ChannelKey]protocol.IMConnectionState),
		deduplicator: NewDeduplicator(DefaultDedupCapacity),
	}
}

// ConfigureHandlers 注册状态变更、入站消息与卡片交互回调。
func (m *Manager) ConfigureHandlers(handlers Handlers) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.handlers = handlers
}

// Sync 按当前所有 Bot 的配置全量对齐渠道运行态：新增/变更重启、禁用/删除停止、无变化保持不断线。
func (m *Manager) Sync(ctx context.Context, bots []protocol.Bot) {
	desired := make(map[ChannelKey]protocol.IMChannelConfig)
	for _, bot := range bots {
		for _, ch := range bot.IMChannels {
			if IsChannelReadyToConnect(ch) {
				desired[ChannelKey{BotID: bot.ID, ChannelID: ch.ID}] = ch
			}
		}
	}

	// 1. 找出需要停掉的旧渠道（已删除、已禁用或配置发生变更）。
	type stopItem struct {
		key        ChannelKey
		driver     Driver
		setOffline bool
	}
	var toStop []stopItem

	m.mu.Lock()
	for key, existing := range m.active {
		want, exists := desired[key]
		if !exists || !channelConfigEqual(want, existing.config) {
			delete(m.active, key)
			toStop = append(toStop, stopItem{
				key:        key,
				driver:     existing.driver,
				setOffline: !exists,
			})
		}
	}
	m.mu.Unlock()

	for _, item := range toStop {
		_ = item.driver.Stop(ctx)
		if item.setOffline {
			m.updateState(item.key, StateDisconnected())
		}
	}

	// 2. 启动新增或配置变更后的渠道。
	for key, cfg := range desired {
		m.mu.Lock()
		_, alreadyRunning := m.active[key]
		m.mu.Unlock()
		if alreadyRunning {
			continue
		}

		driver, err := m.factory.MakeDriver(key.BotID, cfg)
		if err != nil {
			m.updateState(key, StateFailed(err.Error()))
			continue
		}

		m.mu.Lock()
		m.nextGen++
		gen := m.nextGen
		m.active[key] = &activeChannel{
			gen:    gen,
			config: cloneChannelConfig(cfg),
			driver: driver,
		}
		m.mu.Unlock()

		m.updateState(key, StateConnecting())

		startErr := driver.Start(
			ctx,
			func(event DriverEvent) {
				m.handleDriverEvent(key, gen, event)
			},
			func(cbCtx context.Context, action CardActionEvent) *CardActionResponse {
				return m.handleCardAction(cbCtx, key, gen, action)
			},
		)
		if startErr != nil {
			m.mu.Lock()
			if cur := m.active[key]; cur != nil && cur.gen == gen {
				delete(m.active, key)
			}
			m.mu.Unlock()
			m.updateState(key, StateFailed(startErr.Error()))
		}
	}
}

// TestConnection 测试单条 IM 配置的凭据与连通性。
func (m *Manager) TestConnection(ctx context.Context, cfg protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	return m.factory.TestConnection(ctx, cfg)
}

// SendReply 将 Bot 回复回传到触发该任务的 IM 会话。
func (m *Manager) SendReply(ctx context.Context, botID string, source protocol.IMMessageSource, markdown string) error {
	driver, ok := m.getDriver(ChannelKey{BotID: botID, ChannelID: source.ChannelID})
	if !ok {
		return ErrDriverNotConnected
	}
	return driver.SendReply(ctx, OutgoingMessage{Markdown: markdown}, ReplyTargetFromSource(source))
}

// FinishReply 回复已并进卡片、不再单独发文字时，收尾该会话的「处理中」提示。
func (m *Manager) FinishReply(ctx context.Context, botID string, source protocol.IMMessageSource) {
	if driver, ok := m.getDriver(ChannelKey{BotID: botID, ChannelID: source.ChannelID}); ok {
		driver.FinishReply(ctx, ReplyTargetFromSource(source))
	}
}

// SendCard 将 A2UI 卡片发送到对应 IM 会话，返回平台卡片消息 ID。
func (m *Manager) SendCard(ctx context.Context, botID string, source protocol.IMMessageSource, surface protocol.BotSurface) (string, error) {
	driver, ok := m.getDriver(ChannelKey{BotID: botID, ChannelID: source.ChannelID})
	if !ok {
		return "", ErrDriverNotConnected
	}
	return driver.SendCard(ctx, surface, ReplyTargetFromSource(source))
}

// UpdateCard 原地更新已发送的 IM 交互卡片。
func (m *Manager) UpdateCard(ctx context.Context, botID, channelID, messageID string, surface protocol.BotSurface) error {
	driver, ok := m.getDriver(ChannelKey{BotID: botID, ChannelID: channelID})
	if !ok {
		return ErrDriverNotConnected
	}
	return driver.UpdateCard(ctx, messageID, surface)
}

// AllStates 返回所有渠道当前连接状态快照副本。
func (m *Manager) AllStates() map[ChannelKey]protocol.IMConnectionState {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[ChannelKey]protocol.IMConnectionState, len(m.states))
	for k, v := range m.states {
		out[k] = v
	}
	return out
}

// StatusEntries 返回按 (botId, channelId) 排序的线协议 IM 渠道状态列表。
func (m *Manager) StatusEntries() []protocol.IMChannelStatusEntry {
	m.mu.Lock()
	defer m.mu.Unlock()
	entries := make([]protocol.IMChannelStatusEntry, 0, len(m.states))
	for k, v := range m.states {
		entries = append(entries, protocol.IMChannelStatusEntry{
			BotID:     k.BotID,
			ChannelID: k.ChannelID,
			Status:    v,
		})
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].BotID != entries[j].BotID {
			return entries[i].BotID < entries[j].BotID
		}
		return entries[i].ChannelID < entries[j].ChannelID
	})
	return entries
}

// State 查询单个渠道当前连接状态（未记录时返回 disconnected）。
func (m *Manager) State(key ChannelKey) protocol.IMConnectionState {
	m.mu.Lock()
	defer m.mu.Unlock()
	if st, ok := m.states[key]; ok {
		return st
	}
	return StateDisconnected()
}

// StopAll 停止全部运行中的 IM 渠道连接。
func (m *Manager) StopAll(ctx context.Context) {
	m.mu.Lock()
	snapshot := make(map[ChannelKey]Driver, len(m.active))
	for k, v := range m.active {
		snapshot[k] = v.driver
	}
	m.active = make(map[ChannelKey]*activeChannel)
	m.mu.Unlock()

	for key, driver := range snapshot {
		_ = driver.Stop(ctx)
		m.updateState(key, StateDisconnected())
	}
}

func (m *Manager) getDriver(key ChannelKey) (Driver, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	cur := m.active[key]
	if cur == nil {
		return nil, false
	}
	return cur.driver, true
}

func (m *Manager) isCurrentActive(key ChannelKey, gen uint64) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	cur := m.active[key]
	return cur != nil && cur.gen == gen
}

func (m *Manager) handleDriverEvent(key ChannelKey, gen uint64, event DriverEvent) {
	if !m.isCurrentActive(key, gen) {
		return
	}
	switch event.Kind {
	case DriverEventStateChanged:
		m.updateState(key, event.State)
	case DriverEventMessageReceived:
		if event.Message == nil {
			return
		}
		dedupKey := key.BotID + ":" + event.Message.ChannelID + ":" + event.Message.MessageID
		if !m.deduplicator.InsertIfNew(dedupKey) {
			return
		}
		m.mu.Lock()
		cb := m.handlers.OnIncomingMessage
		m.mu.Unlock()
		if cb != nil {
			cb(key.BotID, *event.Message)
		}
	}
}

func (m *Manager) handleCardAction(ctx context.Context, key ChannelKey, gen uint64, action CardActionEvent) *CardActionResponse {
	if !m.isCurrentActive(key, gen) {
		return nil
	}
	m.mu.Lock()
	cb := m.handlers.OnCardAction
	m.mu.Unlock()
	if cb == nil {
		return nil
	}
	return cb(ctx, key.BotID, action)
}

func (m *Manager) updateState(key ChannelKey, state protocol.IMConnectionState) {
	m.mu.Lock()
	prev, exists := m.states[key]
	if exists && ConnectionStateEqual(prev, state) {
		m.mu.Unlock()
		return
	}
	m.states[key] = state
	cb := m.handlers.OnStateChange
	m.mu.Unlock()
	if cb != nil {
		cb(key, state)
	}
}

func cloneChannelConfig(cfg protocol.IMChannelConfig) protocol.IMChannelConfig {
	cloned := cfg
	if cfg.Feishu != nil {
		f := *cfg.Feishu
		cloned.Feishu = &f
	}
	return cloned
}

func channelConfigEqual(a, b protocol.IMChannelConfig) bool {
	if a.ID != b.ID || a.Kind != b.Kind || a.Enabled != b.Enabled || a.Policy != b.Policy {
		return false
	}
	if a.Feishu == nil && b.Feishu == nil {
		return true
	}
	if a.Feishu == nil || b.Feishu == nil {
		return false
	}
	return *a.Feishu == *b.Feishu
}
