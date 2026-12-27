package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// Dependencies 归档导出与导入共同依赖的持久化组件。
type Dependencies struct {
	Store                 store.Store
	GeneratedContentStore *store.GeneratedContentStore
	Memory                memory.Backend
}

type workspaceFileEntry struct {
	absPath string
	relPath string
	info    os.FileInfo
}

// Export 将指定 Bot 的元信息、工作区、记忆、单聊任务/卡片/定时任务与可选生成内容打包为 tar.gz 流。
func Export(ctx context.Context, deps Dependencies, botID string, w io.Writer, opts ExportOptions) (Manifest, error) {
	if deps.Store == nil {
		return Manifest{}, fmt.Errorf("store 不能为空")
	}
	bot, ok := findBotByID(deps.Store.LoadBots(), botID)
	if !ok {
		return Manifest{}, fmt.Errorf("%w：%s", ErrBotNotFound, botID)
	}

	now := time.Now().UTC()
	if opts.Now != nil {
		now = opts.Now().UTC()
	}

	// 1. 收集并清洗 Bot 元信息与头像
	exportBot := sanitizeBotForExport(bot, opts.IncludeSecrets)
	var avatarName string
	var avatarBytes []byte
	if bot.Avatar != nil && *bot.Avatar != "" {
		cleanAvatar := filepath.Clean(*bot.Avatar)
		cleanDir := filepath.Clean(deps.Store.AvatarsDir())
		if filepath.Dir(cleanAvatar) == cleanDir {
			if data, err := os.ReadFile(cleanAvatar); err == nil {
				avatarName = filepath.Base(cleanAvatar)
				avatarBytes = data
				placeholder := avatarPlaceholderPrefix + avatarName
				exportBot.Avatar = &placeholder
			}
		}
	}

	// 2. 导出长期记忆（按 memoryNamespace）
	var memories []memory.Record
	if deps.Memory != nil && strings.TrimSpace(bot.MemoryNamespace) != "" {
		list, err := deps.Memory.List(ctx, bot.MemoryNamespace, maxExportMemories)
		if err != nil {
			return Manifest{}, fmt.Errorf("导出 Bot 记忆失败：%w", err)
		}
		memories = list
	}
	if memories == nil {
		memories = []memory.Record{}
	}

	// 3. 过滤该 Bot 关联的单聊任务、卡片与定时任务（含默认话题归档历史，兼容旧版 Bot 包结构）
	tasks, surfaces, err := collectBotArchiveTasksAndSurfaces(deps.Store, bot.ID)
	if err != nil {
		return Manifest{}, fmt.Errorf("收集 Bot 任务与卡片失败：%w", err)
	}
	schedules := filterBotSchedules(deps.Store.LoadSchedules(), bot.ID)

	// 4. 扫描工作区文件（排除运行期托管目录与符号链接）
	wsFiles, err := collectWorkspaceFiles(bot.WorkspacePath)
	if err != nil {
		return Manifest{}, fmt.Errorf("扫描工作区失败：%w", err)
	}

	// 5. 收集生成内容列表（按 meta.botId 过滤，覆盖所有 kind）
	var generatedContents []protocol.GeneratedContentMeta
	if opts.IncludeGeneratedContents && deps.GeneratedContentStore != nil {
		generatedContents = deps.GeneratedContentStore.List(bot.ID)
	}

	host, _ := os.Hostname()
	manifest := Manifest{
		FormatVersion:            FormatVersion,
		ExportedAt:               now.Format(rfc3339UTCFormat),
		SourceHost:               host,
		SourceOS:                 runtime.GOOS,
		BotID:                    bot.ID,
		BotName:                  bot.Name,
		IncludeGeneratedContents: opts.IncludeGeneratedContents,
		IncludeSecrets:           opts.IncludeSecrets,
		Counts: ManifestCounts{
			Memories:          len(memories),
			Tasks:             len(tasks),
			Surfaces:          len(surfaces),
			Schedules:         len(schedules),
			GeneratedContents: len(generatedContents),
			WorkspaceFiles:    len(wsFiles),
		},
	}

	// 6. 流式写入 tar.gz
	gzw := gzip.NewWriter(w)
	tw := tar.NewWriter(gzw)

	writeJSON := func(name string, v any, rewriteWorkspace bool) error {
		data, marshalErr := json.MarshalIndent(v, "", "  ")
		if marshalErr != nil {
			return fmt.Errorf("序列化 %s 失败：%w", name, marshalErr)
		}
		data = append(data, '\n')
		if rewriteWorkspace && bot.WorkspacePath != "" {
			data = replaceWorkspacePathBytes(data, bot.WorkspacePath, WorkspacePathPlaceholder)
		}
		return writeTarBytes(tw, name, data, now)
	}

	if err := writeJSON(manifestEntryName, manifest, false); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}
	if err := writeJSON(botEntryName, exportBot, false); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}
	if err := writeJSON(memoriesEntryName, memories, false); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}
	if err := writeJSON(tasksEntryName, tasks, true); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}
	if err := writeJSON(surfacesEntryName, surfaces, true); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}
	if err := writeJSON(schedulesEntryName, schedules, false); err != nil {
		_ = tw.Close()
		_ = gzw.Close()
		return Manifest{}, err
	}

	if avatarName != "" && len(avatarBytes) > 0 {
		if err := writeTarBytes(tw, avatarDirPrefix+avatarName, avatarBytes, now); err != nil {
			_ = tw.Close()
			_ = gzw.Close()
			return Manifest{}, err
		}
	}

	for _, wf := range wsFiles {
		if err := ctx.Err(); err != nil {
			_ = tw.Close()
			_ = gzw.Close()
			return Manifest{}, err
		}
		tarName := workspaceDirPrefix + filepath.ToSlash(wf.relPath)
		if shouldRewriteWorkspaceText(wf.relPath, wf.info.Size()) && bot.WorkspacePath != "" {
			raw, readErr := os.ReadFile(wf.absPath)
			if readErr != nil {
				_ = tw.Close()
				_ = gzw.Close()
				return Manifest{}, fmt.Errorf("读取工作区文件 %s 失败：%w", wf.relPath, readErr)
			}
			rewritten := replaceWorkspacePathBytes(raw, bot.WorkspacePath, WorkspacePathPlaceholder)
			if err := writeTarBytesWithMode(tw, tarName, rewritten, wf.info.Mode().Perm(), wf.info.ModTime()); err != nil {
				_ = tw.Close()
				_ = gzw.Close()
				return Manifest{}, err
			}
			continue
		}
		if err := writeTarFile(tw, tarName, wf.absPath, wf.info); err != nil {
			_ = tw.Close()
			_ = gzw.Close()
			return Manifest{}, err
		}
	}

	if opts.IncludeGeneratedContents && deps.GeneratedContentStore != nil {
		for _, meta := range generatedContents {
			if err := ctx.Err(); err != nil {
				_ = tw.Close()
				_ = gzw.Close()
				return Manifest{}, err
			}
			generatedContentDir := filepath.Join(deps.GeneratedContentStore.Dir(), meta.ID)
			if err := writeDirectoryToTar(tw, generatedContentDir, generatedContentsDirPrefix+meta.ID+"/"); err != nil {
				_ = tw.Close()
				_ = gzw.Close()
				return Manifest{}, fmt.Errorf("打包生成内容 %s 失败：%w", meta.ID, err)
			}
		}
	}

	if err := tw.Close(); err != nil {
		_ = gzw.Close()
		return Manifest{}, fmt.Errorf("完成归档 tar 失败：%w", err)
	}
	if err := gzw.Close(); err != nil {
		return Manifest{}, fmt.Errorf("完成归档 gzip 失败：%w", err)
	}
	return manifest, nil
}

