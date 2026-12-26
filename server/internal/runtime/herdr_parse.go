package runtime

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// herdr 解析与版本检测常量。
const (
	// MCPFormMessagePrefix herdr 上报 MCP 表单请求时的提示前缀。
	MCPFormMessagePrefix = "MCP input:"
	// ServerActionNone 无需重启 herdr-core。
	ServerActionNone = "none"
	// ServerActionRestart 需要平滑重启 herdr-core。
	ServerActionRestart = "restart"
	// coreLockFileName herdr-core 状态目录记录 socket 路径的锁文件名。
	coreLockFileName = "core.lock"
	// herdrStateDirName herdr-core 在 XDG 状态根目录下的子目录名。
	herdrStateDirName = "herdr-core"
	// agyFiveHourWindow agy usage 输出中的 5 小时配额窗口名。
	agyFiveHourWindow = "5h"
	// agyWeeklyWindow agy usage 输出中的 7 天配额窗口名。
	agyWeeklyWindow = "weekly"
	// minUsagePercent 配额百分比下限。
	minUsagePercent = 0
	// maxUsagePercent 配额百分比上限。
	maxUsagePercent = 100
	// maxForegroundCmdRunes 前台子命令摘要的最大字符长度。
	maxForegroundCmdRunes = 56
	// maxForegroundArgLen 前台子命令参数触发路径压缩的字符长度阈值。
	maxForegroundArgLen = 24
	// maxForegroundArgs 前台子命令摘要保留的参数个数上限。
	maxForegroundArgs = 3
)

// ignoredForegroundBinaries 过滤 Agent 主进程与空闲 Shell，仅保留有意义的前台子命令。
var ignoredForegroundBinaries = map[string]struct{}{
	"claude": {}, "codex": {}, "agy": {}, "antigravity": {}, "antigravity-cli": {}, "pi": {},
	"node": {}, "bun": {}, "deno": {},
	"sh": {}, "bash": {}, "zsh": {}, "fish": {}, "nu": {}, "env": {}, "login": {},
}

// HerdrEvent 表示 `hc events --json` 流中解析出的单条事件。
type HerdrEvent struct {
	// Type 事件类型（如 "title"、"status" 等）。
	Type string
	// Terminal 关联的终端名或地址（无法识别时为空）。
	Terminal string
	// Title 仅当 Type == "title" 时有效，为空表示清空标题。
	Title string
	// Raw 原始事件 JSON 行。
	Raw string
}

// ParseEventLine 解析 `hc events --json` 的单行 JSON 输出。
func ParseEventLine(line string) HerdrEvent {
	ev := HerdrEvent{Raw: line}
	var obj map[string]any
	if err := json.Unmarshal([]byte(line), &obj); err != nil || obj == nil {
		return ev
	}
	payload := obj
	if params, ok := obj["params"].(map[string]any); ok {
		payload = params
	}
	ev.Terminal = extractEventTerminalName(payload)
	ev.Type, _ = payload["type"].(string)
	if ev.Type == "title" {
		if data, ok := payload["data"].(map[string]any); ok {
			if rawTitle, ok := data["title"].(string); ok {
				ev.Title = strings.TrimSpace(rawTitle)
			}
		}
	}
	return ev
}

func extractEventTerminalName(obj map[string]any) string {
	for _, key := range []string{"name", "terminal"} {
		val, ok := obj[key]
		if !ok {
			continue
		}
		if s, ok := val.(string); ok {
			return s
		}
		if nested, ok := val.(map[string]any); ok {
			if s, ok := nested["name"].(string); ok {
				return s
			}
		}
	}
	return ""
}

// ParseTerminalRecord 解析 `hc get <name> --json` 返回的终端运行态。
func ParseTerminalRecord(data []byte) protocol.BotRuntimeStatus {
	var record map[string]any
	if err := json.Unmarshal(data, &record); err != nil || record == nil {
		return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
	}
	return parseTerminalStatus(record)
}

func parseTerminalStatus(record map[string]any) protocol.BotRuntimeStatus {
	status := parseTerminalState(record)
	if addr, ok := record["address"].(string); ok && addr != "" {
		status.Address = &addr
	}
	if labels, ok := record["labels"].(map[string]any); ok {
		if bid, ok := labels[BuildLabelKey].(string); ok && bid != "" {
			status.BuildID = &bid
		}
	}
	return status
}

