package archive

import (
	"encoding/json"
	"errors"
	"os"
	"time"
)

// Bot 归档格式、占位符与安全限制常量。
const (
	// FormatVersion 当前 Bot 归档包格式版本号。
	FormatVersion = 1
	// ArchiveFileExtension 推荐的 Bot 归档包扩展名。
	ArchiveFileExtension = ".lulubot-bot.tar.gz"
	// WorkspacePathPlaceholder 归档内用于替代源工作区绝对路径的可移植占位符。
	WorkspacePathPlaceholder = "$LULUBOT_WORKSPACE"

	// manifestEntryName 归档根清单文件名。
	manifestEntryName = "manifest.json"
	// botEntryName 归档内 Bot 元信息文件名。
	botEntryName = "bot.json"
	// memoriesEntryName 归档内长期记忆文件名。
	memoriesEntryName = "memories.json"
	// tasksEntryName 归档内单聊任务记录文件名。
	tasksEntryName = "tasks.json"
	// surfacesEntryName 归档内交互卡片文件名。
	surfacesEntryName = "surfaces.json"
	// schedulesEntryName 归档内定时任务文件名。
	schedulesEntryName = "schedules.json"
	// avatarDirPrefix 归档内自定义头像子目录前缀。
	avatarDirPrefix = "avatar/"
	// workspaceDirPrefix 归档内工作区子目录前缀。
	workspaceDirPrefix = "workspace/"
	// generatedContentsDirPrefix 归档内生成内容子目录前缀。
	generatedContentsDirPrefix = "generatedContents/"
	// legacyArtifactsDirPrefix 旧版归档内网页作品子目录前缀（仅导入时兼容读取）。
	legacyArtifactsDirPrefix = "artifacts/"
	// avatarPlaceholderPrefix bot.json 中标识归档内头像文件的占位符前缀。
	avatarPlaceholderPrefix = "$LULUBOT_AVATAR/"

	// maxExportMemories 单次导出最多拉取的记忆条数上限。
	maxExportMemories = 10000
	// maxArchiveReadBytes 单个归档解压后的总字节数保护上限（512 MiB），防止压缩炸弹。
	maxArchiveReadBytes int64 = 512 * 1024 * 1024
	// maxArchiveEntryBytes 归档内单个文件的最大字节数上限（128 MiB）。
	maxArchiveEntryBytes int64 = 128 * 1024 * 1024
	// maxArchiveEntryCount 归档内允许的最大条目数量。
	maxArchiveEntryCount = 20000
	// maxTextRewriteBytes 允许执行工作区路径占位符替换的文本文件大小上限（32 MiB）。
	maxTextRewriteBytes int64 = 32 * 1024 * 1024
	// botShortIDLength 克隆生成目录与会话短 ID 的长度。
	botShortIDLength = 6
	// dirPerm 恢复目录时使用的默认权限。
	dirPerm os.FileMode = 0o755
	// filePerm 恢复普通文件时使用的默认权限。
	filePerm os.FileMode = 0o644
	// rfc3339UTCFormat 清单时间戳输出格式。
	rfc3339UTCFormat = time.RFC3339
)

// ImportMode 标识归档恢复模式。
type ImportMode string

// 支持的归档恢复模式常量。
const (
	// ImportModeRestore 还原/迁移模式：尽量保留原 Bot ID 与记忆命名空间；目标已存在时返回冲突错误。
	ImportModeRestore ImportMode = "restore"
	// ImportModeOverwrite 覆盖还原模式：保留原 Bot ID，若目标已存在则覆盖替换。
	ImportModeOverwrite ImportMode = "overwrite"
	// ImportModeClone 克隆模式：分配全新 Bot ID、工作区与记忆命名空间，并重映射关联数据。
	ImportModeClone ImportMode = "clone"
)

// 归档与恢复哨兵错误。
var (
	// ErrBotNotFound 未找到待导出的目标 Bot。
	ErrBotNotFound = errors.New("未找到目标 Bot")
	// ErrBotAlreadyExists 还原模式下目标服已存在同 ID 的 Bot。
	ErrBotAlreadyExists = errors.New("目标服务器已存在相同 ID 的 Bot")
	// ErrInvalidArchive 归档包损坏、格式不支持或缺少必需清单。
	ErrInvalidArchive = errors.New("无效的 Bot 归档包")
	// ErrInvalidImportMode 导入模式参数不合法。
	ErrInvalidImportMode = errors.New("不支持的导入模式")
	// ErrNoAvailableAgent 目标服务器没有任何可用外部 Agent。
	ErrNoAvailableAgent = errors.New("目标服务器没有可用的外部 Agent")
)

