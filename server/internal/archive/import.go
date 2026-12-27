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

// Import 从 tar.gz 归档流恢复或克隆一个 Bot 及其工作区、记忆、任务、卡片、定时任务与生成内容。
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

	// 6. 恢复自定义头像
	if err := restoreAvatar(stageDir, deps.Store.AvatarsDir(), &newBot); err != nil {
		return ImportResult{}, err
	}

	// 7. 恢复工作区文件（覆盖模式先清理旧工作区中的非托管目录再写入）
	wsCount, err := restoreWorkspace(stageDir, newBot.WorkspacePath, mode == ImportModeOverwrite && existsOnTarget)
	if err != nil {
		return ImportResult{}, err
	}

	// 8. 覆盖模式下先清理目标 Bot 原有的单聊任务与定时任务，避免残留脏数据
	if mode == ImportModeOverwrite && existsOnTarget {
		if err := purgeBotStateForOverwrite(deps.Store, newBot.ID); err != nil {
			return ImportResult{}, err
		}
	}

	// 8.1 先落盘 Bot 与默认话题，确保 SQLStore 弱外键归属校验下任务/卡片/定时任务可正常写入
	if err := deps.Store.UpsertBot(newBot); err != nil {
		return ImportResult{}, fmt.Errorf("保存导入的 Bot 失败：%w", err)
	}
	if err := upsertImportedDefaultThread(deps.Store, newBot, time.Now().UTC()); err != nil {
		return ImportResult{}, fmt.Errorf("保存导入 Bot 的默认话题失败：%w", err)
	}

	// 9. 恢复单聊任务、卡片与定时任务
	taskCount, taskIDMap, err := restoreTasks(stageDir, deps.Store, newBot, mode == ImportModeClone)
	if err != nil {
		return ImportResult{}, err
	}
	surfaceCount, err := restoreSurfaces(stageDir, deps.Store, newBot, mode == ImportModeClone, taskIDMap)
	if err != nil {
		return ImportResult{}, err
	}
	scheduleCount, disabledSchedules, err := restoreSchedules(stageDir, deps.Store, newBot, mode == ImportModeClone, opts.EnableSchedules)
	if err != nil {
		return ImportResult{}, err
	}
	if disabledSchedules > 0 {
		warnings = append(warnings, fmt.Sprintf("已将 %d 条定时任务默认暂停，请在确认无双服重复执行后手动开启", disabledSchedules))
	}

	// 10. 恢复长期记忆
	memCount, memWarn, err := restoreMemories(ctx, stageDir, deps.Memory, newBot)
	if err != nil {
		return ImportResult{}, err
	}
	if memWarn != "" {
		warnings = append(warnings, memWarn)
	}

	// 11. 恢复生成内容（统一按 meta.botId 过滤，覆盖所有 kind）
	generatedContentCount, generatedContentMapping, err := restoreGeneratedContents(stageDir, deps.GeneratedContentStore, newBot, mode)
	if err != nil {
		return ImportResult{}, err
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
			Memories:          memCount,
			Tasks:             taskCount,
			Surfaces:          surfaceCount,
			Schedules:         scheduleCount,
			GeneratedContents: generatedContentCount,
			WorkspaceFiles:    wsCount,
		},
		GeneratedContentIDMapping: generatedContentMapping,
		Warnings:                  warnings,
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

// upsertImportedDefaultThread 为导入的 Bot 生成默认话题（ID 沿用 botId）。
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

func restoreAvatar(stageDir, avatarsDir string, bot *protocol.Bot) error {
	if bot.Avatar == nil || !strings.HasPrefix(*bot.Avatar, avatarPlaceholderPrefix) {
		return nil
	}
	name := strings.TrimPrefix(*bot.Avatar, avatarPlaceholderPrefix)
	if name == "" || strings.Contains(name, "/") || strings.Contains(name, "..") {
		bot.Avatar = nil
		return nil
	}
	srcPath := filepath.Join(stageDir, avatarDirPrefix, name)
	data, err := os.ReadFile(srcPath)
	if err != nil {
		bot.Avatar = nil
		return nil
	}
	if err := os.MkdirAll(avatarsDir, dirPerm); err != nil {
		return fmt.Errorf("创建头像目录失败：%w", err)
	}
	ext := filepath.Ext(name)
	dstPath := filepath.Join(avatarsDir, bot.ID+ext)
	if err := os.WriteFile(dstPath, data, filePerm); err != nil {
		return fmt.Errorf("写入头像文件失败：%w", err)
	}
	bot.Avatar = &dstPath
	return nil
}