func parseTerminalState(record map[string]any) protocol.BotRuntimeStatus {
	turn := parseIntPtr(record["turn"])
	var title *string
	if rawTitle, ok := record["title"].(string); ok {
		if trimmed := strings.TrimSpace(rawTitle); trimmed != "" {
			title = &trimmed
		}
	}
	statusSince := parseEpochMillis(record["status_ms"])
	createdAt := parseEpochMillis(record["created_ms"])
	exitCode := parseInt32Ptr(record["exit_code"])
	var exitReason *string
	if r, ok := record["reason"].(string); ok && r != "" {
		exitReason = &r
	}

	if stateStr, _ := record["state"].(string); stateStr != "live" {
		return protocol.BotRuntimeStatus{
			State:       protocol.BotStateOffline,
			Turn:        turn,
			Title:       title,
			StatusSince: statusSince,
			CreatedAt:   createdAt,
			ExitCode:    exitCode,
			ExitReason:  exitReason,
		}
	}

	statusObj, _ := record["status"].(map[string]any)
	var word string
	var hasWord bool
	if statusObj != nil {
		if s, ok := statusObj["state"].(string); ok {
			word = s
			hasWord = true
		}
	} else if s, ok := record["status"].(string); ok {
		word = s
		hasWord = true
	}

	var message *string
	if statusObj != nil {
		if msg, ok := statusObj["msg"].(string); ok && msg != "" {
			message = &msg
		}
	}
	var progress *int
	if statusObj != nil {
		if p := parseIntPtr(statusObj["progress"]); p != nil && *p >= 0 && *p <= 100 {
			progress = p
		}
	}
	fgObj, _ := record["foreground"].(map[string]any)
	var fgCwd *string
	if fgObj != nil {
		if cwd, ok := fgObj["cwd"].(string); ok && cwd != "" {
			fgCwd = &cwd
		}
	}
	fgCmd := SummarizeForegroundCommand(fgObj)

	if !hasWord {
		return protocol.BotRuntimeStatus{
			State:             protocol.BotStateRunning,
			Turn:              turn,
			Title:             title,
			StatusSince:       statusSince,
			CreatedAt:         createdAt,
			ForegroundCommand: fgCmd,
			ForegroundCwd:     fgCwd,
		}
	}

	switch strings.ToLower(word) {
	case "working":
		return protocol.BotRuntimeStatus{
			State:             protocol.BotStateWorking,
			Message:           message,
			Turn:              turn,
			Title:             title,
			StatusSince:       statusSince,
			CreatedAt:         createdAt,
			Progress:          progress,
			ForegroundCommand: fgCmd,
			ForegroundCwd:     fgCwd,
		}
	case "blocked":
		kind := "unknown"
		if statusObj != nil {
			if k, ok := statusObj["kind"].(string); ok {
				switch k {
				case "question", "permission", "auth", "unknown":
					kind = k
				}
			}
		}
		if kind == "question" && message != nil && strings.HasPrefix(*message, MCPFormMessagePrefix) {
			kind = "unknown"
		}
		return protocol.BotRuntimeStatus{
			State:             protocol.BotStateBlocked,
			Blocked:           &protocol.BotBlockedPrompt{Kind: kind, Message: message},
			Message:           message,
			Turn:              turn,
			Title:             title,
			StatusSince:       statusSince,
			CreatedAt:         createdAt,
			Progress:          progress,
			ForegroundCommand: fgCmd,
			ForegroundCwd:     fgCwd,
		}
	default:
		var errMsg *string
		if strings.ToLower(word) == "error" {
			if message != nil {
				errMsg = message
			} else {
				fallback := "Agent 报错"
				errMsg = &fallback
			}
		}
		return protocol.BotRuntimeStatus{
			State:             protocol.BotStateIdle,
			Message:           message,
			Turn:              turn,
			Title:             title,
			StatusSince:       statusSince,
			CreatedAt:         createdAt,
			ForegroundCommand: fgCmd,
			ForegroundCwd:     fgCwd,
			ErrorMessage:      errMsg,
		}
	}
}

