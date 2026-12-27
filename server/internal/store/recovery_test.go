package store

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

const (
	// childEnvMode 子进程测试模式环境变量名（open / loop_write）。
	childEnvMode = "LULUBOT_TEST_OPEN_CHILD"
	// childEnvRoot 子进程测试数据目录环境变量名。
	childEnvRoot = "LULUBOT_TEST_OPEN_ROOT"
	// childEnvStage 子进程故障注入阶段环境变量名。
	childEnvStage = "LULUBOT_TEST_OPEN_STAGE"
	// childReadyPrefix 子进程就绪行前缀。
	childReadyPrefix = "FAULT:"
)

// TestOpenFaultChild 子进程测试入口：按环境变量在关键落盘点阻塞或循环写库，等待父进程 kill -9。
func TestOpenFaultChild(t *testing.T) {
	mode := os.Getenv(childEnvMode)
	if mode == "" {
		t.Skip("仅作为子进程被调用")
	}
	root := os.Getenv(childEnvRoot)
	switch mode {
	case "open":
		stage := os.Getenv(childEnvStage)
		openFaultHook = func(s, detail string) {
			if s == stage {
				fmt.Printf("%s%s:%s\n", childReadyPrefix, s, detail)
				_ = os.Stdout.Sync()
				select {}
			}
		}
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			fmt.Printf("ERR:%v\n", err)
			_ = os.Stdout.Sync()
			return
		}
		_ = st.Close()
	case "loop_write":
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			fmt.Printf("ERR:%v\n", err)
			_ = os.Stdout.Sync()
			return
		}
		now := protocol.NowTimestamp()
		if err := st.UpsertBot(protocol.Bot{ID: "b-loop", Name: "Loop", AgentID: "codex",
			WorkspacePath: filepath.Join(root, "bots", "b-loop"), MemoryNamespace: "bot-loop", CreatedAt: now}); err != nil {
			fmt.Printf("ERR:%v\n", err)
			_ = os.Stdout.Sync()
			return
		}
		if err := st.UpsertThread(protocol.Thread{ID: "th-loop", BotID: "b-loop", Title: "Loop",
			Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
			RunDir: filepath.Join(root, "bots", "b-loop"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: now, UpdatedAt: now, LastActiveAt: now}); err != nil {
			fmt.Printf("ERR:%v\n", err)
			_ = os.Stdout.Sync()
			return
		}
		for i := 0; ; i++ {
			task := protocol.DispatchTask{
				ID: fmt.Sprintf("loop-%05d", i), BotID: "b-loop", BotName: "Loop", ThreadID: "th-loop",
				Prompt: "loop-prompt", Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NowTimestamp(),
			}
			if err := st.UpsertTask(task); err != nil {
				fmt.Printf("ERR:%v\n", err)
				_ = os.Stdout.Sync()
				return
			}
			if _, _, err := st.AppendBoardEntry("prj-loop", BoardEntry{
				Kind: BoardEntryKindNote, TaskID: task.ID, FromName: "Loop",
				Text: fmt.Sprintf("loop-%d", i), DedupKey: fmt.Sprintf("loop:%d", i),
			}); err != nil {
				fmt.Printf("ERR:%v\n", err)
				_ = os.Stdout.Sync()
				return
			}
			if i == 0 {
				fmt.Printf("READY\n")
				_ = os.Stdout.Sync()
			}
		}
	}
}