func findBotByID(bots []protocol.Bot, botID string) (protocol.Bot, bool) {
	for _, b := range bots {
		if b.ID == botID {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func sanitizeBotForExport(bot protocol.Bot, includeSecrets bool) protocol.Bot {
	out := bot
	out.WorkspacePath = WorkspacePathPlaceholder
	if len(bot.IMChannels) > 0 {
		channels := make([]protocol.IMChannelConfig, len(bot.IMChannels))
		for i, ch := range bot.IMChannels {
			copied := ch
			if ch.Feishu != nil {
				fc := *ch.Feishu
				if !includeSecrets {
					fc.AppSecret = ""
				}
				copied.Feishu = &fc
			}
			if !includeSecrets {
				copied.Enabled = false
			}
			channels[i] = copied
		}
		out.IMChannels = channels
	}
	return out
}

// collectBotArchiveTasksAndSurfaces 汇总单聊活跃任务/卡片及默认话题归档历史，按 (created_ms DESC, seq DESC) 输出。
func collectBotArchiveTasksAndSurfaces(st store.Store, botID string) ([]protocol.DispatchTask, []protocol.BotSurface, error) {
	type orderedTask struct {
		rec       store.TaskRecord
		createdMS int64
		seq       int64
	}
	activeRecords, _, err := st.LoadTasksWithSeq()
	if err != nil {
		return nil, nil, err
	}
	entries := make([]orderedTask, 0, len(activeRecords))
	seenTasks := make(map[string]struct{}, len(activeRecords))
	for _, rec := range activeRecords {
		tk := rec.Task
		if tk.BotID != botID || (tk.ThreadID != "" && tk.ThreadID != botID) {
			continue
		}
		if _, exists := seenTasks[tk.ID]; exists {
			continue
		}
		seenTasks[tk.ID] = struct{}{}
		entries = append(entries, orderedTask{rec: rec, createdMS: store.TimestampMillis(tk.CreatedAt), seq: rec.Seq})
	}
	surfaces := append([]protocol.BotSurface(nil), filterBotSurfaces(st.LoadSurfaces(), botID)...)
	seenSurfaces := make(map[string]struct{}, len(surfaces))
	for _, sf := range surfaces {
		seenSurfaces[sf.ID] = struct{}{}
	}
	archivedRecords, archivedSurfaces, err := st.LoadArchivedTaskRecordsForThread(botID)
	if err != nil {
		return nil, nil, err
	}
	for _, rec := range archivedRecords {
		tk := rec.Task
		if tk.BotID != botID || (tk.ThreadID != "" && tk.ThreadID != botID) {
			continue
		}
		if _, exists := seenTasks[tk.ID]; exists {
			continue
		}
		seenTasks[tk.ID] = struct{}{}
		entries = append(entries, orderedTask{rec: rec, createdMS: store.TimestampMillis(tk.CreatedAt), seq: rec.Seq})
	}
	for _, sf := range archivedSurfaces {
		if sf.BotID != botID {
			continue
		}
		if _, exists := seenSurfaces[sf.ID]; exists {
			continue
		}
		seenSurfaces[sf.ID] = struct{}{}
		surfaces = append(surfaces, sf)
	}
	sort.SliceStable(entries, func(i, j int) bool {
		if entries[i].createdMS != entries[j].createdMS {
			return entries[i].createdMS > entries[j].createdMS
		}
		return entries[i].seq > entries[j].seq
	})
	tasks := make([]protocol.DispatchTask, len(entries))
	for i := range entries {
		tasks[i] = entries[i].rec.Task
	}
	return tasks, surfaces, nil
}

func filterBotSingleChatTasks(tasks []protocol.DispatchTask, botID string) []protocol.DispatchTask {
	out := make([]protocol.DispatchTask, 0)
	for _, tk := range tasks {
		if tk.BotID == botID && (tk.ThreadID == "" || tk.ThreadID == botID) {
			out = append(out, tk)
		}
	}
	return out
}

func filterBotSurfaces(surfaces []protocol.BotSurface, botID string) []protocol.BotSurface {
	out := make([]protocol.BotSurface, 0)
	for _, sf := range surfaces {
		if sf.BotID == botID {
			out = append(out, sf)
		}
	}
	return out
}

func filterBotSchedules(schedules []protocol.BotSchedule, botID string) []protocol.BotSchedule {
	out := make([]protocol.BotSchedule, 0)
	for _, sc := range schedules {
		if sc.BotID == botID {
			out = append(out, sc)
		}
	}
	return out
}

func collectWorkspaceFiles(workspacePath string) ([]workspaceFileEntry, error) {
	if strings.TrimSpace(workspacePath) == "" {
		return nil, nil
	}
	info, err := os.Stat(workspacePath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	if !info.IsDir() {
		return nil, nil
	}

	var result []workspaceFileEntry
	err = filepath.WalkDir(workspacePath, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == workspacePath {
			return nil
		}
		rel, relErr := filepath.Rel(workspacePath, p)
		if relErr != nil {
			return relErr
		}
		slashRel := filepath.ToSlash(rel)
		top := strings.SplitN(slashRel, "/", 2)[0]
		if _, skip := excludedWorkspaceTopEntries[top]; skip {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		fi, statErr := d.Info()
		if statErr != nil {
			return statErr
		}
		if !fi.Mode().IsRegular() {
			return nil
		}
		result = append(result, workspaceFileEntry{
			absPath: p,
			relPath: rel,
			info:    fi,
		})
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Slice(result, func(i, j int) bool {
		return result[i].relPath < result[j].relPath
	})
	return result, nil
}

func shouldRewriteWorkspaceText(relPath string, size int64) bool {
	if size <= 0 || size > maxTextRewriteBytes {
		return false
	}
	slash := filepath.ToSlash(relPath)
	if slash == store.HistoryFileName {
		return true
	}
	return strings.HasPrefix(slash, "topics/") && strings.HasSuffix(slash, ".jsonl")
}

func replaceWorkspacePathBytes(data []byte, fromPath, toPath string) []byte {
	if fromPath == "" || fromPath == toPath {
		return data
	}
	cleanFrom := filepath.Clean(fromPath)
	out := bytes.ReplaceAll(data, []byte(cleanFrom), []byte(toPath))
	// 同时兼容 JSON 字符串内可能被转义的路径写法
	escapedFrom := jsonEscapedInner(cleanFrom)
	escapedTo := jsonEscapedInner(toPath)
	if escapedFrom != cleanFrom {
		out = bytes.ReplaceAll(out, []byte(escapedFrom), []byte(escapedTo))
	}
	return out
}

func jsonEscapedInner(s string) string {
	b, err := json.Marshal(s)
	if err != nil || len(b) < 2 {
		return s
	}
	return string(b[1 : len(b)-1])
}

func writeTarBytes(tw *tar.Writer, name string, data []byte, modTime time.Time) error {
	return writeTarBytesWithMode(tw, name, data, filePerm, modTime)
}

func writeTarBytesWithMode(tw *tar.Writer, name string, data []byte, perm os.FileMode, modTime time.Time) error {
	hdr := &tar.Header{
		Name:    name,
		Mode:    int64(perm),
		Size:    int64(len(data)),
		ModTime: modTime,
	}
	if err := tw.WriteHeader(hdr); err != nil {
		return err
	}
	_, err := tw.Write(data)
	return err
}

func writeTarFile(tw *tar.Writer, tarName, absPath string, info os.FileInfo) error {
	f, err := os.Open(absPath)
	if err != nil {
		return err
	}
	defer f.Close()

	hdr := &tar.Header{
		Name:    tarName,
		Mode:    int64(info.Mode().Perm()),
		Size:    info.Size(),
		ModTime: info.ModTime(),
	}
	if err := tw.WriteHeader(hdr); err != nil {
		return err
	}
	_, err = io.Copy(tw, io.LimitReader(f, info.Size()))
	return err
}

func writeDirectoryToTar(tw *tar.Writer, rootDir, tarPrefix string) error {
	var files []workspaceFileEntry
	err := filepath.WalkDir(rootDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == rootDir || d.IsDir() || d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		rel, relErr := filepath.Rel(rootDir, p)
		if relErr != nil {
			return relErr
		}
		fi, statErr := d.Info()
		if statErr != nil {
			return statErr
		}
		if !fi.Mode().IsRegular() {
			return nil
		}
		files = append(files, workspaceFileEntry{absPath: p, relPath: rel, info: fi})
		return nil
	})
	if err != nil {
		return err
	}
	sort.Slice(files, func(i, j int) bool {
		return files[i].relPath < files[j].relPath
	})
	for _, f := range files {
		if err := writeTarFile(tw, tarPrefix+filepath.ToSlash(f.relPath), f.absPath, f.info); err != nil {
			return err
		}
	}
	return nil
}