func restoreWorkspace(stageDir, dstWorkspace string, cleanExisting bool) (int, error) {
	if cleanExisting {
		if entries, err := os.ReadDir(dstWorkspace); err == nil {
			for _, ent := range entries {
				if _, keep := excludedWorkspaceTopEntries[ent.Name()]; keep {
					continue
				}
				_ = os.RemoveAll(filepath.Join(dstWorkspace, ent.Name()))
			}
		}
	}
	if err := os.MkdirAll(dstWorkspace, dirPerm); err != nil {
		return 0, fmt.Errorf("创建工作区目录失败：%w", err)
	}
	srcWorkspace := filepath.Join(stageDir, "workspace")
	if _, err := os.Stat(srcWorkspace); os.IsNotExist(err) {
		return 0, nil
	}
	count := 0
	err := filepath.WalkDir(srcWorkspace, func(p string, d fs.DirEntry, walkErr error) error {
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
		dstPath := filepath.Join(dstWorkspace, rel)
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
		} else {
			if err := copyRegularFile(p, dstPath); err != nil {
				return err
			}
		}
		count++
		return nil
	})
	return count, err
}

// overwriteStatePurger 可选接口：覆盖导入专用单事务清理（SQLStore 实现，保留 Bot 与话题行）。
type overwriteStatePurger interface {
	PurgeBotStateForOverwrite(botID string) error
}

func purgeBotStateForOverwrite(st store.Store, botID string) error {
	if purger, ok := st.(overwriteStatePurger); ok {
		return purger.PurgeBotStateForOverwrite(botID)
	}
	// 旧 JSON 布局回退：逐文件清理原有覆盖范围，保留 Bot 与话题行
	for _, tk := range st.LoadTasks() {
		if tk.BotID == botID {
			if err := st.DeleteTask(tk.ID); err != nil {
				return err
			}
		}
	}
	for _, sc := range st.LoadSchedules() {
		if sc.BotID == botID {
			if _, err := st.DeleteSchedule(sc.ID); err != nil {
				return err
			}
		}
	}
	surfaces := st.LoadSurfaces()
	kept := make([]protocol.BotSurface, 0, len(surfaces))
	changed := false
	for _, sf := range surfaces {
		if sf.BotID == botID {
			changed = true
			continue
		}
		kept = append(kept, sf)
	}
	if changed {
		if err := st.SaveSurfaces(kept); err != nil {
			return err
		}
	}
	if cursors, exists := st.LoadReadCursors(); exists {
		if _, ok := cursors[botID]; ok {
			delete(cursors, botID)
			if err := st.SaveReadCursors(cursors); err != nil {
				return err
			}
		}
	}
	return nil
}

func restoreTasks(stageDir string, st store.Store, bot protocol.Bot, isClone bool) (int, map[string]string, error) {
	path := filepath.Join(stageDir, tasksEntryName)
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil, nil
		}
		return 0, nil, err
	}
	raw = replaceWorkspacePathBytes(raw, WorkspacePathPlaceholder, bot.WorkspacePath)
	var tasks []protocol.DispatchTask
	if err := json.Unmarshal(raw, &tasks); err != nil {
		return 0, nil, fmt.Errorf("%w：解析 tasks.json 失败：%v", ErrInvalidArchive, err)
	}
	idMap := make(map[string]string, len(tasks))
	for _, tk := range tasks {
		origID := tk.ID
		tk.BotID = bot.ID
		tk.BotName = bot.Name
		tk.ThreadID = bot.ID
		if isClone {
			tk.ID = util.NewUUID()
		}
		idMap[origID] = tk.ID
		if err := st.UpsertTask(tk); err != nil {
			return 0, nil, fmt.Errorf("恢复任务 %s 失败：%w", origID, err)
		}
	}
	return len(tasks), idMap, nil
}

func restoreSurfaces(stageDir string, st store.Store, bot protocol.Bot, isClone bool, taskIDMap map[string]string) (int, error) {
	path := filepath.Join(stageDir, surfacesEntryName)
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	raw = replaceWorkspacePathBytes(raw, WorkspacePathPlaceholder, bot.WorkspacePath)
	var surfaces []protocol.BotSurface
	if err := json.Unmarshal(raw, &surfaces); err != nil {
		return 0, fmt.Errorf("%w：解析 surfaces.json 失败：%v", ErrInvalidArchive, err)
	}
	for _, sf := range surfaces {
		sf.BotID = bot.ID
		sf.ThreadID = bot.ID
		if isClone {
			sf.ID = util.NewUUID()
			if sf.TaskID != nil {
				if mapped, ok := taskIDMap[*sf.TaskID]; ok {
					m := mapped
					sf.TaskID = &m
				}
			}
		}
		if err := st.UpsertSurface(sf); err != nil {
			return 0, fmt.Errorf("恢复卡片失败：%w", err)
		}
	}
	return len(surfaces), nil
}