// runChildUntilReady 启动子进程并等待就绪行，随后 kill -9 并返回就绪行详情。
func runChildUntilReady(t *testing.T, mode, root, stage string) string {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^TestOpenFaultChild$")
	cmd.Env = append(os.Environ(),
		childEnvMode+"="+mode,
		childEnvRoot+"="+root,
		childEnvStage+"="+stage,
	)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatalf("创建子进程管道失败: %v", err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatalf("启动子进程失败: %v", err)
	}
	type scanResult struct {
		line string
		err  error
	}
	lineCh := make(chan scanResult, 32)
	go func() {
		scanner := bufio.NewScanner(stdout)
		for scanner.Scan() {
			lineCh <- scanResult{line: scanner.Text()}
		}
		lineCh <- scanResult{err: scanner.Err()}
		close(lineCh)
	}()
	wantPrefix := childReadyPrefix + stage + ":"
	if mode == "loop_write" {
		wantPrefix = "READY"
	}
	timeout := time.NewTimer(20 * time.Second)
	defer timeout.Stop()
	for {
		select {
		case <-timeout.C:
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
			t.Fatalf("等待子进程就绪超时（mode=%s stage=%s stderr=%s）", mode, stage, stderr.String())
		case res, ok := <-lineCh:
			if !ok {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
				t.Fatalf("子进程提前退出（mode=%s stage=%s stderr=%s）", mode, stage, stderr.String())
			}
			if res.err != nil {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
				t.Fatalf("读取子进程输出失败: %v", res.err)
			}
			line := res.line
			if strings.HasPrefix(line, "ERR:") {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
				t.Fatalf("子进程报错: %s stderr=%s", line, stderr.String())
			}
			if strings.HasPrefix(line, wantPrefix) {
				if err := cmd.Process.Kill(); err != nil {
					t.Fatalf("kill -9 子进程失败: %v", err)
				}
				_ = cmd.Wait()
				if mode == "loop_write" {
					return ""
				}
				return strings.TrimPrefix(line, wantPrefix)
			}
		}
	}
}

func cleanupFilesForFixture() []string {
	return []string{
		"state/bots.json", "state/threads.json", "state/projects.json", "state/tasks.json",
		"state/surfaces.json", "state/schedules.json", "state/read-cursors.json",
		"bots/b1/history.jsonl", "threads/t1u/history.jsonl",
		"projects/prj-alpha/board-state.json", "bots/shared/task-root-1/board-state.json",
	}
}

func assertFixtureImportedData(t *testing.T, st *SQLStore) {
	t.Helper()
	if bots := st.LoadBots(); len(bots) != 2 {
		t.Fatalf("导入数据 Bot 应为 2: %+v", bots)
	}
	if tasks := st.LoadTasks(); len(tasks) != 2 {
		t.Fatalf("导入数据活跃任务应为 2: %+v", tasks)
	}
	entries, err := st.LoadBoardEntries("prj-alpha")
	if err != nil || len(entries) != 3 {
		t.Fatalf("导入数据项目看板事件应为 3: %+v err=%v", entries, err)
	}
}

