package engine

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 自动标题相关的字符上限常量。
const (
	// autoTitlePromptMaxRunes 首条用户消息即时占位标题的最大字符数。
	autoTitlePromptMaxRunes = 18
	// autoTitleReplyMaxRunes reply 传入标题的最大字符数。
	autoTitleReplyMaxRunes = 24
	// autoTitleCardMaxRunes 项目进展卡标题复用时的最大字符数。
	autoTitleCardMaxRunes = 32
)

// claudeProjectsRoot 返回 Claude Code 会话记录的项目根目录，测试可替换为 t.TempDir() 隔离。
var claudeProjectsRoot = func() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, ".claude", "projects")
}

// claudeAiTitleRecord Claude Code 会话 JSONL 中的自动标题记录。
type claudeAiTitleRecord struct {
	Type    string `json:"type"`
	AiTitle string `json:"aiTitle"`
}

// canAutoTitleThread 判断话题是否允许自动生成或升级标题：非默认话题，且处于自动标题状态或仍为默认占位标题。
func canAutoTitleThread(th protocol.Thread) bool {
	return !th.IsDefault() && (th.TitleAuto || strings.TrimSpace(th.Title) == defaultUserThreadTitle)
}

// flattenTitleText 折叠换行与多余空白为单个空格并去除首尾空白。
func flattenTitleText(text string) string {
	return strings.Join(strings.Fields(text), " ")
}

// normalizeAutoThreadTitle 清洗自动标题并截断到指定字符上限。
func normalizeAutoThreadTitle(text string, maxRunes int) string {
	flat := flattenTitleText(text)
	if flat == "" {
		return ""
	}
	return truncateRunes(flat, maxRunes)
}

// autoTitleFromPrompt 从首条用户消息提取精简占位标题：去掉前导 @ 提及噪音，折叠空白并截断。
func autoTitleFromPrompt(text string) string {
	s := strings.TrimSpace(text)
	for strings.HasPrefix(s, "@") {
		idx := strings.IndexAny(s, " \t\r\n")
		if idx < 0 {
			return ""
		}
		s = strings.TrimSpace(s[idx:])
	}
	return normalizeAutoThreadTitle(s, autoTitlePromptMaxRunes)
}

// applyFirstPromptAutoTitle 首条用户消息即时占位：仅在话题仍为默认占位标题时写入，保留 TitleAuto 允许后续升级。
func (e *Engine) applyFirstPromptAutoTitle(threadID, text string) {
	title := autoTitleFromPrompt(text)
	if title == "" || strings.TrimSpace(threadID) == "" {
		return
	}
	e.doSync(func() {
		_, _, _ = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			if !canAutoTitleThread(*cur) || strings.TrimSpace(cur.Title) != defaultUserThreadTitle {
				return false
			}
			if cur.Title == title {
				return false
			}
			cur.Title = title
			cur.TitleAuto = true
			return true
		})
	})
}

// upgradeAutoThreadTitle 升级并锁定话题标题，调用方无需持有主循环上下文。
func (e *Engine) upgradeAutoThreadTitle(threadID, title string, maxRunes int) {
	if strings.TrimSpace(threadID) == "" || normalizeAutoThreadTitle(title, maxRunes) == "" {
		return
	}
	e.doSync(func() {
		e.upgradeAutoThreadTitleLocked(threadID, title, maxRunes)
	})
}

// upgradeAutoThreadTitleLocked 将仍满足自动标题条件的话题标题升级为给定标题并置 TitleAuto=false 锁定；须已持有主循环上下文。
func (e *Engine) upgradeAutoThreadTitleLocked(threadID, title string, maxRunes int) {
	cleaned := normalizeAutoThreadTitle(title, maxRunes)
	if cleaned == "" || strings.TrimSpace(threadID) == "" {
		return
	}
	_, _, _ = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if !canAutoTitleThread(*cur) {
			return false
		}
		if cur.Title == cleaned && !cur.TitleAuto {
			return false
		}
		cur.Title = cleaned
		cur.TitleAuto = false
		return true
	})
}

// encodeClaudeProjectDir 按 Claude Code 规则把工作目录编码为项目目录名：非字母数字字符全部替换为 -。
func encodeClaudeProjectDir(cwd string) string {
	var b strings.Builder
	for _, r := range cwd {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else {
			b.WriteByte('-')
		}
	}
	return b.String()
}

// readClaudeAiTitle 读取 Claude Code 会话 JSONL 中最新一条 ai-title 记录的标题，文件不存在或解析失败均返回空串。
func readClaudeAiTitle(cwd, sessionID string) string {
	root := claudeProjectsRoot()
	if root == "" || strings.TrimSpace(cwd) == "" || strings.TrimSpace(sessionID) == "" {
		return ""
	}
	path := filepath.Join(root, encodeClaudeProjectDir(cwd), sessionID+".jsonl")
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	reader := bufio.NewReader(f)
	latest := ""
	for {
		line, readErr := reader.ReadString('\n')
		if strings.Contains(line, `"ai-title"`) {
			var rec claudeAiTitleRecord
			if json.Unmarshal([]byte(strings.TrimSpace(line)), &rec) == nil && rec.Type == "ai-title" {
				if title := strings.TrimSpace(rec.AiTitle); title != "" {
					latest = title
				}
			}
		}
		if readErr != nil {
			return latest
		}
	}
}

// tryUpgradeTitleFromClaudeSession reply 未传标题时，从 Claude Code 会话 JSONL 的 ai-title 记录兜底升级标题。
func (e *Engine) tryUpgradeTitleFromClaudeSession(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	var (
		th          protocol.Thread
		integration protocol.AgentIntegration
		eligible    bool
	)
	if !e.doSync(func() {
		cur, _, ok := e.findThreadLocked(threadID)
		if !ok || !canAutoTitleThread(cur) {
			return
		}
		integration = protocol.AgentIntegration(cur.Session.Integration)
		if bot, found := e.findBotLocked(cur.BotID); found {
			if ag, ok := e.threadAgentLocked(cur, bot); ok && ag.Integration != "" {
				integration = ag.Integration
			}
		}
		if integration != protocol.IntegrationClaudeCode || cur.Session.State != protocol.ThreadSessionBound ||
			strings.TrimSpace(cur.Session.ExternalID) == "" {
			return
		}
		th = cur
		eligible = true
	}) || !eligible {
		return
	}
	title := readClaudeAiTitle(adapter.ThreadCWD(th, integration), th.Session.ExternalID)
	if title == "" {
		return
	}
	e.upgradeAutoThreadTitle(threadID, title, autoTitleReplyMaxRunes)
}