func restoreSchedules(stageDir string, st store.Store, bot protocol.Bot, isClone, enableSchedules bool) (int, int, error) {
	path := filepath.Join(stageDir, schedulesEntryName)
	var schedules []protocol.BotSchedule
	if err := readJSONFile(path, &schedules); err != nil {
		if os.IsNotExist(err) {
			return 0, 0, nil
		}
		return 0, 0, fmt.Errorf("%w：解析 schedules.json 失败：%v", ErrInvalidArchive, err)
	}
	disabledCount := 0
	for _, sc := range schedules {
		sc.BotID = bot.ID
		// 话题由引擎按新 Bot/定时任务重建
		sc.ThreadID = ""
		if isClone {
			sc.ID = util.NewUUID()
		}
		if !enableSchedules && sc.Enabled {
			sc.Enabled = false
			disabledCount++
		}
		if err := st.UpsertSchedule(sc); err != nil {
			return 0, 0, fmt.Errorf("恢复定时任务失败：%w", err)
		}
	}
	return len(schedules), disabledCount, nil
}

func restoreMemories(ctx context.Context, stageDir string, mem memory.Backend, bot protocol.Bot) (int, string, error) {
	path := filepath.Join(stageDir, memoriesEntryName)
	var records []memory.Record
	if err := readJSONFile(path, &records); err != nil {
		if os.IsNotExist(err) {
			return 0, "", nil
		}
		return 0, "", fmt.Errorf("%w：解析 memories.json 失败：%v", ErrInvalidArchive, err)
	}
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

func restoreGeneratedContents(stageDir string, generatedContentStore *store.GeneratedContentStore, bot protocol.Bot, mode ImportMode) (int, map[string]string, error) {
	srcRoot := filepath.Join(stageDir, "generatedContents")
	entries, err := os.ReadDir(srcRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil, nil
		}
		return 0, nil, err
	}
	if generatedContentStore == nil {
		return 0, nil, nil
	}
	if err := os.MkdirAll(generatedContentStore.Dir(), dirPerm); err != nil {
		return 0, nil, fmt.Errorf("创建生成内容目录失败：%w", err)
	}

	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	mapping := make(map[string]string)
	restored := 0

	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		origID := ent.Name()
		srcDir := filepath.Join(srcRoot, origID)
		var meta protocol.GeneratedContentMeta
		if err := readJSONFile(filepath.Join(srcDir, store.GeneratedContentMetaFileName), &meta); err != nil {
			return restored, mapping, fmt.Errorf("%w：读取生成内容 %s 元数据失败：%v", ErrInvalidArchive, origID, err)
		}

		targetID := resolveTargetGeneratedContentID(generatedContentStore, origID, bot.ID, mode)
		dstDir := filepath.Join(generatedContentStore.Dir(), targetID)
		if mode == ImportModeOverwrite && targetID == origID {
			_ = os.RemoveAll(dstDir)
		}
		if err := copyDirectory(srcDir, dstDir); err != nil {
			return restored, mapping, fmt.Errorf("恢复生成内容 %s 失败：%w", origID, err)
		}

		meta.ID = targetID
		botIDCopy := bot.ID
		botNameCopy := bot.Name
		meta.BotID = &botIDCopy
		meta.BotName = &botNameCopy
		metaBytes, err := json.MarshalIndent(meta, "", "  ")
		if err != nil {
			return restored, mapping, err
		}
		metaBytes = append(metaBytes, '\n')
		if err := os.WriteFile(filepath.Join(dstDir, store.GeneratedContentMetaFileName), metaBytes, filePerm); err != nil {
			return restored, mapping, err
		}
		if targetID != origID {
			mapping[origID] = targetID
		}
		restored++
	}
	if len(mapping) == 0 {
		mapping = nil
	}
	return restored, mapping, nil
}

func resolveTargetGeneratedContentID(generatedContentStore *store.GeneratedContentStore, origID, botID string, mode ImportMode) string {
	canReuse := func(id string) bool {
		existing, err := generatedContentStore.LoadMeta(id)
		if err != nil {
			return true
		}
		return mode == ImportModeOverwrite && existing.BotID != nil && *existing.BotID == botID
	}
	if mode != ImportModeClone && canReuse(origID) {
		return origID
	}
	for suffix := 2; ; suffix++ {
		tail := "-" + strconv.Itoa(suffix)
		base := origID
		if len(base)+len(tail) > store.GeneratedContentMaxIDLength {
			base = strings.TrimRight(base[:store.GeneratedContentMaxIDLength-len(tail)], "-")
		}
		candidate := base + tail
		if _, err := generatedContentStore.LoadMeta(candidate); err != nil {
			return candidate
		}
	}
}

func copyDirectory(srcDir, dstDir string) error {
	return filepath.WalkDir(srcDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(srcDir, p)
		if err != nil {
			return err
		}
		dstPath := filepath.Join(dstDir, rel)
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
