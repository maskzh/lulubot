// 说明：`topics/` 为历史目录名，内容按会话归档。

package archive

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// Import 从 tar.gz 归档流恢复或克隆一个 Bot 及其工作区、记忆、任务、卡片、定时任务与制品。
func Import(ctx context.Context, deps Dependencies, r io.Reader, opts ImportOptions) (ImportResult, error) {
	if deps.Store == nil {
		return ImportResult{}, fmt.Errorf("store 不能为空")
	}
	mode := opts.Mode
	if mode == "" {
		mode = ImportModeRestore
	}
	if mode != ImportModeRestore && mode != ImportModeOverwrite && mode != ImportModeClone {
		return ImportResult{}, fmt.Errorf("%w：%s", ErrInvalidImportMode, mode)
	}

	// 1. 安全解压到临时暂存目录
	stageDir, err := os.MkdirTemp("", "lulubot-bot-import-*")
	if err != nil {
		return ImportResult{}, fmt.Errorf("创建临时解压目录失败：%w", err)
	}
	defer os.RemoveAll(stageDir)

	if err := extractTarGzSafely(r, stageDir); err != nil {
		return ImportResult{}, err
	}

	// 2. 读取并校验 manifest.json 与 bot.json
	var manifest Manifest
	if err := readJSONFile(filepath.Join(stageDir, manifestEntryName), &manifest); err != nil {
		return ImportResult{}, fmt.Errorf("%w：读取 manifest.json 失败：%v", ErrInvalidArchive, err)
	}
	if manifest.FormatVersion == 1 {
		return ImportResult{}, fmt.Errorf("%w：归档版本 v1 已废弃，不支持导入，请用新版重新导出（不会静默丢弃制品）", ErrInvalidArchive)
	}
	if manifest.FormatVersion != FormatVersion {
		return ImportResult{}, fmt.Errorf("%w：不支持的归档版本 v%d", ErrInvalidArchive, manifest.FormatVersion)
	}
	var srcBot protocol.Bot
	if err := readJSONFile(filepath.Join(stageDir, botEntryName), &srcBot); err != nil {
		return ImportResult{}, fmt.Errorf("%w：读取 bot.json 失败：%v", ErrInvalidArchive, err)
	}
	if strings.TrimSpace(srcBot.ID) == "" || strings.TrimSpace(srcBot.Name) == "" {
		return ImportResult{}, fmt.Errorf("%w：bot.json 缺少 id 或 name", ErrInvalidArchive)
	}
	if manifest.BotID != srcBot.ID || manifest.BotName != srcBot.Name {
		return ImportResult{}, fmt.Errorf("%w：manifest 与 bot.json 的 Bot 身份不一致", ErrInvalidArchive)
	}

	var warnings []string
	existingBots := deps.Store.LoadBots()
	existingBot, existsOnTarget := findBotByID(existingBots, srcBot.ID)

	if mode == ImportModeRestore && existsOnTarget {
		return ImportResult{}, fmt.Errorf("%w：%s（%s）", ErrBotAlreadyExists, existingBot.Name, existingBot.ID)
	}

	// 3. 解析目标 Bot 身份、工作区路径与记忆命名空间
	newBot := srcBot
	if strings.TrimSpace(opts.NewName) != "" {
		newBot.Name = strings.TrimSpace(opts.NewName)
	}

	botsRoot := filepath.Join(deps.Store.RootDir(), "bots")
	switch mode {
	case ImportModeClone:
		newBot.ID = util.NewUUID()
		short := shortID(newBot.ID)
		dirName, _ := allocateBotDirAndSession(existingBots, botsRoot, "bot-"+short)
		newBot.WorkspacePath = filepath.Join(botsRoot, dirName)
		newBot.MemoryNamespace = "bot-" + short
		newBot.IsLead = false
		if strings.TrimSpace(opts.NewName) == "" && botNameExists(existingBots, newBot.Name) {
			newBot.Name = uniqueBotName(existingBots, newBot.Name)
		}
	case ImportModeOverwrite:
		if existsOnTarget {
			newBot.WorkspacePath = existingBot.WorkspacePath
			if existingBot.MemoryNamespace != "" {
				newBot.MemoryNamespace = existingBot.MemoryNamespace
			}
		} else {
			dirBase := preferredDirName(srcBot)
			dirName, _ := allocateBotDirAndSession(existingBots, botsRoot, dirBase)
			newBot.WorkspacePath = filepath.Join(botsRoot, dirName)
		}
		if strings.TrimSpace(newBot.MemoryNamespace) == "" {
			newBot.MemoryNamespace = "bot-" + shortID(newBot.ID)
		}
	case ImportModeRestore:
		dirBase := preferredDirName(srcBot)
		dirName, _ := allocateBotDirAndSession(existingBots, botsRoot, dirBase)
		newBot.WorkspacePath = filepath.Join(botsRoot, dirName)
		if strings.TrimSpace(newBot.MemoryNamespace) == "" {
			newBot.MemoryNamespace = "bot-" + shortID(newBot.ID)
		}
	}

	// 防止目标服出现多个 Lead Bot
	if newBot.IsLead && hasOtherLead(existingBots, newBot.ID) {
		newBot.IsLead = false
		warnings = append(warnings, "目标服务端已存在主助手，已将导入 Bot 调整为普通 Bot")
	}

	// 4. 校验并降级映射 Agent / Model / ScheduleAgent
	resolvedAgentID, agentWarn, err := resolveTargetAgent(
		deps.Store.LoadAgents(),
		newBot.AgentID,
		opts.TargetAgentID,
		opts.InstalledAgentIDs,
	)
	if err != nil {
		return ImportResult{}, err
	}
	if resolvedAgentID != newBot.AgentID {
		newBot.AgentID = resolvedAgentID
		newBot.Model = nil
		newBot.Effort = nil
	}
	if agentWarn != "" {
		warnings = append(warnings, agentWarn)
	}
	if newBot.ScheduleAgentID != nil && *newBot.ScheduleAgentID != "" {
		if !agentExists(deps.Store.LoadAgents(), *newBot.ScheduleAgentID) {
			warnings = append(warnings, fmt.Sprintf("定时任务指定的 Agent「%s」在目标服务端不存在，已清空并跟随主 Agent", *newBot.ScheduleAgentID))
			newBot.ScheduleAgentID = nil
		}
	}

	// 5. 处理 IM 渠道开关与密钥安全
	imDisabledCount := 0
	for i := range newBot.IMChannels {
		ch := &newBot.IMChannels[i]
		missingSecret := ch.Feishu != nil && strings.TrimSpace(ch.Feishu.AppSecret) == ""
		if (!opts.EnableIMChannels || missingSecret) && ch.Enabled {
			ch.Enabled = false
			imDisabledCount++
		} else if missingSecret {
			ch.Enabled = false
		}
	}
	if imDisabledCount > 0 {
		warnings = append(warnings, fmt.Sprintf("已暂停 %d 个 IM 渠道连接，请在确认凭证且源服务端停用后手动开启", imDisabledCount))
	}

	// 6. 预检解码全部归档数据与元数据，坏包在改动目标状态前直接拒绝
	decoded, err := decodeImportedArchive(stageDir, newBot, manifest)
	if err != nil {
		return ImportResult{}, err
	}
	// 6.1 在 SQL 事务提交前预计算制品 ID 映射，并把导入副本中的 artifact:// 引用重映射到新 ID
	artifactPlans, artifactMapping, err := planArtifactImportMapping(stageDir, deps.ArtifactStore, newBot.ID, mode)
	if err != nil {
		return ImportResult{}, err
	}
	remapImportedArtifactReferences(&decoded, artifactMapping)

	// 7. 头像与工作区都在 SQL 提交前完成预校验、同父目录暂存与旧数据备份
	var oldAvatar *string
	if existsOnTarget {
		oldAvatar = existingBot.Avatar
	}
	avatar, err := stageImportedAvatar(stageDir, deps.Store.AvatarsDir(), &newBot, oldAvatar)
	if err != nil {
		return ImportResult{}, err
	}
	stageWorkspaceDir, wsCount, err := stageWorkspace(stageDir, newBot.WorkspacePath, mode == ImportModeOverwrite && existsOnTarget)
	if err != nil {
		avatar.rollback()
		return ImportResult{}, err
	}
	defer os.RemoveAll(stageWorkspaceDir)
	if err := avatar.backupExisting(); err != nil {
		_ = os.RemoveAll(stageWorkspaceDir)
		return ImportResult{}, err
	}
	backupWorkspaceDir, err := backupWorkspace(stageWorkspaceDir, newBot.WorkspacePath)
	if err != nil {
		avatar.rollback()
		_ = os.RemoveAll(stageWorkspaceDir)
		return ImportResult{}, err
	}
	if importBeforeFileSwitchHook != nil {
		importBeforeFileSwitchHook()
	}

	// 8. 先切换暂存工作区与头像到目标位置（保留旧备份），切换失败在 SQL 提交前恢复
	workspaceInfo, err := switchWorkspace(stageWorkspaceDir, newBot.WorkspacePath, backupWorkspaceDir)
	if err != nil {
		avatar.rollback()
		return ImportResult{}, err
	}
	if err := avatar.switchIn(); err != nil {
		preserved := rollbackSwitchedWorkspace(newBot.WorkspacePath, backupWorkspaceDir, workspaceInfo)
		avatar.rollback()
		if preserved != "" {
			return ImportResult{}, fmt.Errorf("%w（切换后的临时工作区已保留在 %s）", err, preserved)
		}
		return ImportResult{}, err
	}

	// 9. 单笔 SQL 事务提交；失败时回滚已切换的工作区、头像与旧备份
	disabledSchedules, err := restoreBotStateTx(deps.Store, newBot, mode == ImportModeOverwrite && existsOnTarget, decoded, mode == ImportModeClone, opts.EnableSchedules)
	if err != nil {
		preserved := rollbackSwitchedWorkspace(newBot.WorkspacePath, backupWorkspaceDir, workspaceInfo)
		avatar.rollback()
		if preserved != "" {
			return ImportResult{}, fmt.Errorf("%w（切换后的临时工作区已保留在 %s）", err, preserved)
		}
		return ImportResult{}, err
	}
	if disabledSchedules > 0 {
		warnings = append(warnings, fmt.Sprintf("已将 %d 条定时任务默认暂停，请在确认无双服重复执行后手动开启", disabledSchedules))
	}
	avatar.finish()
	if backupWorkspaceDir != "" {
		_ = os.RemoveAll(backupWorkspaceDir)
	}
	taskCount, surfaceCount, scheduleCount := len(decoded.tasks), len(decoded.surfaces), len(decoded.schedules)

	// 10. 恢复长期记忆（提交后的可选步骤失败按部分成功警告返回）
	memCount, memWarn, memErr := restoreMemoriesRecords(ctx, decoded.memories, deps.Memory, newBot)
	if memErr != nil {
		warnings = append(warnings, fmt.Sprintf("数据已提交但恢复长期记忆部分失败（成功 %d 条）：%v", memCount, memErr))
	} else if memWarn != "" {
		warnings = append(warnings, memWarn)
	}

	// 11. 恢复制品（统一按 meta.botId 过滤，覆盖所有 kind，严格按预计算映射落盘；失败按部分成功警告返回）
	artifactCount, genErr := restoreArtifacts(stageDir, deps.ArtifactStore, newBot, artifactPlans)
	if genErr != nil {
		warnings = append(warnings, fmt.Sprintf("数据已提交但恢复制品部分失败（成功 %d 条）：%v", artifactCount, genErr))
	}

	return ImportResult{
		Bot: BotSummary{
			ID:              newBot.ID,
			Name:            newBot.Name,
			AgentID:         newBot.AgentID,
			WorkspacePath:   newBot.WorkspacePath,
			MemoryNamespace: newBot.MemoryNamespace,
		},
		Mode: mode,
		Counts: ManifestCounts{
			Memories:       memCount,
			Tasks:          taskCount,
			Surfaces:       surfaceCount,
			Schedules:      scheduleCount,
			Artifacts:      artifactCount,
			WorkspaceFiles: wsCount,
		},
		ArtifactIDMapping: artifactMapping,
		Warnings:          warnings,
	}, nil
}

