package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// CLI 通用展示与解析常量。
const (
	// cliListTimeLayout 列表项时间展示格式。
	cliListTimeLayout = "01-02 15:04"
	// cliDetailTimeLayout 详情项时间展示格式。
	cliDetailTimeLayout = "2006-01-02 15:04:05"
	// cliDefaultHistoryLimit chat history 默认查询条数。
	cliDefaultHistoryLimit = 20
	// cliDefaultSearchLimit chat search 默认返回条数。
	cliDefaultSearchLimit = 50
)

// callRPC 发起单次本机 RPC 调用，并把服务端错误转换为 error。
func callRPC(method string, params any) (protocol.EngineReply, error) {
	reply, err := callUnixRPC("", cliConnectTimeout, method, params)
	if err != nil {
		return protocol.EngineReply{}, err
	}
	if reply.Error != nil {
		return protocol.EngineReply{}, fmt.Errorf("服务端返回错误：%s", reply.Error.Message)
	}
	return reply, nil
}

// resolveBotForCLI 拉取快照并按 ID、名称或唯一 ID 前缀解析 Bot，失败时输出错误。
func resolveBotForCLI(target string, stderr io.Writer) (protocol.Bot, protocol.EngineSnapshot, bool) {
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return protocol.Bot{}, snap, false
	}
	bot, err := resolveBotArg(target, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return protocol.Bot{}, snap, false
	}
	return bot, snap, true
}

