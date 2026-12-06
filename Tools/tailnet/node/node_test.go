package node

import (
	"bufio"
	"context"
	"net"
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