func extractTarGzSafely(r io.Reader, destDir string) error {
	gzr, err := gzip.NewReader(r)
	if err != nil {
		return fmt.Errorf("%w：gzip 解压失败：%v", ErrInvalidArchive, err)
	}
	defer gzr.Close()

	tr := tar.NewReader(gzr)
	cleanDest := filepath.Clean(destDir)
	var totalBytes int64
	entryCount := 0

	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("%w：读取 tar 条目失败：%v", ErrInvalidArchive, err)
		}
		entryCount++
		if entryCount > maxArchiveEntryCount {
			return fmt.Errorf("%w：归档条目数超过上限 %d", ErrInvalidArchive, maxArchiveEntryCount)
		}

		rel, err := sanitizeTarPath(hdr.Name)
		if err != nil {
			return err
		}
		if rel == "" {
			continue
		}
		targetPath := filepath.Join(cleanDest, filepath.FromSlash(rel))
		if !isPathWithin(cleanDest, targetPath) {
			return fmt.Errorf("%w：归档路径越界：%s", ErrInvalidArchive, hdr.Name)
		}

		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(targetPath, dirPerm); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			if hdr.Size < 0 || hdr.Size > maxArchiveEntryBytes {
				return fmt.Errorf("%w：单文件 %s 超出大小上限", ErrInvalidArchive, hdr.Name)
			}
			totalBytes += hdr.Size
			if totalBytes > maxArchiveReadBytes {
				return fmt.Errorf("%w：归档总大小超出上限", ErrInvalidArchive)
			}
			if err := os.MkdirAll(filepath.Dir(targetPath), dirPerm); err != nil {
				return err
			}
			f, err := os.OpenFile(targetPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, filePerm)
			if err != nil {
				return err
			}
			written, copyErr := io.Copy(f, io.LimitReader(tr, hdr.Size+1))
			closeErr := f.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
			if written > hdr.Size {
				return fmt.Errorf("%w：文件 %s 实际长度与声明不符", ErrInvalidArchive, hdr.Name)
			}
		default:
			// 跳过符号链接/设备文件等非普通条目，防止安全风险
			continue
		}
	}
	return nil
}

