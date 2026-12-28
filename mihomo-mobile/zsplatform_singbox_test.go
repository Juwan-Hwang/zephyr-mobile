//go:build with_singbox

package main

import (
	"net/netip"
	"os"
	"strings"
	"testing"

	tun "github.com/sagernet/sing-tun"
)

// 契约 §30（合并变体冒烟，CI android-singbox）：注册平台回调后 tun fd 不再被拒；配置没有 tun 入站时起停照常；
// 有 tun 入站但 fd 不是 tun 设备 → OpenInterface 报错（不会自己建网卡）。
func TestSingboxPlatformTunFd(t *testing.T) {
	defer zsPlat.reset()
	zsPlat.reset()
	if err := singboxStart("", sbDirect, 3); err == nil || !strings.HasPrefix(err.Error(), errPlatformRequired) {
		t.Fatalf("没注册平台回调：want %q, got %v", errPlatformRequired, err)
	}
	protected := 0
	zsPlat.setHooks(&platformHooks{protect: func(int) error { protected++; return nil }})
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	if err := singboxStart(t.TempDir(), sbDirect, int(r.Fd())); err != nil {
		t.Fatal("有平台回调、没有 tun 入站：", err)
	}
	mu.Lock()
	fd := sbTunFd
	mu.Unlock()
	if fd != int(r.Fd()) {
		t.Fatalf("sbTunFd = %d", fd)
	}
	if err := singboxReload(sbClash); err != nil {
		t.Fatal("reload 沿用 tun fd：", err)
	}
	singboxStop()
	const withTun = `{"log":{"level":"warn"},"inbounds":[{"type":"tun","tag":"tun-in","address":["172.19.0.1/30"],"mtu":9000,"stack":"gvisor"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`
	err = singboxStart(t.TempDir(), withTun, int(r.Fd()))
	if err == nil {
		singboxStop()
		t.Fatal("pipe 不是 tun 设备，应失败")
	}
	if !strings.Contains(err.Error(), "tun") {
		t.Fatalf("错误应指向 tun：%v", err)
	}
	mu.Lock()
	running := singboxRunningLocked()
	mu.Unlock()
	if running {
		t.Fatal("起不来时内核保持停止")
	}
	// 有 tun 入站但没给 fd → platform_required
	err = singboxStart(t.TempDir(), withTun, -1)
	if err == nil {
		singboxStop()
		t.Fatal("tun_fd = -1 且配置有 tun 入站，应失败")
	}
	if !strings.HasPrefix(err.Error(), errPlatformRequired) {
		t.Fatalf("want %q prefix (§30.f), got %v", errPlatformRequired, err)
	}
	// 运行中清除回调再 reload（tun fd 在用）→ platform_required，且内核停下
	if err := singboxStart(t.TempDir(), sbDirect, int(r.Fd())); err != nil {
		t.Fatal(err)
	}
	zsPlat.setHooks(nil)
	if err := singboxReload(sbDirect); err == nil || !strings.HasPrefix(err.Error(), errPlatformRequired) {
		t.Fatalf("清除回调后 reload：want %q prefix, got %v", errPlatformRequired, err)
	}
	mu.Lock()
	running = singboxRunningLocked()
	mu.Unlock()
	if running {
		singboxStop()
		t.Fatal("清除回调后 reload 失败，内核应停止")
	}
}

func TestZsPlatformInterfacesAndOwner(t *testing.T) {
	defer zsPlat.reset()
	zsPlat.reset()
	p := newZsPlatform(&platformHooks{protect: func(int) error { return nil }, findOwner: func(r ownerRequest) (*ownerResult, error) {
		return &ownerResult{UID: 10123, Packages: []string{"com.example"}}, nil
	}}, -1)
	if p.UsePlatformNetworkInterfaces() {
		t.Fatal("没推网卡时让 sing-box 自己枚举")
	}
	if err := zsPlat.updateInterfaces(`[{"name":"wlan0","index":30,"mtu":1500,"addresses":["192.168.1.5/24"],"flags":65,"type":"wifi"},{"name":"rmnet0","index":12,"type":"cellular","metered":true}]`); err != nil {
		t.Fatal(err)
	}
	_ = zsPlat.updateDefault(defaultIface{Name: "wlan0", Index: 30, Constrained: true})
	if !p.UsePlatformNetworkInterfaces() {
		t.Fatal("推过之后用平台的")
	}
	list, err := p.NetworkInterfaces()
	if err != nil || len(list) != 2 {
		t.Fatalf("%v %v", list, err)
	}
	if list[0].Name != "wlan0" || list[0].Addresses[0] != netip.MustParsePrefix("192.168.1.5/24") || !list[0].Constrained || list[0].Expensive {
		t.Fatalf("wlan0: %+v", list[0])
	}
	if !list[1].Expensive || list[1].Constrained || list[1].Type != 1 {
		t.Fatalf("rmnet0: %+v", list[1])
	}
	if !p.UsePlatformConnectionOwnerFinder() || !p.UsePlatformAutoDetectInterfaceControl() {
		t.Fatal("hooks")
	}
	var m tun.DefaultInterfaceMonitor = p.CreateDefaultInterfaceMonitor(nil)
	m.RegisterMyInterface("tun0")
	if got := m.MyInterfaces(); len(got) != 1 || got[0] != "tun0" || m.DefaultInterface() != nil {
		t.Fatalf("monitor: %v", got)
	}
	if _, err := tunName(0); err == nil {
		t.Fatal("stdin 不是 tun")
	}
}