// Manifest 描述归档包顶层元数据与资产计数。
type Manifest struct {
	FormatVersion            int            `json:"formatVersion"`
	ExportedAt               string         `json:"exportedAt"`
	SourceHost               string         `json:"sourceHost,omitempty"`
	SourceOS                 string         `json:"sourceOS,omitempty"`
	BotID                    string         `json:"botId"`
	BotName                  string         `json:"botName"`
	IncludeGeneratedContents bool           `json:"includeGeneratedContents"`
	IncludeSecrets           bool           `json:"includeSecrets"`
	Counts                   ManifestCounts `json:"counts"`
}

// UnmarshalJSON 兼容旧版归档 manifest 的 includeArtifacts 字段。
func (m *Manifest) UnmarshalJSON(data []byte) error {
	type alias Manifest
	var aux struct {
		alias
		LegacyIncludeArtifacts *bool `json:"includeArtifacts"`
	}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	*m = Manifest(aux.alias)
	if aux.LegacyIncludeArtifacts != nil {
		m.IncludeGeneratedContents = *aux.LegacyIncludeArtifacts
	}
	return nil
}

// ManifestCounts 记录归档包内各类资产的数量。
type ManifestCounts struct {
	Memories          int `json:"memories"`
	Tasks             int `json:"tasks"`
	Surfaces          int `json:"surfaces"`
	Schedules         int `json:"schedules"`
	GeneratedContents int `json:"generatedContents"`
	WorkspaceFiles    int `json:"workspaceFiles"`
}

// UnmarshalJSON 兼容旧版归档 counts.artifacts 字段。
func (c *ManifestCounts) UnmarshalJSON(data []byte) error {
	type alias ManifestCounts
	var aux struct {
		alias
		LegacyArtifacts *int `json:"artifacts"`
	}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	*c = ManifestCounts(aux.alias)
	if aux.LegacyArtifacts != nil && c.GeneratedContents == 0 {
		c.GeneratedContents = *aux.LegacyArtifacts
	}
	return nil
}

// ExportOptions 控制单次 Bot 导出行为。
type ExportOptions struct {
	// IncludeGeneratedContents 是否打包该 Bot 名下的生成内容（网页、图片、视频等，默认建议 true）。
	IncludeGeneratedContents bool
	// IncludeSecrets 是否保留 IM 渠道敏感密钥（默认 false，导出时剥离 AppSecret）。
	IncludeSecrets bool
	// Now 可选注入时钟，留空使用 time.Now().UTC()。
	Now func() time.Time
}

// ImportOptions 控制单次 Bot 恢复/迁移行为。
type ImportOptions struct {
	// Mode 恢复模式：restore（默认）、overwrite 或 clone。
	Mode ImportMode
	// TargetAgentID 可选显式指定目标 Agent ID；留空时优先沿用原 Agent，不存在则自动回退。
	TargetAgentID string
	// NewName 可选覆盖导入后的 Bot 名称。
	NewName string
	// EnableSchedules 导入后是否保持定时任务原启用状态（默认 false，导入后统一暂停以防双服重复触发）。
	EnableSchedules bool
	// EnableIMChannels 导入后是否保持 IM 渠道原启用状态（默认 false，且缺失密钥的渠道始终禁用）。
	EnableIMChannels bool
	// InstalledAgentIDs 可选传入目标服已安装的 Agent ID 列表，用于跨服回退时优先选已安装 Agent。
	InstalledAgentIDs []string
}

// ImportResult 描述单次导入完成后的汇总信息与降级/重映射明细。
type ImportResult struct {
	Bot                       BotSummary        `json:"bot"`
	Mode                      ImportMode        `json:"mode"`
	Counts                    ManifestCounts    `json:"counts"`
	GeneratedContentIDMapping map[string]string `json:"generatedContentIdMapping,omitempty"`
	Warnings                  []string          `json:"warnings,omitempty"`
}

// BotSummary 返回导入后的关键 Bot 字段摘要。
type BotSummary struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	AgentID         string `json:"agentId"`
	WorkspacePath   string `json:"workspacePath"`
	MemoryNamespace string `json:"memoryNamespace"`
}

// excludedWorkspaceTopEntries 导出工作区时跳过的运行期托管文件/目录名（导入后由目标服重新生成）。
var excludedWorkspaceTopEntries = map[string]struct{}{
	".mcp.json": {},
	".lulubot":  {},
	".claude":   {},
	".agents":   {},
	".DS_Store": {},
}
