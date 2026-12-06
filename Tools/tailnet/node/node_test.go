package node

import (
	"bufio"
	"context"
	"net"
	"strconv"
	"testing"
)

// 回环转发口：连进来的数据经 dial 到达目标，目标的回复原样送回
func TestServeLoopbackForwardsToTarget(t *testing.T) {
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	go func() {
		conn, err := target.Accept()
		if err != nil {
			return
		}
		line, _ := bufio.NewReader(conn).ReadString('\n')
		conn.Write([]byte("echo " + line))
		conn.Close()
	}()

	var dialed string
	dial := func(ctx context.Context, network, address string) (net.Conn, error) {
		dialed = address
		return (&net.Dialer{}).DialContext(ctx, network, address)
	}
	ln, err := ServeLoopback(dial, target.Addr().String(), false)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.Write([]byte("hi\n"))
	reply, _ := bufio.NewReader(conn).ReadString('\n')
	if reply != "echo hi\n" {
		t.Fatalf("回复不对：%q", reply)
	}
	if dialed != target.Addr().String() {
		t.Fatalf("没有经 dial 连目标：%q", dialed)
	}
}

// 回到前台重置转发口后，同一目标拿到的是新开的、能连上的转发口（锁屏挂起后旧转发口会失效）
func TestLoopbackProxiesResetOpensFreshPort(t *testing.T) {
	dial := func(ctx context.Context, network, address string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, address)
	}
	var proxies LoopbackProxies
	defer proxies.Reset()
	first, err := proxies.Port(dial, "127.0.0.1:1", false)
	if err != nil {
		t.Fatal(err)
	}
	if again, _ := proxies.Port(dial, "127.0.0.1:1", false); again != first {
		t.Fatalf("同一目标应复用转发口：%d != %d", again, first)
	}
	proxies.Reset()
	if conn, err := net.Dial("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(first))); err == nil {
		conn.Close()
		t.Fatal("重置后旧转发口应已关闭")
	}
	fresh, err := proxies.Port(dial, "127.0.0.1:1", false)
	if err != nil {
		t.Fatal(err)
	}
	conn, err := net.Dial("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(fresh)))
	if err != nil {
		t.Fatalf("新转发口连不上：%v", err)
	}
	conn.Close()
}