func TestOpenKill9RecoveryAtAllPoints(t *testing.T) {
	t.Run("before_rename", func(t *testing.T) {
		root := buildLegacyImportFixture(t).root
		runChildUntilReady(t, "open", root, "before_rename")
		if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName)); !os.IsNotExist(err) {
			t.Fatalf("rename 前 kill -9 后正式库不应存在")
		}
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			t.Fatalf("rename 前中断后恢复 Open 失败: %v", err)
		}
		defer st.Close()
		assertFixtureImportedData(t, st)
		for _, suffix := range []string{"", "-wal", "-shm"} {
			if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix+suffix)); !os.IsNotExist(err) {
				t.Fatalf("恢复后不应残留 .importing%s", suffix)
			}
		}
		if stage, _, _ := stringMetaDB(st.writeDB, metaKeyCleanupStage); stage != cleanupStageDone {
			t.Fatalf("恢复后 cleanup_stage 应为 done，实际 %q", stage)
		}
	})

	t.Run("after_rename", func(t *testing.T) {
		root := buildLegacyImportFixture(t).root
		runChildUntilReady(t, "open", root, "after_rename")
		if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName)); err != nil {
			t.Fatalf("rename 后正式库应存在: %v", err)
		}
		if countBackupDirs(t, root) != 1 {
			t.Fatalf("首次导入应仅 1 份备份")
		}
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			t.Fatalf("rename 后中断恢复失败: %v", err)
		}
		defer st.Close()
		if countBackupDirs(t, root) != 1 {
			t.Fatalf("已 rename 后恢复不得重导（备份数应保持 1），实际 %d", countBackupDirs(t, root))
		}
		assertFixtureImportedData(t, st)
		for _, rel := range cleanupFilesForFixture() {
			if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); !os.IsNotExist(err) {
				t.Fatalf("恢复清理后旧文件 %s 应删除", rel)
			}
		}
		schemaRaw, _ := os.ReadFile(filepath.Join(root, "state", "schema.json"))
		var marker sqliteSchemaMarker
		if err := json.Unmarshal(schemaRaw, &marker); err != nil || marker.Version != 3 || marker.Storage != "sqlite" {
			t.Fatalf("恢复后 schema.json 应为 v3 sqlite: %s", schemaRaw)
		}
	})

	t.Run("cleanup_file_deleted", func(t *testing.T) {
		root := buildLegacyImportFixture(t).root
		deletedRel := runChildUntilReady(t, "open", root, "cleanup_file_deleted")
		if deletedRel == "" {
			t.Fatalf("未取得已删除文件路径")
		}
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(deletedRel))); !os.IsNotExist(err) {
			t.Fatalf("逐文件清理中断时 %s 应已删除", deletedRel)
		}
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			t.Fatalf("逐文件清理中断恢复失败: %v", err)
		}
		defer st.Close()
		if countBackupDirs(t, root) != 1 {
			t.Fatalf("清理中断恢复不得重导")
		}
		assertFixtureImportedData(t, st)
		for _, rel := range cleanupFilesForFixture() {
			if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); !os.IsNotExist(err) {
				t.Fatalf("恢复清理后旧文件 %s 应删除", rel)
			}
		}
		if stage, _, _ := stringMetaDB(st.writeDB, metaKeyCleanupStage); stage != cleanupStageDone {
			t.Fatalf("恢复后 cleanup_stage 应为 done，实际 %q", stage)
		}
	})

	for _, stage := range []string{"before_schema_write", "after_schema_write"} {
		stage := stage
		t.Run(stage, func(t *testing.T) {
			root := buildLegacyImportFixture(t).root
			runChildUntilReady(t, "open", root, stage)
			st, err := Open(root, OpenOptions{Mode: OpenModeServer})
			if err != nil {
				t.Fatalf("%s 中断恢复失败: %v", stage, err)
			}
			defer st.Close()
			if countBackupDirs(t, root) != 1 {
				t.Fatalf("%s 恢复不得重导", stage)
			}
			assertFixtureImportedData(t, st)
			schemaRaw, _ := os.ReadFile(filepath.Join(root, "state", "schema.json"))
			var marker sqliteSchemaMarker
			if err := json.Unmarshal(schemaRaw, &marker); err != nil || marker.Version != 3 || marker.Storage != "sqlite" {
				t.Fatalf("%s 恢复后 schema.json 应为 v3 sqlite: %s", stage, schemaRaw)
			}
			if stageMeta, _, _ := stringMetaDB(st.writeDB, metaKeyCleanupStage); stageMeta != cleanupStageDone {
				t.Fatalf("%s 恢复后 cleanup_stage 应为 done", stage)
			}
		})
	}

	t.Run("loop_write_kill9", func(t *testing.T) {
		root := t.TempDir()
		runChildUntilReady(t, "loop_write", root, "")
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			t.Fatalf("循环写库 kill -9 后 Open 恢复失败: %v", err)
		}
		defer st.Close()
		tasks := st.LoadTasks()
		if len(tasks) == 0 {
			t.Fatalf("循环写库 kill -9 后已提交任务应保留")
		}
		if _, err := st.LoadBoardState("prj-loop"); err != nil {
			t.Fatalf("看板状态读取失败: %v", err)
		}
		entries, err := st.LoadBoardEntries("prj-loop")
		if err != nil || len(entries) == 0 {
			t.Fatalf("看板事件应可读: len=%d err=%v", len(entries), err)
		}
	})
}

