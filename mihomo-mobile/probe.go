package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strconv"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/constant"
)

// 解锁检测的单节点出站（契约 §24）：用一份代理定义（与 zm_url_test 同格式，core-mobile unlockProbeDefinition 给出）
// 临时建出站，在 127.0.0.1 随机端口起一个只做 CONNECT 的 SOCKS5 监听（随机用户名 / 密码，不支持 UDP / BIND），
// 每个连接经该出站 DialContext。不改运行配置、不依赖 zm_start；空闲超时自动关闭。
// App 侧的 Rust 探测（UnlockRunner）用 socks5h://user:pass@127.0.0.1:port 经它出站，域名在节点出口解析。

const (
	probeDefaultIdle  = 60 * time.Second
	probeMaxIdle      = 10 * time.Minute
	probeMaxListeners = 8
	probeMaxConns     = 64
	probeHandshake    = 10 * time.Second
	probeDialTimeout  = 15 * time.Second
)

type probeInfo struct {
	ID   string `json:"id"`
	Port int    `json:"port"`
	User string `json:"user"`
	Pass string `json:"pass"`
}

type probeListener struct {
	info  probeInfo
	ln    net.Listener
	proxy constant.Proxy
	idle  time.Duration

	mu      sync.Mutex
	conns   map[net.Conn]struct{}
	lastUse time.Time
	closed  bool
	done    chan struct{}
}

var (
	probesMu sync.Mutex
	probes   = map[string]*probeListener{}
)

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// 接受单个对象或只含一项的数组（unlockProbeDefinition 返回后者）。
func parseProbeDef(proxyJSON string) (map[string]any, error) {
	var one map[string]any
	if err := json.Unmarshal([]byte(proxyJSON), &one); err == nil && one != nil {
		return one, nil
	}
	var many []map[string]any
	if err := json.Unmarshal([]byte(proxyJSON), &many); err != nil {
		return nil, err
	}
	if len(many) != 1 {
		return nil, errors.New("expected exactly one proxy definition")
	}
	return many[0], nil
}

func probeOpen(proxyJSON string, idle time.Duration) (probeInfo, error) {
	def, err := parseProbeDef(proxyJSON)
	if err != nil {
		return probeInfo{}, err
	}
	if idle <= 0 {
		idle = probeDefaultIdle
	}
	if idle > probeMaxIdle {
		idle = probeMaxIdle
	}
	probesMu.Lock()
	n := len(probes)
	probesMu.Unlock()
	if n >= probeMaxListeners {
		return probeInfo{}, errors.New("too many probe listeners")
	}
	p, err := adapter.ParseProxy(def)
	if err != nil {
		return probeInfo{}, err
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		_ = p.Close()
		return probeInfo{}, err
	}
	l := &probeListener{
		info:    probeInfo{ID: randHex(8), Port: ln.Addr().(*net.TCPAddr).Port, User: randHex(12), Pass: randHex(16)},
		ln:      ln,
		proxy:   p,
		idle:    idle,
		conns:   map[net.Conn]struct{}{},
		lastUse: time.Now(),
		done:    make(chan struct{}),
	}
	probesMu.Lock()
	probes[l.info.ID] = l
	probesMu.Unlock()
	go l.serve()
	go l.watchIdle()
	return l.info, nil
}

func probeClose(id string) bool {
	probesMu.Lock()
	l := probes[id]
	delete(probes, id)
	probesMu.Unlock()
	if l == nil {
		return false
	}
	l.close()
	return true
}

func (l *probeListener) close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	conns := l.conns
	l.conns = map[net.Conn]struct{}{}
	l.mu.Unlock()
	close(l.done)
	_ = l.ln.Close()
	for c := range conns {
		_ = c.Close()
	}
	_ = l.proxy.Close()
}

func (l *probeListener) watchIdle() {
	tick := l.idle / 4
	if tick > time.Second {
		tick = time.Second
	}
	if tick < 10*time.Millisecond {
		tick = 10 * time.Millisecond
	}
	t := time.NewTicker(tick)
	defer t.Stop()
	for {
		select {
		case <-l.done:
			return
		case <-t.C:
			l.mu.Lock()
			idle := len(l.conns) == 0 && time.Since(l.lastUse) > l.idle
			l.mu.Unlock()
			if idle {
				probeClose(l.info.ID)
				return
			}
		}
	}
}

// track 登记连接；监听已关闭或连接数到上限时返回 false。
func (l *probeListener) track(c net.Conn) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed || len(l.conns) >= probeMaxConns {
		return false
	}
	l.conns[c] = struct{}{}
	l.lastUse = time.Now()
	return true
}

func (l *probeListener) untrack(c net.Conn) {
	l.mu.Lock()
	delete(l.conns, c)
	l.lastUse = time.Now()
	l.mu.Unlock()
}

func (l *probeListener) serve() {
	for {
		c, err := l.ln.Accept()
		if err != nil {
			return
		}
		if !l.track(c) {
			_ = c.Close()
			continue
		}
		go func() {
			defer l.untrack(c)
			defer c.Close()
			l.handle(c)
		}()
	}
}

// SOCKS5 应答码（RFC 1928 §6）
const (
	socksOK            = 0x00
	socksFail          = 0x01
	socksHostUnreach   = 0x04
	socksCmdNotSupport = 0x07
	socksAtypNotSupp   = 0x08
)

