package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/maskzh/lulubot/server/internal/engine"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func TestP0LocalBotImportRejectsWhileServerHoldsInstanceLock(t *testing.T) {
	root := t.TempDir()
	lock, err := transport.AcquireInstanceLock(socketPathForHome(root))
	if err != nil {
		t.Fatalf("获取实例锁失败: %v", err)
	}
	var stdout, stderr bytes.Buffer
	code := runBot([]string{"import", filepath.Join(root, "archive.tar.gz"), "--home", root}, &stdout, &stderr)
	if code == exitCodeOK {
		t.Fatal("server 持有实例锁时本地 bot import 必须拒绝")
	}
	msg := stderr.String()
	if !strings.Contains(msg, "在运行") || !strings.Contains(msg, "--server") {
		t.Fatalf("拒绝提示应说明实例运行中并引导 --server: %s", msg)
	}
	if _, err := os.Stat(filepath.Join(root, "state", store.SQLiteDBFileName)); !os.IsNotExist(err) {
		t.Fatalf("实例锁被占用时不得打开/创建数据库: %v", err)
	}
	if err := lock.Close(); err != nil {
		t.Fatalf("释放实例锁失败: %v", err)
	}
	stdout.Reset()
	stderr.Reset()
	code = runBot([]string{"import", filepath.Join(root, "archive.tar.gz"), "--home", root}, &stdout, &stderr)
	if code == exitCodeOK {
		t.Fatal("归档不存在时 import 仍应失败")
	}
	if strings.Contains(stderr.String(), "在运行") {
		t.Fatalf("释放实例锁后不应再报实例运行中: %s", stderr.String())
	}
}

func TestP1ServerOnStopClosesStoreWhileLockHeld(t *testing.T) {
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开存储失败: %v", err)
	}
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	runner := &cliFakeRunner{}
	eng := engine.New(st, engine.Options{
		Build: "on-stop-test", HomeDirectory: root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "on-stop-session"}),
		DisableEventFollower: true, DisableScheduleLoop: true,
		Secrets: secrets.New(secrets.NewMemoryStore(nil), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	sockDir, err := os.MkdirTemp("/tmp", "lulu-ostop-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(sockDir)
	sock := filepath.Join(sockDir, "s.sock")
	lock, err := transport.AcquireInstanceLock(sock)
	if err != nil {
		t.Fatalf("获取实例锁失败: %v", err)
	}
	var lockHeldDuringStop atomic.Bool
	stopFn := makeServerOnStop(eng, st, func(string, ...any) {})
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath: sock, Build: "on-stop-test", Handler: eng, InstanceLock: lock,
		OnStop: func(reason transport.StopReason) {
			if _, err := transport.AcquireInstanceLock(sock); err != nil {
				lockHeldDuringStop.Store(true)
			}
			stopFn(reason)
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动服务失败: %v", err)
	}
	srv.Close()
	if !lockHeldDuringStop.Load() {
		t.Fatal("OnStop 执行期间必须仍持有实例锁")
	}
	if _, _, err := st.LoadTasksWithSeq(); err == nil {
		t.Fatal("OnStop 返回前必须先关闭存储")
	}
	next, err := transport.AcquireInstanceLock(sock)
	if err != nil {
		t.Fatalf("Server.Close 后应释放实例锁: %v", err)
	}
	_ = next.Close()
}
