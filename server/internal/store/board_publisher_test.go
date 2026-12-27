package store

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func pad3(i int) string { return fmt.Sprintf("%03d", i) }

func seedBoardPublisherEvents(t *testing.T, st *SQLStore, boardKey string, count int) []string {
	t.Helper()
	for i := 1; i <= count; i++ {
		entry, inserted, err := st.AppendBoardEntry(boardKey, BoardEntry{
			Kind: BoardEntryKindNote, TaskID: "task", FromName: "Lead",
			Text: "entry-" + pad3(i), DedupKey: "note:" + pad3(i),
		})
		if err != nil || !inserted || entry.Seq != i {
			t.Fatalf("追加事件失败: entry=%+v inserted=%v err=%v", entry, inserted, err)
		}
	}
	lines, err := st.readDB.Query(`SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, boardKey)
	if err != nil {
		t.Fatal(err)
	}
	defer lines.Close()
	out := make([]string, 0)
	for lines.Next() {
		var line string
		if err := lines.Scan(&line); err != nil {
			t.Fatal(err)
		}
		out = append(out, line)
	}
	return out
}

func expectedBoardContent(lines []string) string {
	var buf strings.Builder
	for _, line := range lines {
		buf.WriteString(line)
		buf.WriteByte('\n')
	}
	return buf.String()
}

func listBoardTmpFiles(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".board-") && strings.HasSuffix(e.Name(), ".tmp") {
			out = append(out, e.Name())
		}
	}
	return out
}

func TestBoardPublisherPublishReconcileShortWriteAndMiddleCorruption(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	boardKey := "prj-publish"
	lines := seedBoardPublisherEvents(t, st, boardKey, 4)
	expected := expectedBoardContent(lines)
	path := st.BoardFilePath(boardKey)

	// 1. 首次 Publish：文件缺失，从 board_events 原子重建
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatalf("Publish 失败: %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != expected {
		t.Fatalf("首次发布内容不符: err=%v content=%s", err, got)
	}
	if tmp := listBoardTmpFiles(t, filepath.Dir(path)); len(tmp) != 0 {
		t.Fatalf("不应残留临时文件: %v", tmp)
	}

	// 2. 追加短写（末行半截）：Reconcile 应完整原子重建
	if err := os.WriteFile(path, []byte(expected[:len(expected)-8]), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatalf("短写后 Reconcile 失败: %v", err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("短写后未完整重建: %s", got)
	}

	// 3. 整行缺失（前缀）：Publish 只追加缺失事件
	lineCount := len(lines)
	prefix := expectedBoardContent(lines[:lineCount-1])
	if err := os.WriteFile(path, []byte(prefix), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatalf("前缀缺失 Publish 失败: %v", err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("前缀缺失未正确追加: %s", got)
	}

	// 4. 同尾号中段损坏：保持行数、尾行 seq 不变，仅篡改中间行内容
	corruptedLines := append([]string(nil), lines...)
	corruptedLines[1] = strings.Replace(corruptedLines[1], "entry-002", "tamper-02", 1)
	if corruptedLines[1] == lines[1] {
		t.Fatalf("测试构造失败：未替换中间行")
	}
	if err := os.WriteFile(path, []byte(expectedBoardContent(corruptedLines)), 0o644); err != nil {
		t.Fatal(err)
	}
	// 尾行 seq 仍与数据库一致
	tailSeq := 0
	if err := st.readDB.QueryRow(`SELECT MAX(seq) FROM board_events WHERE board_key=?`, boardKey).Scan(&tailSeq); err != nil || tailSeq != lineCount {
		t.Fatalf("测试前置尾号异常: %d err=%v", tailSeq, err)
	}
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatalf("同尾号中段损坏后 Publish 失败: %v", err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("同尾号中段损坏未被检出并原子重建:\n got=%s\nwant=%s", got, expected)
	}
	if bytes.Contains(got, []byte("tamper-02")) {
		t.Fatalf("损坏内容仍残留在 board.jsonl")
	}

	// 5. 文件丢失重建
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatal(err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("文件丢失未重建")
	}
}

func TestBoardPublisherConcurrentRebuildReadersAlwaysComplete(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	boardKey := "prj-concurrent"
	lines := seedBoardPublisherEvents(t, st, boardKey, 6)
	expected := []byte(expectedBoardContent(lines))
	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatal(err)
	}
	path := st.BoardFilePath(boardKey)

	stop := make(chan struct{})
	errCh := make(chan error, 16)
	var wg sync.WaitGroup
	for r := 0; r < 6; r++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				select {
				case <-stop:
					return
				default:
				}
				data, err := os.ReadFile(path)
				if err != nil {
					errCh <- err
					return
				}
				if !bytes.Equal(data, expected) {
					errCh <- &contentMismatchError{got: string(data), want: string(expected)}
					return
				}
				if len(data) == 0 || data[len(data)-1] != '\n' {
					errCh <- &contentMismatchError{got: string(data), want: "以换行结尾"}
					return
				}
				for _, raw := range bytes.Split(bytes.TrimSuffix(data, []byte{'\n'}), []byte{'\n'}) {
					var entry BoardEntry
					if err := json.Unmarshal(raw, &entry); err != nil {
						errCh <- err
						return
					}
				}
			}
		}()
	}
	var writers sync.WaitGroup
	for w := 0; w < 4; w++ {
		writers.Add(1)
		go func() {
			defer writers.Done()
			for i := 0; i < 60; i++ {
				if err := st.PublishBoard(boardKey); err != nil {
					errCh <- err
					return
				}
			}
		}()
	}
	writers.Wait()
	close(stop)
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("并发重建读取失败: %v", err)
	}
	if tmp := listBoardTmpFiles(t, filepath.Dir(path)); len(tmp) != 0 {
		t.Fatalf("并发重建后不应残留临时文件: %v", tmp)
	}
}

type contentMismatchError struct {
	got, want string
}

func (e *contentMismatchError) Error() string {
	return "board.jsonl 内容不一致: got=" + e.got + " want=" + e.want
}

func TestOpenDoesNotSyncBoardsAndSyncAllBoardsRebuilds(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root)
	if err != nil {
		t.Fatal(err)
	}
	boardKey := "prj-cli-no-rebuild"
	lines := seedBoardPublisherEvents(t, st, boardKey, 3)
	expected := expectedBoardContent(lines)

	if err := st.PublishBoard(boardKey); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "projects", boardKey, BoardEntriesFileName)
	corrupt := "corrupted-content\n"
	if err := os.WriteFile(path, []byte(corrupt), 0o644); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(root)
	if err != nil {
		t.Fatalf("普通打开失败: %v", err)
	}
	_ = reopened.Close()
	got, _ := os.ReadFile(path)
	if string(got) != corrupt {
		t.Fatalf("Open 本身不得重建 board.jsonl: got=%s", got)
	}
	serverStore, err := Open(root)
	if err != nil {
		t.Fatalf("server 打开失败: %v", err)
	}
	defer serverStore.Close()
	if err := serverStore.SyncAllBoards(); err != nil {
		t.Fatalf("SyncAllBoards 失败: %v", err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("SyncAllBoards 应重建 board.jsonl: got=%s", got)
	}
}

func TestBoardPublisherFiltersProjectDialogueEntries(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	projectKey := "prj-filter-visible"
	paths := st.BoardFilePath(projectKey)
	appendEntry := func(key string, entry BoardEntry) BoardEntry {
		t.Helper()
		res, inserted, err := st.AppendBoardEntry(key, entry)
		if err != nil || !inserted {
			t.Fatalf("追加看板事件失败: res=%+v inserted=%v err=%v", res, inserted, err)
		}
		return res
	}
	// seq 1..6：root、无目标 reply 应被过滤；dispatch、有目标 reply、note、subagent 保留
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindRoot, TaskID: "t1", FromBotID: protocol.BoardUserActorID, FromName: "用户", TargetBotID: "bot-a", Text: "用户原话", DedupKey: "p:1"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindReply, TaskID: "t2", FromBotID: "bot-a", FromName: "A", TargetBotID: "  ", Text: "面向用户回复", DedupKey: "p:2"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindDispatch, TaskID: "t3", FromBotID: "bot-a", FromName: "A", TargetBotID: "bot-b", TargetName: "B", Text: "派单", DedupKey: "p:3"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindReply, TaskID: "t4", FromBotID: "bot-b", FromName: "B", TargetBotID: "bot-a", TargetName: "A", Text: "跨Bot回传", DedupKey: "p:4"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindNote, TaskID: "t5", FromBotID: "bot-a", FromName: "A", Text: "协作要点", DedupKey: "p:5"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindSubagent, TaskID: "t6", FromName: "Subagent/sub-1", TargetBotID: "bot-a", TargetName: "A", Text: "子代理汇报", DedupKey: "p:6"})

	readPublished := func(path string) []BoardEntry {
		t.Helper()
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("读取发布文件失败: %v", err)
		}
		out := make([]BoardEntry, 0)
		for _, raw := range bytes.Split(bytes.TrimSuffix(data, []byte{'\n'}), []byte{'\n'}) {
			if len(raw) == 0 {
				continue
			}
			var entry BoardEntry
			if err := json.Unmarshal(raw, &entry); err != nil {
				t.Fatalf("发布行解析失败: %v", err)
			}
			out = append(out, entry)
		}
		return out
	}

	// 全量发布：过滤历史 root 与无目标 reply，保留协作事件且原始 seq 不变
	if err := st.PublishBoard(projectKey); err != nil {
		t.Fatalf("首次发布失败: %v", err)
	}
	published := readPublished(paths)
	if len(published) != 4 {
		t.Fatalf("项目看板派生文件应仅保留 4 条协作事件，实际 %d: %+v", len(published), published)
	}
	wantSeqs := []int{3, 4, 5, 6}
	for i, entry := range published {
		if entry.Seq != wantSeqs[i] {
			t.Fatalf("发布条目第 %d 条 seq 不符: got=%d want=%d", i, entry.Seq, wantSeqs[i])
		}
		if entry.Kind == BoardEntryKindRoot || (entry.Kind == BoardEntryKindReply && strings.TrimSpace(entry.TargetBotID) == "") {
			t.Fatalf("发布文件不应包含历史用户对话条目: %+v", entry)
		}
	}
	var dbSeqs []int
	rows, err := st.readDB.Query(`SELECT seq FROM board_events WHERE board_key=? ORDER BY seq ASC`, projectKey)
	if err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
		var seq int
		if err := rows.Scan(&seq); err != nil {
			t.Fatal(err)
		}
		dbSeqs = append(dbSeqs, seq)
	}
	_ = rows.Close()
	if len(dbSeqs) != 6 || dbSeqs[0] != 1 || dbSeqs[5] != 6 {
		t.Fatalf("SQLite 原始 board_events 不应被改动: %v", dbSeqs)
	}

	// 增量发布：新增历史 root 不导出，新增协作 note 正常导出且 seq 连续语义不变
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindRoot, TaskID: "t7", FromBotID: protocol.BoardUserActorID, FromName: "用户", Text: "后补用户原话", DedupKey: "p:7"})
	appendEntry(projectKey, BoardEntry{Kind: BoardEntryKindNote, TaskID: "t8", FromBotID: "bot-b", FromName: "B", Text: "新增协作要点", DedupKey: "p:8"})
	if err := st.PublishBoard(projectKey); err != nil {
		t.Fatalf("增量发布失败: %v", err)
	}
	published = readPublished(paths)
	if len(published) != 5 {
		t.Fatalf("增量发布后应保留 5 条可见事件，实际 %d: %+v", len(published), published)
	}
	if published[4].Seq != 8 || published[4].Text != "新增协作要点" {
		t.Fatalf("增量发布应保留原 seq 与内容: %+v", published[4])
	}
	for _, entry := range published {
		if entry.Kind == BoardEntryKindRoot {
			t.Fatalf("增量发布仍不应包含 root: %+v", entry)
		}
	}

	// 启动全量同步/重建：损坏文件经 SyncAllBoards 重建后仍按同一规则过滤
	if err := os.WriteFile(paths, []byte("corrupted\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := st.SyncAllBoards(); err != nil {
		t.Fatalf("SyncAllBoards 失败: %v", err)
	}
	rebuilt := readPublished(paths)
	if len(rebuilt) != 5 || rebuilt[4].Seq != 8 {
		t.Fatalf("SyncAllBoards 重建结果应保持过滤规则: %+v", rebuilt)
	}

	// 非项目协作树看板保持原样，不做项目过滤
	rootKey := "task-root-board"
	appendEntry(rootKey, BoardEntry{Kind: BoardEntryKindRoot, TaskID: "rt1", FromName: "用户", Text: "单聊根任务原话", DedupKey: "r:1"})
	appendEntry(rootKey, BoardEntry{Kind: BoardEntryKindReply, TaskID: "rt2", FromBotID: "bot-a", FromName: "A", Text: "单聊回复", DedupKey: "r:2"})
	if err := st.PublishBoard(rootKey); err != nil {
		t.Fatalf("非项目看板发布失败: %v", err)
	}
	rootPublished := readPublished(st.BoardFilePath(rootKey))
	if len(rootPublished) != 2 || rootPublished[0].Kind != BoardEntryKindRoot || rootPublished[1].Text != "单聊回复" {
		t.Fatalf("非项目看板发布不应过滤: %+v", rootPublished)
	}
}