func socksReply(c net.Conn, code byte) {
	_, _ = c.Write([]byte{5, code, 0, 1, 0, 0, 0, 0, 0, 0})
}

// handshake 完成方法协商、用户名密码认证（RFC 1929）与 CONNECT 请求，返回目标 host:port。
func (l *probeListener) handshake(c net.Conn) (string, error) {
	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return "", err
	}
	if hdr[0] != 5 {
		return "", errors.New("not socks5")
	}
	methods := make([]byte, hdr[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return "", err
	}
	hasUserPass := false
	for _, m := range methods {
		if m == 2 {
			hasUserPass = true
		}
	}
	if !hasUserPass {
		_, _ = c.Write([]byte{5, 0xff})
		return "", errors.New("no acceptable auth method")
	}
	if _, err := c.Write([]byte{5, 2}); err != nil {
		return "", err
	}
	// 用户名 / 密码子协商
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return "", err
	}
	if hdr[0] != 1 {
		return "", errors.New("bad auth version")
	}
	user := make([]byte, hdr[1])
	if _, err := io.ReadFull(c, user); err != nil {
		return "", err
	}
	var plen [1]byte
	if _, err := io.ReadFull(c, plen[:]); err != nil {
		return "", err
	}
	pass := make([]byte, plen[0])
	if _, err := io.ReadFull(c, pass); err != nil {
		return "", err
	}
	okUser := subtle.ConstantTimeCompare(user, []byte(l.info.User)) == 1
	okPass := subtle.ConstantTimeCompare(pass, []byte(l.info.Pass)) == 1
	if !okUser || !okPass {
		_, _ = c.Write([]byte{1, 1})
		return "", errors.New("auth failed")
	}
	if _, err := c.Write([]byte{1, 0}); err != nil {
		return "", err
	}
	// 请求：VER CMD RSV ATYP
	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil {
		return "", err
	}
	if req[0] != 5 {
		return "", errors.New("bad request version")
	}
	if req[1] != 1 { // 只做 CONNECT
		socksReply(c, socksCmdNotSupport)
		return "", errors.New("command not supported")
	}
	var host string
	switch req[3] {
	case 1:
		var ip [4]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return "", err
		}
		host = net.IP(ip[:]).String()
	case 4:
		var ip [16]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return "", err
		}
		host = net.IP(ip[:]).String()
	case 3:
		var n [1]byte
		if _, err := io.ReadFull(c, n[:]); err != nil {
			return "", err
		}
		name := make([]byte, n[0])
		if _, err := io.ReadFull(c, name); err != nil {
			return "", err
		}
		host = string(name)
	default:
		socksReply(c, socksAtypNotSupp)
		return "", errors.New("address type not supported")
	}
	var port [2]byte
	if _, err := io.ReadFull(c, port[:]); err != nil {
		return "", err
	}
	return net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(port[:])))), nil
}

func (l *probeListener) handle(c net.Conn) {
	_ = c.SetDeadline(time.Now().Add(probeHandshake))
	target, err := l.handshake(c)
	if err != nil {
		return
	}
	md := &constant.Metadata{NetWork: constant.TCP, Type: constant.SOCKS5, InName: "zephyr-probe"}
	if err := md.SetRemoteAddress(target); err != nil || md.DstPort == 0 {
		socksReply(c, socksHostUnreach)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), probeDialTimeout)
	go func() {
		select {
		case <-l.done:
			cancel()
		case <-ctx.Done():
		}
	}()
	out, err := l.proxy.DialContext(ctx, md)
	cancel()
	if err != nil {
		socksReply(c, socksHostUnreach)
		return
	}
	defer out.Close()
	if !l.adopt(out) {
		return
	}
	defer l.untrack(out)
	_ = c.SetDeadline(time.Time{})
	socksReply(c, socksOK)
	pipe(c, out)
}

// adopt 让出站连接也随监听关闭而关闭（不计入连接上限）。
func (l *probeListener) adopt(c net.Conn) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return false
	}
	l.conns[c] = struct{}{}
	return true
}

func pipe(a, b net.Conn) {
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		} else {
			_ = dst.Close()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	<-done
}

// char* zm_probe_listener_open(const char* proxy_json, int64_t idle_ms)
// 返回 JSON：成功 {"id","port","user","pass"}，失败 {"error":"..."}；调用方 zm_free。idle_ms ≤ 0 = 60000，上限 600000。
//
//export zm_probe_listener_open
func zm_probe_listener_open(proxyJSON *C.char, idleMs C.int64_t) *C.char {
	info, err := probeOpen(C.GoString(proxyJSON), time.Duration(idleMs)*time.Millisecond)
	var b []byte
	if err != nil {
		b, _ = json.Marshal(map[string]string{"error": err.Error()})
	} else {
		b, _ = json.Marshal(info)
	}
	return C.CString(string(b))
}

// int zm_probe_listener_close(const char* id)：1 = 已关闭，0 = 不存在（已空闲关闭或从未打开）。
//
//export zm_probe_listener_close
func zm_probe_listener_close(id *C.char) C.int {
	if probeClose(C.GoString(id)) {
		return 1
	}
	return 0
}