func sanitizeTarPath(raw string) (string, error) {
	if strings.ContainsRune(raw, '\x00') || strings.Contains(raw, "\\") {
		return "", fmt.Errorf("%w：非法归档路径 %q", ErrInvalidArchive, raw)
	}
	trimmed := strings.TrimPrefix(raw, "./")
	if trimmed == "" || trimmed == "." {
		return "", nil
	}
	if strings.HasPrefix(trimmed, "/") {
		return "", fmt.Errorf("%w：不允许绝对路径 %q", ErrInvalidArchive, raw)
	}
	cleaned := filepath.ToSlash(filepath.Clean(trimmed))
	if cleaned == ".." || strings.HasPrefix(cleaned, "../") {
		return "", fmt.Errorf("%w：归档路径存在越界 %q", ErrInvalidArchive, raw)
	}
	return cleaned, nil
}

func isPathWithin(baseDir, targetPath string) bool {
	rel, err := filepath.Rel(baseDir, targetPath)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func readJSONFile(path string, dst any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, dst)
}

func shortID(id string) string {
	clean := strings.ReplaceAll(strings.ToLower(strings.TrimSpace(id)), "-", "")
	if len(clean) > botShortIDLength {
		return clean[:botShortIDLength]
	}
	if clean == "" {
		return "bot"
	}
	return clean
}

func preferredDirName(bot protocol.Bot) string {
	if base := strings.TrimSpace(filepath.Base(bot.WorkspacePath)); base != "" && base != "." && base != string(filepath.Separator) {
		return base
	}
	return "bot-" + shortID(bot.ID)
}

// upsertImportedDefaultThread 为导入的 Bot 生成主会话（ID 沿用 botId）。
func upsertImportedDefaultThread(st store.Store, bot protocol.Bot, now time.Time) error {
	integration := bot.AgentID
	for _, builtin := range protocol.BuiltinAgents() {
		if builtin.ID == bot.AgentID {
			integration = string(builtin.Integration)
			break
		}
	}
	ts := protocol.NewTimestamp(now)
	return st.UpsertThread(protocol.Thread{
		ID:           bot.ID,
		BotID:        bot.ID,
		Title:        bot.Name,
		Kind:         protocol.ThreadKindDefault,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       bot.WorkspacePath,
		LaunchMode:   protocol.ThreadLaunchModeHosted,
		AgentID:      bot.AgentID,
		Session:      protocol.ThreadSession{Integration: integration, State: protocol.ThreadSessionNone},
		CreatedAt:    ts,
		UpdatedAt:    ts,
		LastActiveAt: ts,
	})
}

func allocateBotDirAndSession(existing []protocol.Bot, botsRoot, base string) (string, string) {
	cleanBase := strings.TrimSpace(base)
	if cleanBase == "" {
		cleanBase = "bot-" + shortID(util.NewUUID())
	}
	isTaken := func(dir, _ string) bool {
		for _, b := range existing {
			if filepath.Base(b.WorkspacePath) == dir {
				return true
			}
		}
		_, err := os.Stat(filepath.Join(botsRoot, dir))
		return err == nil
	}
	sessionFor := func(dir string) string {
		if strings.HasPrefix(dir, "bot-") {
			return dir
		}
		return "bot-" + dir
	}
	candidate := cleanBase
	for suffix := 2; isTaken(candidate, sessionFor(candidate)); suffix++ {
		candidate = fmt.Sprintf("%s-%d", cleanBase, suffix)
	}
	return candidate, sessionFor(candidate)
}

func botNameExists(bots []protocol.Bot, name string) bool {
	for _, b := range bots {
		if b.Name == name {
			return true
		}
	}
	return false
}

func uniqueBotName(bots []protocol.Bot, base string) string {
	candidate := base + " (副本)"
	for i := 2; botNameExists(bots, candidate); i++ {
		candidate = fmt.Sprintf("%s (副本 %d)", base, i)
	}
	return candidate
}

func hasOtherLead(bots []protocol.Bot, selfID string) bool {
	for _, b := range bots {
		if b.IsLead && b.ID != selfID {
			return true
		}
	}
	return false
}

func agentExists(agents []protocol.ExternalAgent, id string) bool {
	for _, a := range agents {
		if a.ID == id {
			return true
		}
	}
	return false
}