func setupPendingCleanupHome(t *testing.T) string {
	t.Helper()
	root := buildLegacyImportFixture(t).root
	runChildUntilReady(t, "open", root, "after_rename")
	return root
}

func TestCleanupConflictDetectionPreservesFilesAndRefusesStartup(t *testing.T) {
	t.Run("new_file", func(t *testing.T) {
		root := setupPendingCleanupHome(t)
		newFile := filepath.Join(root, "state", "extra-new.json")
		writeFileT(t, newFile, `{"x":1}`)
		botsBefore, _ := os.ReadFile(filepath.Join(root, "state", "bots.json"))
		if _, err := Open(root, OpenOptions{Mode: OpenModeServer}); err == nil || !strings.Contains(err.Error(), "新增文件") {
			t.Fatalf("新增文件应拒绝启动，实际 err=%v", err)
		}
		if _, err := os.Stat(newFile); err != nil {
			t.Fatalf("新增文件必须保留: %v", err)
		}
		botsAfter, _ := os.ReadFile(filepath.Join(root, "state", "bots.json"))
		if string(botsAfter) != string(botsBefore) {
			t.Fatalf("冲突时不得误删/改写旧文件")
		}
		if _, err := os.Stat(filepath.Join(root, "projects", "prj-alpha", "board-state.json")); err != nil {
			t.Fatalf("冲突时不得删除其他待清理文件: %v", err)
		}
	})

	t.Run("modified_file", func(t *testing.T) {
		root := setupPendingCleanupHome(t)
		botsPath := filepath.Join(root, "state", "bots.json")
		orig, err := os.ReadFile(botsPath)
		if err != nil {
			t.Fatal(err)
		}
		modified := append(append([]byte{}, orig...), ' ')
		if err := os.WriteFile(botsPath, modified, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := Open(root, OpenOptions{Mode: OpenModeServer}); err == nil || !strings.Contains(err.Error(), "变更") {
			t.Fatalf("sha256 变更文件应拒绝启动，实际 err=%v", err)
		}
		after, _ := os.ReadFile(botsPath)
		if string(after) != string(modified) {
			t.Fatalf("变更文件必须原样保留")
		}
		// 恢复原内容后可继续完成清理
		_, backupDir := readSingleManifest(t, root)
		if err := copyPath(filepath.Join(backupDir, "state", "bots.json"), botsPath); err != nil {
			t.Fatal(err)
		}
		st, err := Open(root, OpenOptions{Mode: OpenModeServer})
		if err != nil {
			t.Fatalf("恢复原文件后应可完成清理: %v", err)
		}
		_ = st.Close()
	})

	t.Run("reappeared_file", func(t *testing.T) {
		root := buildLegacyImportFixture(t).root
		deletedRel := runChildUntilReady(t, "open", root, "cleanup_file_deleted")
		if deletedRel == "" {
			t.Fatal("未取得已删除文件路径")
		}
		_, backupDir := readSingleManifest(t, root)
		reappearPath := filepath.Join(root, filepath.FromSlash(deletedRel))
		if err := copyPath(filepath.Join(backupDir, filepath.FromSlash(deletedRel)), reappearPath); err != nil {
			t.Fatalf("恢复重现文件失败: %v", err)
		}
		if _, err := Open(root, OpenOptions{Mode: OpenModeServer}); err == nil || !strings.Contains(err.Error(), "重现") {
			t.Fatalf("外部重现旧文件应拒绝启动，实际 err=%v", err)
		}
		if _, err := os.Stat(reappearPath); err != nil {
			t.Fatalf("重现文件必须保留: %v", err)
		}
		// 其他尚未删除的旧文件不得被误删
		remaining := 0
		for _, rel := range cleanupFilesForFixture() {
			if rel == deletedRel {
				continue
			}
			if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); err == nil {
				remaining++
			}
		}
		if remaining == 0 {
			t.Fatalf("冲突时不得继续删除其余旧文件")
		}
	})
}

