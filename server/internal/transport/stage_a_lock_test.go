package transport

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestStageAStartFailureKeepsCallerPrelockAndReleasesOwnLock(t *testing.T) {
	dir := t.TempDir()
	sock := filepath.Join(dir, "s.sock")
	occupied, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()

	preLock, err := AcquireInstanceLock(sock)
	if err != nil {
		t.Fatal(err)
	}
	cfg := ServerConfig{
		SocketPath:   sock,
		ListenAddr:   occupied.Addr().String(),
		Build:        "lock-test",
		InstanceLock: preLock,
	}
	srv := NewServer(cfg)
	if err := srv.Start(); err == nil {
		t.Fatal("占用监听地址时 Start 应失败")
	}
	if next, err := AcquireInstanceLock(sock); err == nil {
		_ = next.Close()
		t.Fatal("Start 失败时不应提前释放调用方预持锁")
	}
	if _, err := os.Stat(sock); !os.IsNotExist(err) {
		t.Fatalf("Start 失败后应清理本次创建的 socket: %v", err)
	}
	_ = preLock.Close()
	if next, err := AcquireInstanceLock(sock); err != nil {
		t.Fatalf("调用方释放预持锁后应可重新获取: %v", err)
	} else {
		_ = next.Close()
	}

	srvOwn := NewServer(ServerConfig{SocketPath: sock, ListenAddr: occupied.Addr().String()})
	if err := srvOwn.Start(); err == nil {
		t.Fatal("占用监听地址时 Start 应失败")
	}
	if next, err := AcquireInstanceLock(sock); err != nil {
		t.Fatalf("Start 自行获取的锁应在失败时释放: %v", err)
	} else {
		_ = next.Close()
	}
}