func resolveTargetAgent(agents []protocol.ExternalAgent, srcAgentID, explicitTarget string, installedIDs []string) (string, string, error) {
	if len(agents) == 0 {
		return "", "", ErrNoAvailableAgent
	}
	if explicit := strings.TrimSpace(explicitTarget); explicit != "" {
		if !agentExists(agents, explicit) {
			return "", "", fmt.Errorf("目标服务端未配置指定 Agent「%s」", explicit)
		}
		if explicit != srcAgentID {
			return explicit, fmt.Sprintf("已按指定切换 Agent：「%s」→「%s」（原模型与思考等级已重置）", srcAgentID, explicit), nil
		}
		return explicit, "", nil
	}

	isInstalled := func(id string) bool {
		if len(installedIDs) == 0 {
			return true
		}
		return slices.Contains(installedIDs, id)
	}
	if agentExists(agents, srcAgentID) && isInstalled(srcAgentID) {
		return srcAgentID, "", nil
	}
	// 优先回退到目标服已安装的第一个 Agent
	for _, a := range agents {
		if isInstalled(a.ID) {
			return a.ID, fmt.Sprintf("原 Agent「%s」在目标服务端不可用，已自动回退为「%s」（原模型与思考等级已重置）", srcAgentID, a.ID), nil
		}
	}
	fallback := agents[0].ID
	return fallback, fmt.Sprintf("原 Agent「%s」在目标服务端不可用，已自动回退为「%s」（原模型与思考等级已重置）", srcAgentID, fallback), nil
}

type importedArchiveData struct {
	tasks     []protocol.DispatchTask
	surfaces  []protocol.BotSurface
	schedules []protocol.BotSchedule
	memories  []memory.Record
}

func decodeImportedArchive(stageDir string, bot protocol.Bot, manifest Manifest) (importedArchiveData, error) {
	var out importedArchiveData
	readRequired := func(name string, rewrite bool, dst any) error {
		raw, err := os.ReadFile(filepath.Join(stageDir, name))
		if err != nil {
			if os.IsNotExist(err) {
				return fmt.Errorf("%w：缺少必需文件 %s", ErrInvalidArchive, name)
			}
			return err
		}
		if rewrite {
			raw = replaceWorkspacePathBytes(raw, WorkspacePathPlaceholder, bot.WorkspacePath)
		}
		if err := json.Unmarshal(raw, dst); err != nil {
			return fmt.Errorf("%w：解析 %s 失败：%v", ErrInvalidArchive, name, err)
		}
		return nil
	}
	if err := readRequired(tasksEntryName, true, &out.tasks); err != nil {
		return out, err
	}
	if err := readRequired(surfacesEntryName, true, &out.surfaces); err != nil {
		return out, err
	}
	if err := readRequired(schedulesEntryName, false, &out.schedules); err != nil {
		return out, err
	}
	for _, sc := range out.schedules {
		if sc.ProjectIDValue() != "" {
			return out, fmt.Errorf("%w：schedules.json 包含项目定时任务 %s，项目定时任务不支持随 Bot 归档导入", ErrInvalidArchive, sc.ID)
		}
	}
	if err := readRequired(memoriesEntryName, false, &out.memories); err != nil {
		return out, err
	}
	checkIDs := func(kind string, ids []string) error {
		seen := make(map[string]struct{}, len(ids))
		for _, id := range ids {
			if strings.TrimSpace(id) == "" {
				return fmt.Errorf("%w：%s 存在空 ID", ErrInvalidArchive, kind)
			}
			if _, exists := seen[id]; exists {
				return fmt.Errorf("%w：%s 存在重复 ID %s", ErrInvalidArchive, kind, id)
			}
			seen[id] = struct{}{}
		}
		return nil
	}
	taskIDs := make([]string, len(out.tasks))
	for i := range out.tasks {
		taskIDs[i] = out.tasks[i].ID
	}
	surfaceIDs := make([]string, len(out.surfaces))
	for i := range out.surfaces {
		surfaceIDs[i] = out.surfaces[i].ID
	}
	scheduleIDs := make([]string, len(out.schedules))
	for i := range out.schedules {
		scheduleIDs[i] = out.schedules[i].ID
	}
	for _, check := range []struct {
		kind string
		ids  []string
	}{
		{"tasks.json", taskIDs}, {"surfaces.json", surfaceIDs}, {"schedules.json", scheduleIDs},
	} {
		if err := checkIDs(check.kind, check.ids); err != nil {
			return out, err
		}
	}
	wsCount, err := countWorkspaceArchiveFiles(filepath.Join(stageDir, "workspace"))
	if err != nil {
		return out, err
	}
	artifactCount, err := validateArtifactsArchive(stageDir)
	if err != nil {
		return out, err
	}
	for _, check := range []struct {
		name      string
		got, want int
	}{
		{"tasks", len(out.tasks), manifest.Counts.Tasks},
		{"surfaces", len(out.surfaces), manifest.Counts.Surfaces},
		{"schedules", len(out.schedules), manifest.Counts.Schedules},
		{"memories", len(out.memories), manifest.Counts.Memories},
		{"workspaceFiles", wsCount, manifest.Counts.WorkspaceFiles},
		{"artifacts", artifactCount, manifest.Counts.Artifacts},
	} {
		if check.got != check.want {
			return out, fmt.Errorf("%w：%s 实际 %d 与 manifest 声明 %d 不一致", ErrInvalidArchive, check.name, check.got, check.want)
		}
	}
	return out, nil
}

func countWorkspaceArchiveFiles(srcWorkspace string) (int, error) {
	info, err := os.Stat(srcWorkspace)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	if !info.IsDir() {
		return 0, fmt.Errorf("%w：workspace 不是目录", ErrInvalidArchive)
	}
	count := 0
	err = filepath.WalkDir(srcWorkspace, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == srcWorkspace {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w：workspace 含符号链接：%s", ErrInvalidArchive, p)
		}
		if d.IsDir() {
			return nil
		}
		if !d.Type().IsRegular() {
			return fmt.Errorf("%w：workspace 含非普通文件：%s", ErrInvalidArchive, p)
		}
		count++
		return nil
	})
	return count, err
}

func validateArtifactsArchive(stageDir string) (int, error) {
	srcRoot := filepath.Join(stageDir, "artifacts")
	entries, err := os.ReadDir(srcRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	count := 0
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		if !store.IsValidArtifactID(ent.Name()) {
			return 0, fmt.Errorf("%w：非法制品 ID %q", ErrInvalidArchive, ent.Name())
		}
		count++
		var meta protocol.ArtifactMeta
		if err := readJSONFile(filepath.Join(srcRoot, ent.Name(), store.ArtifactMetaFileName), &meta); err != nil {
			return 0, fmt.Errorf("%w：读取制品 %s 元数据失败：%v", ErrInvalidArchive, ent.Name(), err)
		}
	}
	return count, nil
}

type artifactBackup struct {
	orig   string
	backup string
}