func TestOpenRejectsOutOfBoundsAndSymlinkRunDir(t *testing.T) {
	t.Run("out_of_bounds", func(t *testing.T) {
		root := t.TempDir()
		external := t.TempDir()
		writeFileT(t, filepath.Join(root, "state", "schema.json"), `{"version":2}`)
		writeFileT(t, filepath.Join(root, "state", "bots.json"), `[{"id":"b1","name":"Lumi","agentId":"codex","workspacePath":"`+filepath.Join(root, "bots", "b1")+`","memoryNamespace":"m","createdAt":"2026-12-01T10:00:00Z"}]`)
		writeFileT(t, filepath.Join(root, "state", "threads.json"), `[{"id":"b1","botId":"b1","title":"Lumi","kind":"default","status":"open","runDir":"`+external+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z","lastActiveAt":"2026-12-01T10:00:00Z"}]`)
		if _, err := Open(root, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "越界") {
			t.Fatalf("越界 runDir 必须拒绝导入，实际 err=%v", err)
		}
		if _, err := os.Stat(filepath.Join(root, "state", "bots.json")); err != nil {
			t.Fatalf("拒绝导入时不得改动旧文件: %v", err)
		}
	})

	t.Run("symlink_run_dir", func(t *testing.T) {
		root := t.TempDir()
		external := t.TempDir()
		writeFileT(t, filepath.Join(root, "state", "schema.json"), `{"version":2}`)
		writeFileT(t, filepath.Join(root, "state", "bots.json"), `[{"id":"b1","name":"Lumi","agentId":"codex","workspacePath":"`+filepath.Join(root, "bots", "b1")+`","memoryNamespace":"m","createdAt":"2026-12-01T10:00:00Z"}]`)
		runDir := filepath.Join(root, "threads", "t1u")
		if err := os.MkdirAll(filepath.Dir(runDir), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(external, runDir); err != nil {
			t.Fatalf("创建软链失败: %v", err)
		}
		writeFileT(t, filepath.Join(root, "state", "threads.json"), `[{"id":"t1u","botId":"b1","title":"用户","kind":"user","status":"open","runDir":"`+runDir+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z","lastActiveAt":"2026-12-01T10:00:00Z"}]`)
		if _, err := Open(root, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "软链") {
			t.Fatalf("软链 runDir 必须拒绝导入，实际 err=%v", err)
		}
	})

	t.Run("symlink_history_file", func(t *testing.T) {
		root := t.TempDir()
		externalFile := filepath.Join(t.TempDir(), "history.jsonl")
		writeFileT(t, externalFile, "{}\n")
		runDir := filepath.Join(root, "threads", "t1u")
		if err := os.MkdirAll(runDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(externalFile, filepath.Join(runDir, HistoryFileName)); err != nil {
			t.Fatalf("创建软链失败: %v", err)
		}
		writeFileT(t, filepath.Join(root, "state", "schema.json"), `{"version":2}`)
		writeFileT(t, filepath.Join(root, "state", "bots.json"), `[{"id":"b1","name":"Lumi","agentId":"codex","workspacePath":"`+filepath.Join(root, "bots", "b1")+`","memoryNamespace":"m","createdAt":"2026-12-01T10:00:00Z"}]`)
		writeFileT(t, filepath.Join(root, "state", "threads.json"), `[{"id":"t1u","botId":"b1","title":"用户","kind":"user","status":"open","runDir":"`+runDir+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z","lastActiveAt":"2026-12-01T10:00:00Z"}]`)
		if _, err := Open(root, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "软链") {
			t.Fatalf("软链 history.jsonl 必须拒绝导入，实际 err=%v", err)
		}
	})
}
