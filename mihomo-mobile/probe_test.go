package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"testing"
	"time"
)

// socks5Connect 做一次带用户名密码的 SOCKS5 握手，cmd 1 = CONNECT、3 = UDP ASSOCIATE。返回连接与请求应答码。
func socks5Connect(t *testing.T, port int, user, pass string, cmd byte, host string, dport int) (net.Conn, byte, error) {
	t.Helper()
	c, err := net.DialTimeout("tcp", "127.0.0.1:"+strconv.Itoa(port), 2*time.Second)
	if err != nil {
		return nil, 0, err
	}
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Write([]byte{5, 1, 2}); err != nil {
		return c, 0, err
	}
	var m [2]byte
	if _, err := io.ReadFull(c, m[:]); err != nil {
		return c, 0, err
	}
	if m[1] != 2 {
		t.Fatalf("method = %d, want 2", m[1])
	}
	auth := append([]byte{1, byte(len(user))}, user...)
	auth = append(auth, byte(len(pass)))
	auth = append(auth, pass...)
	if _, err := c.Write(auth); err != nil {
		return c, 0, err
	}
	if _, err := io.ReadFull(c, m[:]); err != nil {
		return c, 0, err
	}
	if m[1] != 0 {
		return c, 0xff, nil // 认证失败
	}
	req := []byte{5, cmd, 0, 3, byte(len(host))}
	req = append(req, host...)
	req = binary.BigEndian.AppendUint16(req, uint16(dport))
	if _, err := c.Write(req); err != nil {
		return c, 0, err
	}
	var rep [10]byte
	if _, err := io.ReadFull(c, rep[:]); err != nil {
		return c, 0, err
	}
	_ = c.SetDeadline(time.Time{})
	return c, rep[1], nil
}

func echoServer(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

const directDef = `[{"name":"1f","type":"direct"}]`

func TestProbeListenerConnectAuthAndClose(t *testing.T) {
	echo := echoServer(t)
	info, err := probeOpen(directDef, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if info.ID == "" || info.Port == 0 || len(info.User) != 24 || len(info.Pass) != 32 {
		t.Fatalf("bad info %+v", info)
	}

	// 正确凭据 + CONNECT（域名形式，由出站解析）：经 direct 出站到回显服务
	c, code, err := socks5Connect(t, info.Port, info.User, info.Pass, 1, "localhost", echo)
	if err != nil || code != 0 {
		t.Fatalf("connect: code=%d err=%v", code, err)
	}
	msg := []byte("zephyr-unlock")
	if _, err := c.Write(msg); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(msg))
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, msg) {
		t.Fatalf("echo got %q err %v", got, err)
	}

	// 错误密码：认证失败
	bad, code, err := socks5Connect(t, info.Port, info.User, "wrong", 1, "localhost", echo)
	if err != nil || code != 0xff {
		t.Fatalf("bad pass: code=%d err=%v", code, err)
	}
	bad.Close()

	// UDP ASSOCIATE：不支持（0x07）
	u, code, err := socks5Connect(t, info.Port, info.User, info.Pass, 3, "localhost", echo)
	if err != nil || code != socksCmdNotSupport {
		t.Fatalf("udp associate: code=%d err=%v", code, err)
	}
	u.Close()

	// 关闭：已建立的连接一并断开，端口不再接受，重复关闭返回 false
	if !probeClose(info.ID) {
		t.Fatal("close returned false")
	}
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Fatal("tunnel still open after close")
	}
	c.Close()
	if probeClose(info.ID) {
		t.Fatal("second close returned true")
	}
	if cc, err := net.DialTimeout("tcp", "127.0.0.1:"+strconv.Itoa(info.Port), time.Second); err == nil {
		cc.Close()
		t.Fatal("listener still accepting after close")
	}
}

func TestProbeListenerIdleClose(t *testing.T) {
	info, err := probeOpen(`{"name":"2a","type":"direct"}`, 100*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		probesMu.Lock()
		_, open := probes[info.ID]
		probesMu.Unlock()
		if !open {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("idle listener not closed")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if probeClose(info.ID) {
		t.Fatal("idle-closed listener still closable")
	}
}

func TestProbeListenerRejectsBadDefinitions(t *testing.T) {
	for _, def := range []string{``, `[]`, `[{"name":"a","type":"direct"},{"name":"b","type":"direct"}]`, `{"name":"x","type":"no-such-type"}`} {
		if info, err := probeOpen(def, 0); err == nil {
			probeClose(info.ID)
			t.Fatalf("def %q accepted", def)
		}
	}
}
