package engine

import (
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// M2 请求参数结构体定义（字段名与 Swift EngineProtocol+Codable 100% 一致）。

type updateServerSettingsParams struct {
	Settings protocol.ServerSettings `json:"settings"`
}

type botOnlyParams struct {
	Bot protocol.Bot `json:"bot"`
}

type deleteBotParams struct {
	Bot       protocol.Bot `json:"bot"`
	PurgeData bool         `json:"purgeData,omitempty"`
}

type switchBotAgentParams struct {
	Bot   protocol.Bot           `json:"bot"`
	Agent protocol.ExternalAgent `json:"agent"`
}

type agentOnlyParams struct {
	Agent protocol.ExternalAgent `json:"agent"`
}

type nameOnlyParams struct {
	Name string `json:"name"`
}

type openInRexParams struct {
	Bot          protocol.Bot `json:"bot"`
	ThreadID     *string      `json:"threadId,omitempty"`
	SubagentName *string      `json:"subagentName,omitempty"`
}

type answerBlockedParams struct {
	ThreadID string `json:"threadId"`
	Text     string `json:"text"`
}

type respondToPermissionParams struct {
	ThreadID string `json:"threadId"`
	Allow    bool   `json:"allow"`
}

type submitSurfaceActionParams struct {
	Surface    protocol.BotSurface           `json:"surface"`
	ActionName string                        `json:"actionName"`
	Context    map[string]protocol.A2UIValue `json:"context,omitempty"`
	Data       map[string]protocol.A2UIValue `json:"data,omitempty"`
}

type surfaceOnlyParams struct {
	Surface protocol.BotSurface `json:"surface"`
}

type dispatchUserMessageParams struct {
	ThreadID      string                       `json:"threadId"`
	Prompt        string                       `json:"prompt"`
	DisplayPrompt string                       `json:"displayPrompt"`
	Segments      []protocol.MessageSegment    `json:"segments,omitempty"`
	Attachments   *protocol.MessageAttachments `json:"attachments,omitempty"`
	SendNow       *bool                        `json:"sendNow,omitempty"`
}

type taskOnlyParams struct {
	Task protocol.DispatchTask `json:"task"`
}

type threadIDOnlyParams struct {
	ThreadID string `json:"threadId"`
}

type createThreadParams struct {
	BotID     string  `json:"botId"`
	Title     string  `json:"title,omitempty"`
	TargetDir *string `json:"targetDir,omitempty"`
	ProjectID *string `json:"projectId,omitempty"`
}

type renameThreadParams struct {
	ThreadID string `json:"threadId"`
	Title    string `json:"title"`
}

type listClosedThreadsParams struct {
	ProjectID string `json:"projectId"`
	Cursor    string `json:"cursor,omitempty"`
	Limit     int    `json:"limit,omitempty"`
}

type scheduleOnlyParams struct {
	Schedule protocol.BotSchedule `json:"schedule"`
}

type mcpSessionParams struct {
	BotID      *string  `json:"botId,omitempty"`
	CWDs       []string `json:"cwds"`
	SessionKey *string  `json:"sessionKey,omitempty"`
}

type mcpCallParams struct {
	BotID      string  `json:"botId"`
	SessionKey *string `json:"sessionKey,omitempty"`
	Tool       string  `json:"tool"`
	Arguments  string  `json:"arguments"`
}

type hookPayloadParams struct {
	BotID      string  `json:"botId"`
	SessionKey *string `json:"sessionKey,omitempty"`
	Payload    []byte  `json:"payload"`
}

type refreshBotUsageParams struct {
	BotID string `json:"botId"`
}

// M3 请求参数结构体定义（IM / ASR / Secrets，与 Swift EngineProtocol+Codable 一致）。

type updateIMChannelParams struct {
	Config protocol.IMChannelConfig `json:"config"`
	Bot    protocol.Bot             `json:"bot"`
}

type removeIMChannelParams struct {
	ID  string       `json:"id"`
	Bot protocol.Bot `json:"bot"`
}

type testIMConnectionParams struct {
	Config protocol.IMChannelConfig `json:"config"`
}

type transcribeAudioParams struct {
	Audio []byte `json:"audio"`
}

type secretStatusParams struct {
	Name string `json:"name"`
}

type setSecretParams struct {
	Name  string  `json:"name"`
	Value *string `json:"value,omitempty"`
}

type updateClientPresenceParams struct {
	Platform              string  `json:"platform"`
	IsActive              bool    `json:"isActive"`
	FocusedConversationID *string `json:"focusedConversationId,omitempty"`
}

type testBarkPushParams struct {
	URL           *string `json:"url,omitempty"`
	EncryptionKey *string `json:"encryptionKey,omitempty"`
}

type saveArtifactCoverParams struct {
	ID      string `json:"id"`
	Version int    `json:"version"`
	Data    []byte `json:"data"`
}