// importBeforeFileSwitchHook 测试注入点：暂存与旧备份完成后、切换文件前执行。
var importBeforeFileSwitchHook func()

type importedAvatar struct {
	dstPath   string
	oldPath   string
	stagePath string
	backups   []artifactBackup
	switched  bool
	placed    os.FileInfo
}

func stageImportedAvatar(stageDir, avatarsDir string, bot *protocol.Bot, oldAvatar *string) (*importedAvatar, error) {
	if bot.Avatar == nil || !strings.HasPrefix(*bot.Avatar, avatarPlaceholderPrefix) {
		return nil, nil
	}
	name := strings.TrimPrefix(*bot.Avatar, avatarPlaceholderPrefix)
	if name == "" || strings.Contains(name, "/") || strings.Contains(name, "..") {
		bot.Avatar = nil
		return nil, nil
	}
	data, err := os.ReadFile(filepath.Join(stageDir, avatarDirPrefix, name))
	if err != nil {
		return nil, fmt.Errorf("%w：归档缺少 bot.json 声明的头像文件 %s：%v", ErrInvalidArchive, name, err)
	}
	if err := os.MkdirAll(avatarsDir, dirPerm); err != nil {
		return nil, fmt.Errorf("创建头像目录失败：%w", err)
	}
	tmp, err := os.CreateTemp(avatarsDir, ".lulubot-import-avatar-*")
	if err != nil {
		return nil, fmt.Errorf("暂存头像文件失败：%w", err)
	}
	tmpPath := tmp.Name()
	fail := func(err error) (*importedAvatar, error) {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return nil, err
	}
	if err := tmp.Chmod(filePerm); err != nil {
		return fail(fmt.Errorf("设置头像暂存权限失败：%w", err))
	}
	if _, err := tmp.Write(data); err != nil {
		return fail(fmt.Errorf("写入头像暂存文件失败：%w", err))
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return nil, fmt.Errorf("关闭头像暂存文件失败：%w", err)
	}
	info, err := os.Stat(tmpPath)
	if err != nil || !info.Mode().IsRegular() || info.Size() != int64(len(data)) {
		_ = os.Remove(tmpPath)
		return nil, fmt.Errorf("校验头像暂存文件失败：%w", err)
	}
	dstPath := filepath.Join(avatarsDir, bot.ID+filepath.Ext(name))
	oldPath := ""
	if oldAvatar != nil && strings.TrimSpace(*oldAvatar) != "" {
		cleanOld := filepath.Clean(*oldAvatar)
		if filepath.Dir(cleanOld) == filepath.Clean(avatarsDir) && cleanOld != filepath.Clean(dstPath) {
			oldPath = cleanOld
		}
	}
	bot.Avatar = &dstPath
	return &importedAvatar{dstPath: dstPath, oldPath: oldPath, stagePath: tmpPath}, nil
}

func (a *importedAvatar) backupExisting() error {
	if a == nil {
		return nil
	}
	candidates := []string{a.dstPath}
	if a.oldPath != "" {
		candidates = append(candidates, a.oldPath)
	}
	for i, cand := range candidates {
		if _, err := os.Lstat(cand); err != nil {
			if os.IsNotExist(err) {
				continue
			}
			a.rollback()
			return fmt.Errorf("检查旧头像失败：%w", err)
		}
		backup := fmt.Sprintf("%s.old%d", a.stagePath, i)
		if err := os.Rename(cand, backup); err != nil {
			a.rollback()
			return fmt.Errorf("备份旧头像失败：%w", err)
		}
		a.backups = append(a.backups, artifactBackup{orig: cand, backup: backup})
	}
	return nil
}

func (a *importedAvatar) switchIn() error {
	if a == nil {
		return nil
	}
	info, err := os.Stat(a.stagePath)
	if err != nil {
		return fmt.Errorf("切换头像失败：%w", err)
	}
	if err := os.Link(a.stagePath, a.dstPath); err != nil {
		return fmt.Errorf("切换头像失败：%w", err)
	}
	if err := os.Remove(a.stagePath); err != nil && !os.IsNotExist(err) {
		_ = os.Remove(a.dstPath)
		return fmt.Errorf("清理头像暂存文件失败：%w", err)
	}
	a.stagePath = ""
	a.switched = true
	a.placed = info
	return nil
}

func (a *importedAvatar) finish() {
	if a == nil {
		return
	}
	for _, b := range a.backups {
		_ = os.Remove(b.backup)
	}
	a.backups = nil
}

func (a *importedAvatar) rollback() {
	if a == nil {
		return
	}
	if a.stagePath != "" {
		_ = os.Remove(a.stagePath)
		a.stagePath = ""
	}
	if a.switched {
		if cur, err := os.Lstat(a.dstPath); err == nil && a.placed != nil && os.SameFile(a.placed, cur) {
			_ = os.Remove(a.dstPath)
		}
		a.switched = false
		a.placed = nil
	}
	for i := len(a.backups) - 1; i >= 0; i-- {
		b := a.backups[i]
		if _, err := os.Lstat(b.backup); err == nil {
			if _, err := os.Lstat(b.orig); os.IsNotExist(err) {
				_ = os.Rename(b.backup, b.orig)
			}
		}
	}
	a.backups = nil
}

