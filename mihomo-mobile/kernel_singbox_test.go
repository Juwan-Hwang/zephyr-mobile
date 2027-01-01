//go:build with_singbox

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// 合并变体冒烟（tools/build-mihomo.sh smoke-singbox，CI android-singbox 作业）：测试二进制同时链进
// mihomo 与 sing-box，能跑到这里就说明 init 没有重复注册 panic（tailscale-expvar-once-*.patch）。
const sbDirect = `{"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`

// §27.d：core 渲染的配置总带 clash_api（loopback TCP + secret）。
const sbClash = `{"log":{"level":"warn"},"experimental":{"clash_api":{"external_controller":"127.0.0.1:0","secret":"t"}},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`

func TestSingboxVersion(t *testing.T) {
	if v := singboxVersion(); v == "" {
		t.Fatal("singboxVersion empty in with_singbox build")
	} else {
		t.Logf("sing-box %s", v)
	}
}

func TestSingboxCheck(t *testing.T) {
	if err := singboxCheck(sbDirect); err != nil {
		t.Fatal(err)
	}
	err := singboxCheck(`{"outbounds":[{"type":"no-such-type","tag":"x"}]}`)
	if err == nil || !strings.HasPrefix(err.Error(), errConfigInvalid) {
		t.Fatalf("want %q prefix, got %v", errConfigInvalid, err)
	}
}

// 起停、重载、两内核互斥（§27.c）、tun fd 在平台回调接上之前拒绝（§30：显式清掉回调，不依赖别的测试的顺序；
// 注册回调后 tun fd 的情形见 zsplatform_singbox_test.go）。
func TestSingboxStartReloadStopExclusive(t *testing.T) {
	zsPlat.setHooks(nil)
	defer zsPlat.reset()
	if err := singboxStart("", sbDirect, 3); err == nil || !strings.HasPrefix(err.Error(), errPlatformRequired) {
		t.Fatalf("tun fd: want %q prefix, got %v", errPlatformRequired, err)
	}
	if err := singboxReload(sbDirect); err == nil || !strings.HasPrefix(err.Error(), errNotRunning) {
		t.Fatalf("reload before start: want %q prefix, got %v", errNotRunning, err)
	}
	if err := singboxStart("", sbDirect, -1); err != nil {
		t.Fatal(err)
	}
	defer singboxStop()
	if err := start(t.TempDir(), "mode: direct\nlog-level: warning\nrules:\n  - MATCH,DIRECT\n", ""); err == nil || !strings.HasPrefix(err.Error(), errKernelBusy) {
		t.Fatalf("zm_start while sing-box runs: want %q prefix, got %v", errKernelBusy, err)
	}
	if err := singboxReload(sbClash); err != nil {
		t.Fatal(err)
	}
	if u, d, tu, td := singboxTraffic(); u < 0 || d < 0 || tu < 0 || td < 0 {
		t.Fatalf("traffic: %d %d %d %d", u, d, tu, td)
	}
	mu.Lock()
	hasMgr := sbTraffic != nil
	mu.Unlock()
	if !hasMgr {
		t.Fatal("clash_api config should register trafficcontrol.Manager (zs_traffic would always be 0)")
	}
	singboxStop()
	mu.Lock()
	r := singboxRunningLocked()
	mu.Unlock()
	if r {
		t.Fatal("still running after stop")
	}
	// 反过来：mihomo 在跑时 sing-box 起不来。
	if err := start(t.TempDir(), "mode: direct\nlog-level: warning\nrules:\n  - MATCH,DIRECT\n", ""); err != nil {
		t.Fatal(err)
	}
	defer stop()
	if err := singboxStart("", sbDirect, -1); err == nil || !strings.HasPrefix(err.Error(), errKernelBusy) {
		t.Fatalf("zs_start while mihomo runs: want %q prefix, got %v", errKernelBusy, err)
	}
}

// §27.j：core 渲染结果里的本地 rule_set 用相对路径（RuntimeConfig.files 的 relativePath），平台写进 home_dir 后 zs_start。
// 相对路径按 home_dir 解析；zs_reload 时进程工作目录被改到别处也照样找得到（filemanager 基目录，不靠 chdir）。
func TestSingboxRelativeRuleSetResolvesAgainstHome(t *testing.T) {
	zsPlat.setHooks(nil)
	defer zsPlat.reset()
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	defer os.Chdir(wd)
	home := t.TempDir()
	const name = "0123abcd.json"
	cfg := `{"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"}],` +
		`"route":{"rule_set":[{"type":"local","tag":"ads","format":"source","path":"` + name + `"}],` +
		`"rules":[{"rule_set":["ads"],"action":"reject"}],"final":"direct"}}`
	if err := singboxStart(home, cfg, -1); err == nil {
		singboxStop()
		t.Fatal("start without the rule-set file should fail")
	}
	if err := os.WriteFile(filepath.Join(home, name), []byte(`{"version":3,"rules":[{"domain_suffix":["ads.example"]}]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := singboxStart(home, cfg, -1); err != nil {
		t.Fatal(err)
	}
	defer singboxStop()
	if err := os.Chdir(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if err := singboxReload(cfg); err != nil {
		t.Fatalf("reload after cwd changed: %v", err)
	}
	// 只靠 filemanager 基目录（不经 singboxStart / singboxReload 的 chdir）：工作目录在别处也能起来
	if err := os.Chdir(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	stopSingboxLocked()
	err = startSingboxLocked(home, cfg, -1)
	mu.Unlock()
	if err != nil {
		t.Fatalf("start with cwd elsewhere (filemanager base path): %v", err)
	}
	// 相对的 home_dir 按调用时的工作目录解析
	singboxStop()
	parent := t.TempDir()
	if err := os.MkdirAll(filepath.Join(parent, "sb"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(parent, "sb", name), []byte(`{"version":3,"rules":[{"domain_suffix":["ads.example"]}]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(parent); err != nil {
		t.Fatal(err)
	}
	if err := singboxStart("sb", cfg, -1); err != nil {
		t.Fatalf("relative home_dir: %v", err)
	}
	if err := singboxReload(cfg); err != nil {
		t.Fatalf("reload with relative home_dir: %v", err)
	}
}
