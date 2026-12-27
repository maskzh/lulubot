package store

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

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
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pub := NewBoardPublisher(st)
	boardKey := "prj-publish"
	lines := seedBoardPublisherEvents(t, st, boardKey, 4)
	expected := expectedBoardContent(lines)
	path := st.BoardFilePath(boardKey)

	// 1. 首次 Publish：文件缺失，从 board_events 原子重建
	if err := pub.Publish(boardKey); err != nil {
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
	if err := pub.Reconcile(boardKey); err != nil {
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
	if err := pub.Publish(boardKey); err != nil {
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
	if err := pub.Publish(boardKey); err != nil {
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
	if err := pub.Reconcile(boardKey); err != nil {
		t.Fatal(err)
	}
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("文件丢失未重建")
	}
}

func TestBoardPublisherConcurrentRebuildReadersAlwaysComplete(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pub := NewBoardPublisher(st)
	boardKey := "prj-concurrent"
	lines := seedBoardPublisherEvents(t, st, boardKey, 6)
	expected := []byte(expectedBoardContent(lines))
	if err := pub.Reconcile(boardKey); err != nil {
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
				if err := pub.Rebuild(boardKey); err != nil {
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

func TestOpenCLINeverRebuildsBoardFile(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatal(err)
	}
	boardKey := "prj-cli-no-rebuild"
	lines := seedBoardPublisherEvents(t, st, boardKey, 3)
	expected := expectedBoardContent(lines)
	pub := NewBoardPublisher(st)
	if err := pub.Reconcile(boardKey); err != nil {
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
	cliStore, err := Open(root, OpenOptions{Mode: OpenModeCLI})
	if err != nil {
		t.Fatalf("CLI 打开失败: %v", err)
	}
	_ = cliStore.Close()
	got, _ := os.ReadFile(path)
	if string(got) != corrupt {
		t.Fatalf("CLI 模式绝不得重建 board.jsonl: got=%s", got)
	}
	serverStore, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("server 打开失败: %v", err)
	}
	defer serverStore.Close()
	got, _ = os.ReadFile(path)
	if string(got) != expected {
		t.Fatalf("server 模式应对账并重建 board.jsonl: got=%s", got)
	}
}