// SummarizeForegroundCommand 提取有意义的前台子命令摘要（过滤 Agent 主进程与空闲 Shell）。
func SummarizeForegroundCommand(foreground map[string]any) *string {
	if foreground == nil {
		return nil
	}
	if rawArgv, ok := foreground["argv"].([]any); ok && len(rawArgv) > 0 {
		argv := make([]string, 0, len(rawArgv))
		for _, item := range rawArgv {
			if s, ok := item.(string); ok {
				argv = append(argv, s)
			}
		}
		if len(argv) > 0 && argv[0] != "" {
			base := filepath.Base(argv[0])
			if _, ignored := ignoredForegroundBinaries[strings.ToLower(base)]; ignored {
				return nil
			}
			parts := []string{base}
			for i := 1; i < len(argv) && i <= maxForegroundArgs; i++ {
				arg := argv[i]
				if len(arg) > maxForegroundArgLen && strings.Contains(arg, "/") {
					arg = filepath.Base(arg)
				}
				parts = append(parts, arg)
			}
			combined := strings.Join(parts, " ")
			runes := []rune(combined)
			if len(runes) > maxForegroundCmdRunes {
				combined = string(runes[:maxForegroundCmdRunes]) + "…"
			}
			return &combined
		}
	}
	if rawName, ok := foreground["name"].(string); ok {
		trimmed := strings.TrimSpace(rawName)
		if trimmed != "" {
			if _, ignored := ignoredForegroundBinaries[strings.ToLower(trimmed)]; !ignored {
				return &trimmed
			}
		}
	}
	return nil
}

// ParseSubagentRecord 解析单条子代理终端 JSON 记录。
func ParseSubagentRecord(data []byte, fallbackParent string) *protocol.SubagentTerminalInfo {
	var record map[string]any
	if err := json.Unmarshal(data, &record); err != nil || record == nil {
		return nil
	}
	return parseSubagentObject(record, fallbackParent)
}

// ParseSubagentList 解析 `hc ls --json` 返回的子代理终端数组；解析失败时返回空切片。
func ParseSubagentList(data []byte, fallbackParent string) []protocol.SubagentTerminalInfo {
	out, _ := ParseSubagentListChecked(data, fallbackParent)
	if out == nil {
		return []protocol.SubagentTerminalInfo{}
	}
	return out
}

// ParseSubagentListChecked 严格解析 `hc ls --json` 返回的子代理终端数组，缺字段、空响应或未知状态返回错误。
func ParseSubagentListChecked(data []byte, fallbackParent string) ([]protocol.SubagentTerminalInfo, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("解析子代理列表失败：%w", err)
	}
	if raw == nil {
		return nil, fmt.Errorf("子代理列表响应为空")
	}
	terminalsRaw, ok := raw["terminals"]
	if !ok {
		return nil, fmt.Errorf("子代理列表响应缺少 terminals 字段")
	}
	trimmed := bytes.TrimSpace(terminalsRaw)
	if bytes.Equal(trimmed, []byte("null")) {
		return nil, fmt.Errorf("子代理列表响应 terminals 为 null")
	}
	var records []map[string]any
	if err := json.Unmarshal(trimmed, &records); err != nil || records == nil {
		return nil, fmt.Errorf("子代理列表响应 terminals 字段不合法")
	}
	out := make([]protocol.SubagentTerminalInfo, 0, len(records))
	for _, rec := range records {
		state, _ := rec["state"].(string)
		state = strings.TrimSpace(state)
		if state != terminalStateLive && state != terminalStateFinished {
			return nil, fmt.Errorf("子代理列表中存在状态无法识别的终端：%q", state)
		}
		info := parseSubagentObject(rec, fallbackParent)
		if info == nil {
			return nil, fmt.Errorf("子代理列表中存在缺少终端名的记录")
		}
		out = append(out, *info)
	}
	return out, nil
}