// resolveBotArg 按 Bot ID、名称（忽略大小写）或唯一 ID 前缀解析 Bot。
func resolveBotArg(target string, bots []protocol.Bot) (protocol.Bot, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.Bot{}, fmt.Errorf("请指定 Bot ID 或名称")
	}
	for _, b := range bots {
		if b.ID == t {
			return b, nil
		}
	}
	for _, b := range bots {
		if strings.EqualFold(b.Name, t) {
			return b, nil
		}
	}
	var matched []protocol.Bot
	for _, b := range bots {
		if strings.HasPrefix(b.ID, t) {
			matched = append(matched, b)
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	return protocol.Bot{}, fmt.Errorf("找不到 Bot「%s」，可用：%s", target, botNameList(bots))
}

func botNameList(bots []protocol.Bot) string {
	names := make([]string, 0, len(bots))
	for _, b := range bots {
		names = append(names, b.Name+"("+b.ID+")")
	}
	return strings.Join(names, "、")
}

// resolveAgentArg 按 Agent ID、名称或唯一 ID 前缀解析外部 Agent。
func resolveAgentArg(target string, agents []protocol.ExternalAgent) (protocol.ExternalAgent, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.ExternalAgent{}, fmt.Errorf("请指定 Agent ID 或名称")
	}
	for _, a := range agents {
		if a.ID == t {
			return a, nil
		}
	}
	for _, a := range agents {
		if strings.EqualFold(a.Name, t) {
			return a, nil
		}
	}
	var matched []protocol.ExternalAgent
	for _, a := range agents {
		if strings.HasPrefix(a.ID, t) {
			matched = append(matched, a)
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	ids := make([]string, 0, len(agents))
	for _, a := range agents {
		ids = append(ids, a.ID)
	}
	return protocol.ExternalAgent{}, fmt.Errorf("找不到 Agent「%s」，可用：%s", target, strings.Join(ids, "、"))
}

// resolveTaskArg 按任务 ID 或唯一 ID 前缀在当前任务窗口中解析任务。
func resolveTaskArg(snap protocol.EngineSnapshot, target string) (protocol.DispatchTask, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.DispatchTask{}, fmt.Errorf("请指定任务 ID")
	}
	for _, tk := range snap.Tasks {
		if tk.ID == t {
			return tk, nil
		}
	}
	var matched []protocol.DispatchTask
	for _, tk := range snap.Tasks {
		if strings.HasPrefix(tk.ID, t) {
			matched = append(matched, tk)
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	if len(matched) > 1 {
		return protocol.DispatchTask{}, fmt.Errorf("任务 ID 前缀「%s」匹配到多个任务，请写完整", t)
	}
	return protocol.DispatchTask{}, fmt.Errorf("找不到任务「%s」", target)
}

// resolveScheduleArg 按任务 ID、唯一 ID 前缀或名称解析定时任务。
func resolveScheduleArg(snap protocol.EngineSnapshot, target string) (protocol.BotSchedule, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.BotSchedule{}, fmt.Errorf("请指定定时任务 ID 或名称")
	}
	for _, sc := range snap.Schedules {
		if sc.ID == t {
			return sc, nil
		}
	}
	var prefixMatched []protocol.BotSchedule
	for _, sc := range snap.Schedules {
		if strings.HasPrefix(sc.ID, t) {
			prefixMatched = append(prefixMatched, sc)
		}
	}
	if len(prefixMatched) == 1 {
		return prefixMatched[0], nil
	}
	var nameMatched []protocol.BotSchedule
	for _, sc := range snap.Schedules {
		if strings.EqualFold(sc.Name, t) {
			nameMatched = append(nameMatched, sc)
		}
	}
	if len(nameMatched) == 1 {
		return nameMatched[0], nil
	}
	if len(nameMatched) > 1 {
		ids := make([]string, 0, len(nameMatched))
		for _, sc := range nameMatched {
			ids = append(ids, sc.ID+"("+scheduleBotName(snap, sc.BotID)+")")
		}
		return protocol.BotSchedule{}, fmt.Errorf("定时任务名称「%s」匹配到多个，请用 ID：%s", target, strings.Join(ids, "、"))
	}
	ids := make([]string, 0, len(snap.Schedules))
	for _, sc := range snap.Schedules {
		ids = append(ids, sc.ID+"("+sc.Name+")")
	}
	return protocol.BotSchedule{}, fmt.Errorf("找不到定时任务「%s」，可用：%s", target, strings.Join(ids, "、"))
}

// resolveSurfaceArg 按卡片 ID 或唯一 ID 前缀解析交互卡片。
func resolveSurfaceArg(snap protocol.EngineSnapshot, target string) (protocol.BotSurface, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.BotSurface{}, fmt.Errorf("请指定卡片 ID")
	}
	for _, sf := range snap.Surfaces {
		if sf.ID == t {
			return sf, nil
		}
	}
	var matched []protocol.BotSurface
	for _, sf := range snap.Surfaces {
		if strings.HasPrefix(sf.ID, t) {
			matched = append(matched, sf)
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	return protocol.BotSurface{}, fmt.Errorf("找不到卡片「%s」", target)
}

// resolveConversationID 把话题 ID/标题或 Bot 名称解析为话题 ID（Bot 默认话题 ID 即 botId），无法匹配时原样返回。
func resolveConversationID(snap protocol.EngineSnapshot, target string) string {
	t := strings.TrimSpace(target)
	for _, th := range snap.Threads {
		if th.ID == t || strings.EqualFold(th.Title, t) {
			return th.ID
		}
	}
	for _, b := range snap.Bots {
		if b.ID == t || strings.EqualFold(b.Name, t) {
			return b.ID
		}
	}
	return t
}

// botThreadState 返回 Bot 默认话题的运行状态（优先取默认话题，缺失时聚合任一新开话题）。
func botThreadState(snap protocol.EngineSnapshot, botID string) protocol.BotRuntimeStatus {
	if st, ok := snap.ThreadStatuses[botID]; ok && st.State != "" {
		return st
	}
	for _, th := range snap.Threads {
		if th.BotID != botID {
			continue
		}
		if st, ok := snap.ThreadStatuses[th.ID]; ok && st.State != "" {
			return st
		}
	}
	return protocol.BotRuntimeStatus{}
}

// botAggregateState 聚合 Bot 全部开放话题状态：任一提问/阻塞优先显示。
func botAggregateState(snap protocol.EngineSnapshot, botID string) string {
	state := ""
	for _, th := range snap.Threads {
		if th.BotID != botID {
			continue
		}
		st, ok := snap.ThreadStatuses[th.ID]
		if !ok || st.State == "" {
			continue
		}
		if state == "" || st.State == protocol.BotStateBlocked || st.State == protocol.BotStateWorking {
			state = st.State
		}
	}
	return state
}

// botThreadActivity 返回 Bot 任一话题最近的活跃活动。
func botThreadActivity(snap protocol.EngineSnapshot, botID string) (protocol.BotActivity, bool) {
	for _, th := range snap.Threads {
		if th.BotID != botID {
			continue
		}
		if act, ok := snap.ThreadActivities[th.ID]; ok && act.Kind != "" {
			return act, true
		}
	}
	return protocol.BotActivity{}, false
}

func scheduleBotName(snap protocol.EngineSnapshot, botID string) string {
	for _, b := range snap.Bots {
		if b.ID == botID {
			return b.Name
		}
	}
	return botID
}

// parseA2UIMap 解析 JSON 对象参数为 A2UI 值映射，空串返回 nil。
func parseA2UIMap(field, raw string) (map[string]protocol.A2UIValue, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}
	var out map[string]protocol.A2UIValue
	if err := json.Unmarshal([]byte(trimmed), &out); err != nil {
		return nil, fmt.Errorf("%s 不是合法 JSON 对象：%v", field, err)
	}
	return out, nil
}

func formatOptionalTime(ts *protocol.Timestamp) string {
	if ts == nil || ts.IsZero() {
		return "-"
	}
	return ts.Local().Format(cliListTimeLayout)
}

func formatOptionalText(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// parseInterspersedFlags 解析允许位置参数与选项混排的命令参数（标准 flag 包遇到首个位置参数即停止解析）。
func parseInterspersedFlags(fs *flag.FlagSet, args []string) error {
	flags := make([]string, 0, len(args))
	positionals := make([]string, 0, 1)
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		if strings.HasPrefix(arg, "-") && arg != "-" {
			flags = append(flags, arg)
			name := strings.TrimLeft(arg, "-")
			if strings.Contains(name, "=") {
				continue
			}
			f := fs.Lookup(name)
			if f == nil {
				continue
			}
			if bf, ok := f.Value.(interface{ IsBoolFlag() bool }); !ok || !bf.IsBoolFlag() {
				if i+1 < len(args) {
					i++
					flags = append(flags, args[i])
				}
			}
			continue
		}
		positionals = append(positionals, arg)
	}
	return fs.Parse(append(flags, positionals...))
}