func stageWorkspace(stageDir, dstWorkspace string, preserveExcluded bool) (string, int, error) {
	parent := filepath.Dir(dstWorkspace)
	if err := os.MkdirAll(parent, dirPerm); err != nil {
		return "", 0, fmt.Errorf("创建工作区目录失败：%w", err)
	}
	stagePath, err := os.MkdirTemp(parent, ".lulubot-import-ws-*")
	if err != nil {
		return "", 0, fmt.Errorf("创建工作区暂存目录失败：%w", err)
	}
	fail := func(err error) (string, int, error) {
		_ = os.RemoveAll(stagePath)
		return "", 0, err
	}
	if err := os.Chmod(stagePath, dirPerm); err != nil {
		return fail(err)
	}
	if preserveExcluded {
		if entries, err := os.ReadDir(dstWorkspace); err == nil {
			for _, ent := range entries {
				if _, keep := excludedWorkspaceTopEntries[ent.Name()]; !keep {
					continue
				}
				if err := copyPath(filepath.Join(dstWorkspace, ent.Name()), filepath.Join(stagePath, ent.Name())); err != nil {
					return fail(fmt.Errorf("保留原工作区托管文件失败：%w", err))
				}
			}
		}
	}
	srcWorkspace := filepath.Join(stageDir, "workspace")
	count := 0
	if _, err := os.Stat(srcWorkspace); err == nil {
		err = filepath.WalkDir(srcWorkspace, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return walkErr
			}
			if p == srcWorkspace {
				return nil
			}
			rel, err := filepath.Rel(srcWorkspace, p)
			if err != nil {
				return err
			}
			dstPath := filepath.Join(stagePath, rel)
			if d.IsDir() {
				return os.MkdirAll(dstPath, dirPerm)
			}
			if err := os.MkdirAll(filepath.Dir(dstPath), dirPerm); err != nil {
				return err
			}
			fi, err := d.Info()
			if err != nil {
				return err
			}
			if shouldRewriteWorkspaceText(rel, fi.Size()) {
				raw, err := os.ReadFile(p)
				if err != nil {
					return err
				}
				restored := replaceWorkspacePathBytes(raw, WorkspacePathPlaceholder, dstWorkspace)
				if err := os.WriteFile(dstPath, restored, filePerm); err != nil {
					return err
				}
			} else if err := copyRegularFile(p, dstPath); err != nil {
				return err
			}
			count++
			return nil
		})
		if err != nil {
			return fail(fmt.Errorf("暂存工作区失败：%w", err))
		}
	} else if !os.IsNotExist(err) {
		return fail(err)
	}
	if err := validateStagedWorkspace(stagePath); err != nil {
		return fail(fmt.Errorf("校验暂存工作区失败：%w", err))
	}
	return stagePath, count, nil
}

func validateStagedWorkspace(stagePath string) error {
	return filepath.WalkDir(stagePath, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == stagePath {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("工作区暂存目录含符号链接：%s", p)
		}
		if !d.IsDir() && !d.Type().IsRegular() {
			return fmt.Errorf("工作区暂存目录含非普通文件：%s", p)
		}
		return nil
	})
}

func copyPath(src, dst string) error {
	info, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return nil
	}
	if info.IsDir() {
		if err := os.MkdirAll(dst, info.Mode().Perm()); err != nil {
			return err
		}
		entries, err := os.ReadDir(src)
		if err != nil {
			return err
		}
		for _, ent := range entries {
			if err := copyPath(filepath.Join(src, ent.Name()), filepath.Join(dst, ent.Name())); err != nil {
				return err
			}
		}
		return nil
	}
	if !info.Mode().IsRegular() {
		return nil
	}
	return copyRegularFile(src, dst)
}

func backupWorkspace(stagePath, dstWorkspace string) (string, error) {
	if _, err := os.Lstat(dstWorkspace); err == nil {
		backup := stagePath + ".old"
		if err := os.Rename(dstWorkspace, backup); err != nil {
			return "", fmt.Errorf("备份原工作区失败：%w", err)
		}
		return backup, nil
	} else if !os.IsNotExist(err) {
		return "", err
	}
	return "", nil
}

func restoreWorkspaceBackup(backup, dstWorkspace string) {
	if backup == "" {
		return
	}
	if _, err := os.Lstat(dstWorkspace); err == nil || !os.IsNotExist(err) {
		return
	}
	_ = os.Rename(backup, dstWorkspace)
}