func parseSubagentObject(record map[string]any, fallbackParent string) *protocol.SubagentTerminalInfo {
	name, _ := record["name"].(string)
	addr, _ := record["address"].(string)
	if name == "" {
		name = addr
	}
	if name == "" {
		return nil
	}
	labels, _ := record["labels"].(map[string]any)
	agentID, _ := labels[AgentLabelKey].(string)
	if agentID == "" {
		agentID, _ = record["agent"].(string)
	}
	if agentID == "" {
		agentID = "agent"
	}
	parent, _ := labels[ParentLabelKey].(string)
	if parent == "" {
		parent = fallbackParent
	}
	var parentPtr *string
	if parent != "" {
		parentPtr = &parent
	}
	cwd := ""
	if fg, ok := record["foreground"].(map[string]any); ok {
		cwd, _ = fg["cwd"].(string)
	}
	if cwd == "" {
		cwd, _ = record["cwd"].(string)
	}
	stateStr, _ := record["state"].(string)
	var addrPtr *string
	if addr != "" {
		addrPtr = &addr
	}
	var reasonPtr *string
	if r, ok := record["reason"].(string); ok && r != "" {
		reasonPtr = &r
	}
	return &protocol.SubagentTerminalInfo{
		Name:              name,
		Address:           addrPtr,
		AgentID:           agentID,
		ParentSessionName: parentPtr,
		CWD:               cwd,
		IsLive:            stateStr == "live",
		Status:            parseTerminalStatus(record),
		Reason:            reasonPtr,
		Turn:              parseIntPtr(record["turn"]),
	}
}

// ParseCLIVersion 从 `herdr-core --version` 输出中提取语义版本号（如 `"hc 0.1.22"` -> `"0.1.22"`）。
func ParseCLIVersion(output string) string {
	for _, raw := range strings.Fields(output) {
		tok := raw
		if strings.HasPrefix(tok, "v") || strings.HasPrefix(tok, "V") {
			tok = tok[1:]
		}
		if len(tok) > 0 && tok[0] >= '0' && tok[0] <= '9' {
			return tok
		}
	}
	return ""
}

// ParseServerStatusVersion 解析 `herdr-core server status --json` 中的运行中服务端版本号。
func ParseServerStatusVersion(data []byte) string {
	var obj struct {
		Version string `json:"version"`
	}
	if err := json.Unmarshal(data, &obj); err != nil {
		return ""
	}
	return strings.TrimSpace(obj.Version)
}

// DecideServerVersionAction 根据运行版本、内置版本及状态查询错误判定是否需要平滑重启 herdr-core。
func DecideServerVersionAction(runningVersion, bundledVersion string, statusErr error) string {
	if statusErr != nil && IsBuildMismatchError(statusErr) {
		return ServerActionRestart
	}
	if runningVersion == "" || bundledVersion == "" {
		return ServerActionNone
	}
	if runningVersion == bundledVersion {
		return ServerActionNone
	}
	return ServerActionRestart
}

// ServerSocketPath 推导指定会话空间下 herdr-core 的 unix socket 路径（优先读取 core.lock）。
func ServerSocketPath(sessionName string, env map[string]string, homeDir string) string {
	var stateBase string
	if xdg := strings.TrimSpace(env["XDG_STATE_HOME"]); xdg != "" {
		stateBase = xdg
	} else {
		if homeDir == "" {
			homeDir, _ = os.UserHomeDir()
		}
		stateBase = filepath.Join(homeDir, ".local", "state")
	}
	sessionDir := filepath.Join(stateBase, herdrStateDirName, sessionName)
	lockPath := filepath.Join(sessionDir, coreLockFileName)
	if data, err := os.ReadFile(lockPath); err == nil {
		if locked := strings.TrimSpace(string(data)); locked != "" {
			return locked
		}
	}
	return filepath.Join(sessionDir, sessionName+".sock")
}

// ParseAgyUsage 解析 `agy usage --json` 输出为 BotUsage 快照。
func ParseAgyUsage(data []byte, modelName string) *protocol.BotUsage {
	var payload struct {
		Command *struct {
			Data *struct {
				Groups []agyUsageGroup `json:"groups"`
			} `json:"data"`
		} `json:"command"`
	}
	if err := json.Unmarshal(data, &payload); err != nil || payload.Command == nil || payload.Command.Data == nil || len(payload.Command.Data.Groups) == 0 {
		return nil
	}
	selected := selectAgyGroup(payload.Command.Data.Groups, modelName)
	var fiveHour, sevenDay *int
	var fiveHourReset, sevenDayReset *protocol.Timestamp
	for _, bucket := range selected.Buckets {
		if bucket.RemainingFraction == nil {
			continue
		}
		used := clampPercent((1.0 - *bucket.RemainingFraction) * 100.0)
		resetTS := parseISO8601Timestamp(bucket.ResetTime)
		switch strings.ToLower(bucket.Window) {
		case agyFiveHourWindow:
			v := used
			fiveHour = &v
			fiveHourReset = resetTS
		case agyWeeklyWindow:
			v := used
			sevenDay = &v
			sevenDayReset = resetTS
		}
	}
	if fiveHour == nil && sevenDay == nil {
		return nil
	}
	now := protocol.NowTimestamp()
	return &protocol.BotUsage{
		FiveHourUsedPercent: fiveHour,
		SevenDayUsedPercent: sevenDay,
		FiveHourResetsAt:    fiveHourReset,
		SevenDayResetsAt:    sevenDayReset,
		UpdatedAt:           &now,
	}
}

