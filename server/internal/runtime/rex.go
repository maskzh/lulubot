package runtime

import (
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Rex 终端集成与系统动作常量。
const (
	// RexBundleIdentifier Rex macOS 应用的 Bundle ID。
	RexBundleIdentifier = "com.superlogical.rex"
	// RexAppBundleName Rex 在标准应用目录中的 .app 目录名。
	RexAppBundleName = "Rex.app"
	// RexCLIRelativePath Rex CLI 在 Rex.app 包内的相对路径。
	RexCLIRelativePath = "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
	// OpenInRexAction 服务端通过 Mac 系统能力调用在 Rex 中打开会话的动作名。
	OpenInRexAction = "open_in_rex"
	// OpenInRexSubagentArg open_in_rex 动作中指定子代理终端名的参数键名。
	OpenInRexSubagentArg = "subagent"
	// rexSessionLabelPrefix Rex session 名称前缀。
	rexSessionLabelPrefix = "Lulu Bot · "
	// darwinGOOS macOS 平台的 runtime.GOOS 值。
	darwinGOOS = "darwin"
)

// RexLauncher 负责探测宿主机 Rex 安装状态与构造 open_in_rex 调用参数。
type RexLauncher struct {
	searchDirs []string
	goos       string
}

// NewRexLauncher 创建指向标准应用目录的 RexLauncher（可通过参数覆盖搜索目录以便单测）。
func NewRexLauncher(searchDirs ...string) *RexLauncher {
	return &RexLauncher{
		searchDirs: searchDirs,
		goos:       goruntime.GOOS,
	}
}

// CLIPath 检查给定 Rex.app 目录内是否包含可执行的 Rex CLI，命中时返回其绝对路径。
func RexCLIPath(appDir string) string {
	if strings.TrimSpace(appDir) == "" {
		return ""
	}
	candidate := filepath.Join(appDir, RexCLIRelativePath)
	info, err := os.Stat(candidate)
	if err != nil || info.IsDir() {
		return ""
	}
	if info.Mode()&0o111 == 0 {
		return ""
	}
	return candidate
}

// DetectInstalledAppDir 在给定应用目录列表中查找已安装且具备可执行 CLI 的 Rex.app 目录。
func DetectInstalledRexAppDir(searchDirs []string, fallbackAppDir string) string {
	for _, dir := range searchDirs {
		if strings.TrimSpace(dir) == "" {
			continue
		}
		candidate := filepath.Join(dir, RexAppBundleName)
		if RexCLIPath(candidate) != "" {
			return candidate
		}
	}
	if RexCLIPath(fallbackAppDir) != "" {
		return fallbackAppDir
	}
	return ""
}

// IsInstalledOnHost 检测当前宿主机是否安装了可用 Rex（macOS 查 /Applications 与 ~/Applications，其余平台返回 false）。
func (r *RexLauncher) IsInstalledOnHost() bool {
	if r.goos != darwinGOOS {
		return false
	}
	dirs := r.searchDirs
	if len(dirs) == 0 {
		dirs = []string{"/Applications"}
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			dirs = append(dirs, filepath.Join(home, "Applications"))
		}
	}
	return DetectInstalledRexAppDir(dirs, "") != ""
}

// IsRexInstalledOnHost 是默认宿主机 Rex 安装探测便捷入口。
func IsRexInstalledOnHost() bool {
	return NewRexLauncher().IsInstalledOnHost()
}

// RexSessionLabel 生成 Bot 对应的 Rex 会话展示标签。
func RexSessionLabel(botName string) string {
	return rexSessionLabelPrefix + botName
}

// BuildOpenInRexRequest 构造转发给在线 Mac App 的 open_in_rex 系统能力请求。
func BuildOpenInRexRequest(requestID string, bot protocol.Bot, subagentName string) protocol.SystemActionRequest {
	args := map[string]string{}
	if trimmed := strings.TrimSpace(subagentName); trimmed != "" {
		args[OpenInRexSubagentArg] = trimmed
	}
	botID := bot.ID
	botName := bot.Name
	return protocol.SystemActionRequest{
		ID:        requestID,
		Action:    OpenInRexAction,
		Arguments: args,
		BotID:     &botID,
		BotName:   &botName,
		CreatedAt: protocol.NowTimestamp(),
	}
}
