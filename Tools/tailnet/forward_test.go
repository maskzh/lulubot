package main

import (
	"net"
	"testing"
	"time"
)

// 客户端断开后，转发必须同时关掉到 server 的连接，否则 server 上留下幽灵客户端
func TestForwardClosesUpstreamWhenClientCloses(t *testing.T) {
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	upstreamClosed := make(chan struct{})
	go func() {
		conn, err := target.Accept()
		if err != nil {
			return
		}
		// 像 WebSocket server 一样一直等对端数据，读到 EOF 说明转发关掉了这一头
		buf := make([]byte, 64)
		for {
			if _, err := conn.Read(buf); err != nil {
				close(upstreamClosed)
				return
			}
		}
	}()

	client, local := net.Pipe()
	done := make(chan struct{})
	go func() {
		forward(local, target.Addr().String())
		close(done)
	}()
	client.Write([]byte("hi"))
	client.Close()

	select {
	case <-upstreamClosed:
	case <-time.After(2 * time.Second):
		t.Fatal("客户端断开后到 server 的连接没有关闭")
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("转发没有结束")
	}
}