type agyUsageGroup struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Buckets     []struct {
		Window            string   `json:"window"`
		RemainingFraction *float64 `json:"remaining_fraction"`
		ResetTime         string   `json:"reset_time"`
	} `json:"buckets"`
}

func selectAgyGroup(groups []agyUsageGroup, modelName string) agyUsageGroup {
	lowerModel := strings.ToLower(strings.TrimSpace(modelName))
	if lowerModel != "" {
		for _, g := range groups {
			if strings.Contains(strings.ToLower(g.Description), lowerModel) {
				return g
			}
		}
		if strings.Contains(lowerModel, "claude") || strings.Contains(lowerModel, "gpt") {
			for _, g := range groups {
				text := strings.ToLower(g.Name + " " + g.Description)
				if strings.Contains(text, "claude") || strings.Contains(text, "gpt") {
					return g
				}
			}
		}
	}
	for _, g := range groups {
		text := strings.ToLower(g.Name + " " + g.Description)
		if strings.Contains(text, "gemini") {
			return g
		}
	}
	return groups[0]
}

// IsBlockedError 判断错误是否为 herdr 返回的终端阻塞错误。
func IsBlockedError(err error) bool {
	var execErr *ExecutionError
	if !errors.As(err, &execErr) || execErr.Kind != ErrKindCommandFailed {
		return false
	}
	return strings.Contains(execErr.Detail, `"kind":"blocked"`) || strings.Contains(execErr.Detail, "is blocked")
}

// IsStillStartingError 判断错误是否为 herdr 终端仍在启动中拒绝输入。
func IsStillStartingError(err error) bool {
	var execErr *ExecutionError
	if !errors.As(err, &execErr) || execErr.Kind != ErrKindCommandFailed {
		return false
	}
	return strings.Contains(execErr.Detail, "is still starting")
}

// IsFinishedError 判断错误是否为 herdr 终端已退出错误。
func IsFinishedError(err error) bool {
	var execErr *ExecutionError
	if !errors.As(err, &execErr) || execErr.Kind != ErrKindCommandFailed {
		return false
	}
	if obj := parseHerdrErrorObject(execErr.Detail); obj != nil && obj["kind"] == "finished" {
		return true
	}
	return strings.Contains(execErr.Detail, `"kind":"finished"`)
}

// IsBuildMismatchError 判断错误是否为 herdr-core 客户端与服务端构建不匹配错误。
func IsBuildMismatchError(err error) bool {
	var execErr *ExecutionError
	if !errors.As(err, &execErr) || execErr.Kind != ErrKindCommandFailed {
		return false
	}
	return strings.Contains(execErr.Detail, "is not current for core build") ||
		(strings.Contains(execErr.Detail, "no holder") && strings.Contains(execErr.Detail, "server restart"))
}

func parseIntPtr(v any) *int {
	if f, ok := v.(float64); ok {
		n := int(f)
		return &n
	}
	return nil
}

func parseInt32Ptr(v any) *int32 {
	if f, ok := v.(float64); ok {
		n := int32(f)
		return &n
	}
	return nil
}

func parseEpochMillis(v any) *protocol.Timestamp {
	f, ok := v.(float64)
	if !ok || f <= 0 {
		return nil
	}
	ts := protocol.NewTimestamp(time.UnixMilli(int64(f)))
	return &ts
}

func parseISO8601Timestamp(raw string) *protocol.Timestamp {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	ts, err := protocol.ParseTimestamp(trimmed)
	if err != nil {
		return nil
	}
	return &ts
}

func clampPercent(value float64) int {
	if math.IsNaN(value) || math.IsInf(value, 0) {
		return minUsagePercent
	}
	rounded := int(math.Round(value))
	if rounded < minUsagePercent {
		return minUsagePercent
	}
	if rounded > maxUsagePercent {
		return maxUsagePercent
	}
	return rounded
}
