package engine

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// resolveCallerLocked 优先按 botID 识别调用方 Bot，否则按工作目录（支持子目录与软链解析）匹配。
func (e *Engine) resolveCallerLocked(botID string, cwds []string) (protocol.Bot, bool) {
	if trimmed := strings.TrimSpace(botID); trimmed != "" {
		if bot, ok := e.findBotLocked(trimmed); ok {
			return bot, true
		}
	}
	for _, cwd := range cwds {
		if bot, ok := matchBotByCWD(cwd, e.bots); ok {
			return bot, true
		}
	}
	return protocol.Bot{}, false
}

func matchBotByCWD(cwd string, bots []protocol.Bot) (protocol.Bot, bool) {
	trimmed := strings.TrimSpace(cwd)
	if trimmed == "" {
		return protocol.Bot{}, false
	}
	norm := normalizePathForMatch(trimmed)
	for _, b := range bots {
		ws := normalizePathForMatch(b.WorkspacePath)
		if ws == "" {
			continue
		}
		if norm == ws || strings.HasPrefix(norm, ws+string(filepath.Separator)) {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func normalizePathForMatch(p string) string {
	clean := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(clean); err == nil && resolved != "" {
		return filepath.Clean(resolved)
	}
	return clean
}

// --- 已读游标与侧栏排序 ---

func (e *Engine) initializeReadCursorsIfNeededLocked(now time.Time) {
	allIDs := make([]string, 0, len(e.bots)+len(e.groups))
	for _, b := range e.bots {
		allIDs = append(allIDs, b.ID)
	}
	for _, g := range e.groups {
		allIDs = append(allIDs, g.ID)
	}
	initialFor := func(cid string) time.Time {
		if latest, ok := LatestUnreadEventDate(cid, e.tasks, e.surfaces); ok {
			return latest
		}
		return EmptyConversationInitialCursor(now)
	}

	if stored, exists := e.store.LoadReadCursors(); exists {
		changed := false
		for _, id := range allIDs {
			if _, ok := stored[id]; !ok {
				stored[id] = initialFor(id)
				changed = true
			}
		}
		e.readCursors = stored
		if changed {
			_ = e.store.SaveReadCursors(stored)
		}
		return
	}

	initial := make(map[string]time.Time, len(allIDs))
	for _, id := range allIDs {
		initial[id] = initialFor(id)
	}
	e.readCursors = initial
	_ = e.store.SaveReadCursors(initial)
}

func (e *Engine) initializeReadCursorLocked(conversationID string, now time.Time) {
	if _, exists := e.readCursors[conversationID]; exists {
		return
	}
	e.readCursors[conversationID] = EmptyConversationInitialCursor(now)
	_ = e.store.SaveReadCursors(e.readCursors)
	e.broadcastReadCursorsLocked()
}

func (e *Engine) markReadLocked(conversationID string, at time.Time) {
	if current, ok := e.readCursors[conversationID]; ok && !at.After(current) {
		return
	}
	e.readCursors[conversationID] = at
	_ = e.store.SaveReadCursors(e.readCursors)
	e.broadcastReadCursorsLocked()
	e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: conversationID})
}

func (e *Engine) markUnreadLocked(conversationID string) {
	rollback, ok := UnreadRollbackCursor(conversationID, e.tasks, e.surfaces)
	if !ok {
		return
	}
	e.readCursors[conversationID] = rollback
	_ = e.store.SaveReadCursors(e.readCursors)
	e.broadcastReadCursorsLocked()
}

func (e *Engine) markConversationReadToLatestLocked(conversationID string) {
	now := e.clock().UTC()
	if latest, ok := LatestUnreadEventDate(conversationID, e.tasks, e.surfaces); ok {
		target := latest
		if cur, exists := e.readCursors[conversationID]; exists && cur.After(target) {
			target = cur
		}
		e.markReadLocked(conversationID, target)
		return
	}
	if _, exists := e.readCursors[conversationID]; !exists {
		e.markReadLocked(conversationID, EmptyConversationInitialCursor(now))
	}
}

func (e *Engine) arrangeRailLocked(order []string, pinned []string) {
	if order == nil {
		order = []string{}
	}
	rank := make(map[string]int, len(order))
	for i, id := range order {
		if _, ok := rank[id]; !ok {
			rank[id] = i
		}
	}
	e.railOrder = append([]string{}, order...)
	e.broadcastLocked(protocol.EventRailOrder, protocol.RailOrderEventData{RailOrder: e.railOrder})

	var pinnedSet map[string]bool
	if pinned != nil {
		pinnedSet = make(map[string]bool, len(pinned))
		for _, id := range pinned {
			pinnedSet[id] = true
		}
	}

	reordered := append([]protocol.Bot{}, e.bots...)
	if pinnedSet != nil {
		for i := range reordered {
			reordered[i].IsPinned = pinnedSet[reordered[i].ID]
		}
	}
	sort.SliceStable(reordered, func(i, j int) bool {
		ri, okI := rank[reordered[i].ID]
		if !okI {
			ri = len(order) + i
		}
		rj, okJ := rank[reordered[j].ID]
		if !okJ {
			rj = len(order) + j
		}
		return ri < rj
	})
	if !reflect.DeepEqual(e.bots, reordered) {
		e.bots = reordered
		_ = e.store.SaveBots(e.bots)
		e.broadcastLocked(protocol.EventBots, protocol.BotsEventData{Bots: e.bots})
	}
	if pinnedSet != nil {
		updatedGroups := append([]protocol.BotGroup{}, e.groups...)
		for i := range updatedGroups {
			updatedGroups[i].IsPinned = pinnedSet[updatedGroups[i].ID]
		}
		if !reflect.DeepEqual(e.groups, updatedGroups) {
			e.groups = updatedGroups
			for _, g := range e.groups {
				_ = e.store.UpsertGroup(g)
			}
			e.broadcastLocked(protocol.EventGroups, protocol.GroupsEventData{Groups: e.groups})
		}
	}
	_ = e.store.ArrangeConversations(order)
}

// --- 远程文件分块读写 ---

func (e *Engine) handleReadFile(params protocol.ReadFileParams) protocol.EngineReply {
	f, err := os.Open(params.Path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.ErrorReply(protocol.ErrCodeNotFound, fmt.Sprintf("文件不存在：%s", params.Path))
		}
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	if info.IsDir() {
		return protocol.ErrorReply(protocol.ErrCodeInvalidParams, "不支持读取目录")
	}
	totalSize := int(info.Size())
	offset := params.Offset
	if offset < 0 {
		offset = 0
	}
	if offset > totalSize {
		offset = totalSize
	}
	length := params.Length
	if length < 0 {
		length = 0
	}
	if length > protocol.FileChunkSize {
		length = protocol.FileChunkSize
	}
	if length == 0 || offset == totalSize {
		return protocol.FileChunkReply([]byte{}, totalSize)
	}
	buf := make([]byte, min(length, totalSize-offset))
	n, err := f.ReadAt(buf, int64(offset))
	if err != nil && !errors.Is(err, io.EOF) {
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	return protocol.FileChunkReply(buf[:n], totalSize)
}

func (e *Engine) handleUploadFile(params protocol.UploadFileParams) protocol.EngineReply {
	safeID := sanitizeUploadID(params.UploadID)
	normalizedName := strings.ReplaceAll(params.Name, "\\", "/")
	safeName := filepath.Base(normalizedName)
	if safeID == "" || safeName == "" || safeName == "." || safeName == ".." || safeName == "/" || params.Offset < 0 {
		return protocol.ErrorReply(protocol.ErrCodeInvalidParams, "上传文件名不合法")
	}

	dir := filepath.Join(e.store.UploadsDir(), safeID)
	filePath := filepath.Join(dir, safeName)
	if params.Offset == 0 {
		if err := os.MkdirAll(dir, uploadDirPerm); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		f, err := os.OpenFile(filePath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, uploadFilePerm)
		if err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		if len(params.Data) > 0 {
			if _, err := f.WriteAt(params.Data, 0); err != nil {
				_ = f.Close()
				return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
			}
		}
		if err := f.Close(); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
	} else {
		f, err := os.OpenFile(filePath, os.O_WRONLY, uploadFilePerm)
		if err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		if len(params.Data) > 0 {
			if _, err := f.WriteAt(params.Data, int64(params.Offset)); err != nil {
				_ = f.Close()
				return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
			}
		}
		if err := f.Close(); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
	}

	if params.IsLast {
		return protocol.TextReply(filePath)
	}
	return protocol.OKReply()
}

func sanitizeUploadID(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if unicode.IsLetter(r) || unicode.IsNumber(r) || r == '-' {
			b.WriteRune(r)
		}
	}
	return b.String()
}