func switchWorkspace(stagePath, dstWorkspace, backup string) (os.FileInfo, error) {
	switched := false
	defer func() {
		if !switched {
			restoreWorkspaceBackup(backup, dstWorkspace)
		}
	}()
	info, err := os.Stat(stagePath)
	if err != nil {
		return nil, err
	}
	if _, err := os.Lstat(dstWorkspace); err == nil {
		return nil, fmt.Errorf("切换工作区失败：目标路径已存在 %s", dstWorkspace)
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	if err := os.Rename(stagePath, dstWorkspace); err != nil {
		return nil, fmt.Errorf("切换工作区失败：%w", err)
	}
	switched = true
	return info, nil
}

func rollbackSwitchedWorkspace(dstWorkspace, backup string, placed os.FileInfo) string {
	var preserved string
	if placed != nil {
		if cur, err := os.Lstat(dstWorkspace); err == nil && os.SameFile(placed, cur) {
			// 将失败目录移到独立保留路径而非直接 RemoveAll，避免误删切换后到回滚前的并发写入
			candidate := fmt.Sprintf("%s.failed-%s", dstWorkspace, shortID(util.NewUUID()))
			if err := os.Rename(dstWorkspace, candidate); err == nil {
				preserved = candidate
			}
		}
	}
	restoreWorkspaceBackup(backup, dstWorkspace)
	return preserved
}

func remapTaskSurfaceIDs(task *protocol.DispatchTask, mapping map[string]string) {
	remap := func(ids []string) {
		for i := range ids {
			if mapped, ok := mapping[ids[i]]; ok {
				ids[i] = mapped
			}
		}
	}
	if task.Reply != nil {
		remap(task.Reply.SurfaceIDs)
	}
	for i := range task.PostReplies {
		remap(task.PostReplies[i].SurfaceIDs)
	}
}

func importedDefaultThread(bot protocol.Bot, now time.Time) protocol.Thread {
	integration := bot.AgentID
	for _, builtin := range protocol.BuiltinAgents() {
		if builtin.ID == bot.AgentID {
			integration = string(builtin.Integration)
			break
		}
	}
	ts := protocol.NewTimestamp(now)
	return protocol.Thread{
		ID:           bot.ID,
		BotID:        bot.ID,
		Title:        bot.Name,
		Kind:         protocol.ThreadKindDefault,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       bot.WorkspacePath,
		LaunchMode:   protocol.ThreadLaunchModeHosted,
		AgentID:      bot.AgentID,
		Session:      protocol.ThreadSession{Integration: integration, State: protocol.ThreadSessionNone},
		CreatedAt:    ts,
		UpdatedAt:    ts,
		LastActiveAt: ts,
	}
}

func restoreBotStateTx(st store.Store, bot protocol.Bot, overwrite bool, data importedArchiveData, isClone, enableSchedules bool) (int, error) {
	tasks := append([]protocol.DispatchTask(nil), data.tasks...)
	surfaces := append([]protocol.BotSurface(nil), data.surfaces...)
	schedules := append([]protocol.BotSchedule(nil), data.schedules...)

	taskIDMap := make(map[string]string, len(tasks))
	surfaceIDMap := make(map[string]string, len(surfaces))
	if isClone {
		for i := range tasks {
			orig := tasks[i].ID
			mapped, ok := taskIDMap[orig]
			if !ok {
				mapped = util.NewUUID()
				taskIDMap[orig] = mapped
			}
			tasks[i].ID = mapped
		}
		for i := range surfaces {
			orig := surfaces[i].ID
			mapped, ok := surfaceIDMap[orig]
			if !ok {
				mapped = util.NewUUID()
				surfaceIDMap[orig] = mapped
			}
			surfaces[i].ID = mapped
		}
	}
	for i := range tasks {
		tk := &tasks[i]
		tk.BotID, tk.BotName, tk.ThreadID = bot.ID, bot.Name, bot.ID
		if isClone {
			for _, ref := range []**string{&tk.RootTaskID, &tk.ParentTaskID} {
				if *ref != nil {
					if mapped, ok := taskIDMap[**ref]; ok {
						v := mapped
						*ref = &v
					}
				}
			}
			remapTaskSurfaceIDs(tk, surfaceIDMap)
		}
	}
	for i := range surfaces {
		sf := &surfaces[i]
		sf.BotID, sf.ThreadID = bot.ID, bot.ID
		if isClone && sf.TaskID != nil {
			if mapped, ok := taskIDMap[*sf.TaskID]; ok {
				v := mapped
				sf.TaskID = &v
			}
		}
	}
	disabledCount := 0
	for i := range schedules {
		sc := &schedules[i]
		sc.BotID = bot.ID
		sc.ThreadID = ""
		if isClone {
			sc.ID = util.NewUUID()
		}
		if !enableSchedules && sc.Enabled {
			sc.Enabled = false
			disabledCount++
		}
	}

	thread := importedDefaultThread(bot, time.Now().UTC())
	_, err := st.CommitTasks(func(tx store.TaskTx) error {
		if overwrite {
			if err := tx.PurgeBotStateForOverwrite(bot.ID); err != nil {
				return fmt.Errorf("清理旧数据失败：%w", err)
			}
		}
		if err := tx.UpsertBot(bot); err != nil {
			return fmt.Errorf("保存导入的 Bot 失败：%w", err)
		}
		if err := tx.UpsertThread(thread); err != nil {
			return fmt.Errorf("保存导入 Bot 的主会话失败：%w", err)
		}
		for i := len(tasks) - 1; i >= 0; i-- {
			if _, err := tx.PutTask(tasks[i]); err != nil {
				return fmt.Errorf("恢复任务 %s 失败：%w", tasks[i].ID, err)
			}
		}
		for i := range surfaces {
			if err := tx.PutSurface(surfaces[i], nil); err != nil {
				return fmt.Errorf("恢复卡片失败：%w", err)
			}
		}
		for i := range schedules {
			if err := tx.UpsertSchedule(schedules[i]); err != nil {
				return fmt.Errorf("恢复定时任务失败：%w", err)
			}
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return disabledCount, nil
}

func restoreMemoriesRecords(ctx context.Context, records []memory.Record, mem memory.Backend, bot protocol.Bot) (int, string, error) {
	if len(records) == 0 {
		return 0, "", nil
	}
	if mem == nil {
		return 0, fmt.Sprintf("目标服务端未启用记忆后端，已跳过 %d 条长期记忆", len(records)), nil
	}
	existing, err := mem.List(ctx, bot.MemoryNamespace, maxExportMemories)
	if err != nil {
		return 0, "", fmt.Errorf("查询目标命名空间已有记忆失败：%w", err)
	}
	seen := make(map[string]struct{}, len(existing))
	for _, rec := range existing {
		seen[rec.Title+"\x00"+rec.Content] = struct{}{}
	}
	imported := 0
	for _, rec := range records {
		key := rec.Title + "\x00" + rec.Content
		if _, dup := seen[key]; dup {
			continue
		}
		if _, err := mem.Save(ctx, bot.MemoryNamespace, rec.Title, rec.Content, rec.Tags, bot.AgentID); err != nil {
			return imported, "", fmt.Errorf("写入记忆「%s」失败：%w", rec.Title, err)
		}
		seen[key] = struct{}{}
		imported++
	}
	return imported, "", nil
}

// artifactReferencePattern 匹配文本中的 artifact://<id> 引用（保留后续版本与子资源后缀）。
var artifactReferencePattern = regexp.MustCompile(`(?i)artifact://([a-z0-9][a-z0-9-]*)`)

// remapArtifactReferences 按制品 ID 映射替换文本中的 artifact:// 引用。
func remapArtifactReferences(text string, mapping map[string]string) string {
	if len(mapping) == 0 || !strings.Contains(strings.ToLower(text), "artifact://") {
		return text
	}
	return artifactReferencePattern.ReplaceAllStringFunc(text, func(match string) string {
		sub := artifactReferencePattern.FindStringSubmatch(match)
		if len(sub) < 2 {
			return match
		}
		mapped, ok := mapping[sub[1]]
		if !ok {
			return match
		}
		return match[:len("artifact://")] + mapped
	})
}

// remapA2UIArtifactValue 递归替换 A2UI 值中的 artifact:// 引用。
func remapA2UIArtifactValue(value *protocol.A2UIValue, mapping map[string]string) {
	switch value.Kind {
	case protocol.A2UIKindString:
		value.Str = remapArtifactReferences(value.Str, mapping)
	case protocol.A2UIKindArray:
		for i := range value.Array {
			remapA2UIArtifactValue(&value.Array[i], mapping)
		}
	case protocol.A2UIKindObject:
		for key, child := range value.Object {
			remapped := child
			remapA2UIArtifactValue(&remapped, mapping)
			value.Object[key] = remapped
		}
	}
}

// remapImportedArtifactReferences 把导入副本中的回复文本与 A2UI surface 引用重映射到目标制品 ID。
func remapImportedArtifactReferences(data *importedArchiveData, mapping map[string]string) {
	if data == nil || len(mapping) == 0 {
		return
	}
	for i := range data.tasks {
		task := &data.tasks[i]
		if task.Reply != nil {
			task.Reply.Text = remapArtifactReferences(task.Reply.Text, mapping)
		}
		for j := range task.PostReplies {
			task.PostReplies[j].Text = remapArtifactReferences(task.PostReplies[j].Text, mapping)
		}
	}
	for i := range data.surfaces {
		surface := &data.surfaces[i]
		if surface.Title != nil {
			title := remapArtifactReferences(*surface.Title, mapping)
			surface.Title = &title
		}
		if surface.IMReplyText != nil {
			text := remapArtifactReferences(*surface.IMReplyText, mapping)
			surface.IMReplyText = &text
		}
		for j := range surface.Components {
			for key, value := range surface.Components[j] {
				remapped := value
				remapA2UIArtifactValue(&remapped, mapping)
				surface.Components[j][key] = remapped
			}
		}
		for key, value := range surface.Data {
			remapped := value
			remapA2UIArtifactValue(&remapped, mapping)
			surface.Data[key] = remapped
		}
		if surface.LastAction != nil {
			for key, value := range surface.LastAction.Context {
				remapped := value
				remapA2UIArtifactValue(&remapped, mapping)
				surface.LastAction.Context[key] = remapped
			}
			for key, value := range surface.LastAction.Data {
				remapped := value
				remapA2UIArtifactValue(&remapped, mapping)
				surface.LastAction.Data[key] = remapped
			}
		}
	}
}

// artifactImportPlan 单个制品目录在导入时的源 ID 与目标 ID 映射计划。
type artifactImportPlan struct {
	origID   string
	targetID string
}

// planArtifactImportMapping 在入库前预计算全部制品的冲突/克隆 ID 映射（reserved 防止同一批导入内互相撞号）。
func planArtifactImportMapping(stageDir string, artifactStore *store.ArtifactStore, botID string, mode ImportMode) ([]artifactImportPlan, map[string]string, error) {
	srcRoot := filepath.Join(stageDir, "artifacts")
	entries, err := os.ReadDir(srcRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil, nil
		}
		return nil, nil, err
	}
	if artifactStore == nil {
		return nil, nil, nil
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	plans := make([]artifactImportPlan, 0, len(entries))
	mapping := make(map[string]string)
	reserved := make(map[string]struct{}, len(entries))
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		origID := ent.Name()
		if !store.IsValidArtifactID(origID) {
			return nil, nil, fmt.Errorf("%w：非法制品 ID %q", ErrInvalidArchive, origID)
		}
		var meta protocol.ArtifactMeta
		if err := readJSONFile(filepath.Join(srcRoot, origID, store.ArtifactMetaFileName), &meta); err != nil {
			return nil, nil, fmt.Errorf("%w：读取制品 %s 元数据失败：%v", ErrInvalidArchive, origID, err)
		}
		targetID := resolveTargetArtifactID(artifactStore, origID, botID, mode, reserved)
		reserved[targetID] = struct{}{}
		plans = append(plans, artifactImportPlan{origID: origID, targetID: targetID})
		if targetID != origID {
			mapping[origID] = targetID
		}
	}
	if len(mapping) == 0 {
		mapping = nil
	}
	return plans, mapping, nil
}

func restoreArtifacts(stageDir string, artifactStore *store.ArtifactStore, bot protocol.Bot, plans []artifactImportPlan) (int, error) {
	if artifactStore == nil || len(plans) == 0 {
		return 0, nil
	}
	srcRoot := filepath.Join(stageDir, "artifacts")
	if err := os.MkdirAll(artifactStore.Dir(), dirPerm); err != nil {
		return 0, fmt.Errorf("创建制品目录失败：%w", err)
	}
	restored := 0
	for _, plan := range plans {
		origID, targetID := plan.origID, plan.targetID
		srcDir := filepath.Join(srcRoot, origID)
		var meta protocol.ArtifactMeta
		if err := readJSONFile(filepath.Join(srcDir, store.ArtifactMetaFileName), &meta); err != nil {
			return restored, fmt.Errorf("%w：读取制品 %s 元数据失败：%v", ErrInvalidArchive, origID, err)
		}
		dstDir := filepath.Join(artifactStore.Dir(), targetID)
		_ = os.RemoveAll(dstDir)
		if err := copyDirectory(srcDir, dstDir); err != nil {
			return restored, fmt.Errorf("恢复制品 %s 失败：%w", origID, err)
		}
		meta.ID = targetID
		botIDCopy := bot.ID
		botNameCopy := bot.Name
		meta.BotID = &botIDCopy
		meta.BotName = &botNameCopy
		metaBytes, err := json.MarshalIndent(meta, "", "  ")
		if err != nil {
			return restored, err
		}
		metaBytes = append(metaBytes, '\n')
		if err := os.WriteFile(filepath.Join(dstDir, store.ArtifactMetaFileName), metaBytes, filePerm); err != nil {
			return restored, err
		}
		restored++
	}
	return restored, nil
}

func resolveTargetArtifactID(artifactStore *store.ArtifactStore, origID, botID string, mode ImportMode, reserved map[string]struct{}) string {
	canReuse := func(id string) bool {
		if _, used := reserved[id]; used {
			return false
		}
		existing, err := artifactStore.LoadMeta(id)
		if err != nil {
			return errors.Is(err, store.ErrArtifactNotFound)
		}
		return mode == ImportModeOverwrite && existing.BotID != nil && *existing.BotID == botID
	}
	if mode != ImportModeClone && canReuse(origID) {
		return origID
	}
	for suffix := 2; ; suffix++ {
		tail := "-" + strconv.Itoa(suffix)
		base := origID
		if len(base)+len(tail) > store.ArtifactMaxIDLength {
			base = strings.TrimRight(base[:store.ArtifactMaxIDLength-len(tail)], "-")
		}
		candidate := base + tail
		if _, used := reserved[candidate]; used {
			continue
		}
		if _, err := artifactStore.LoadMeta(candidate); err != nil {
			return candidate
		}
	}
}

func copyDirectory(srcDir, dstDir string) error {
	return filepath.WalkDir(srcDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.Type()&os.ModeSymlink != 0 || (!d.IsDir() && !d.Type().IsRegular()) {
			return fmt.Errorf("%w：制品目录含非普通文件：%s", ErrInvalidArchive, p)
		}
		rel, err := filepath.Rel(srcDir, p)
		if err != nil {
			return err
		}
		dstPath := filepath.Join(dstDir, rel)
		if !isPathWithin(dstDir, dstPath) {
			return fmt.Errorf("%w：制品路径越界：%s", ErrInvalidArchive, rel)
		}
		if d.IsDir() {
			return os.MkdirAll(dstPath, dirPerm)
		}
		if err := os.MkdirAll(filepath.Dir(dstPath), dirPerm); err != nil {
			return err
		}
		return copyRegularFile(p, dstPath)
	})
}

func copyRegularFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, filePerm)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	closeErr := out.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}
