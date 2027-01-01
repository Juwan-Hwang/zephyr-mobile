//go:build with_singbox

// sing-box（experimental/libbox）与 mihomo 编进同一个库（契约 §27）。只在 tools/build-mihomo.sh 带
// --with-singbox / ZEPHYR_KERNELS=mihomo,singbox 时编进来（-tags with_singbox，用 kernels/singbox.mod）；
// 默认构建走 kernel_singbox_stub.go。
//
// box.New + libbox 注册表起停，配置里的 clash_api 提供控制面。TUN：平台先 zs_set_platform（§30），
// zs_start 的 tun_fd 经 zsplatform_singbox.go 的 adapter.PlatformInterface.OpenInterface 交给 sing-tun；
// 没注册平台回调时 tun_fd >= 0 返回 platform_required。
package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"
)

const hasSingbox = true

// 以下状态都由 zmihomo.go 的 mu 保护（两个内核共用一把锁，§27.c 同一时刻只跑一个内核）。
var (
	sbInstance *box.Box
	sbCancel   context.CancelFunc
	sbHome     string
	sbTunFd    = -1 // 平台持有的 tun fd（zs_reload 沿用）；平台在 zs_stop 之后才可关闭它
	// 流量：sing-box 的 trafficcontrol.Manager（配置里有 clash_api 时 box.New 注册），速率由两次 zs_traffic 之差算出。
	sbTraffic          *trafficcontrol.Manager
	sbLastUp, sbLastDn int64
	sbLastAt           time.Time
)

func singboxVersion() string { return libbox.Version() }

func singboxCheck(cfg string) error {
	if err := libbox.CheckConfig(cfg); err != nil {
		return fmt.Errorf("%s %w", errConfigInvalid, err)
	}
	return nil
}

func singboxRunningLocked() bool { return sbInstance != nil }

func singboxStart(homeDir, cfg string, tunFd int) error {
	mu.Lock()
	defer mu.Unlock()
	if running {
		return errors.New(errKernelBusy + " mihomo is running")
	}
	if tunFd >= 0 && zsPlat.currentHooks() == nil {
		return errors.New(errPlatformRequired + " tun fd needs the platform callbacks: call zs_set_platform first (contract §30)")
	}
	stopSingboxLocked()
	if homeDir != "" {
		// home_dir 本身若是相对路径，先按调用时的工作目录转成绝对路径（下面会 chdir，之后再解析就错了）
		abs, err := filepath.Abs(homeDir)
		if err != nil {
			return err
		}
		homeDir = abs
		// 相对路径（core 渲染结果 RuntimeConfig.files 的本地 rule_set、cache_file，契约 §27.j）相对 home_dir：
		// startSingboxLocked 把 home_dir 设为 sing-box 的 filemanager 基目录；这里再把进程工作目录也切过去（兜底其它相对路径）。
		if err := os.MkdirAll(homeDir, 0o700); err != nil {
			return err
		}
		if err := os.Chdir(homeDir); err != nil {
			return err
		}
	}
	if tunFd < 0 {
		tunFd = -1
	}
	return startSingboxLocked(homeDir, cfg, tunFd)
}

func startSingboxLocked(homeDir, cfg string, tunFd int) error {
	// 先放好 service 注册表（box.New 发现已有就沿用），起来后才能从同一个 ctx 取到 trafficcontrol.Manager。
	base := service.ContextWithDefaultRegistry(box.Context(context.Background(),
		include.InboundRegistry(), include.OutboundRegistry(), include.EndpointRegistry(),
		include.DNSTransportRegistry(), include.ServiceRegistry(), include.CertificateProviderRegistry()))
	if homeDir != "" {
		// §27.j：本地 rule_set 等相对路径按 home_dir 解析（filemanager.BasePath），不依赖进程工作目录——
		// zs_reload 时工作目录可能已被别处改掉（chdir 是进程级的）。
		base = filemanager.WithDefault(base, homeDir, "", os.Getuid(), os.Getgid())
	}
	ctx, cancel := context.WithCancel(base)
	// §30：注册了平台回调就交给 sing-box（TUN 用平台的 fd、出站 protect、默认网络由平台推送）；box.New 从 ctx 取。
	if h := zsPlat.currentHooks(); h != nil {
		service.MustRegister[adapter.PlatformInterface](ctx, newZsPlatform(h, tunFd))
	}
	opts, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(cfg))
	if err != nil {
		cancel()
		return fmt.Errorf("%s %w", errConfigInvalid, err)
	}
	if zsPlat.currentHooks() != nil {
		// §30.e：出站 socket 一律经平台 protect。sing-box 只在 route.auto_detect_interface 开着时才对出站调
		// PlatformInterface.AutoDetectInterfaceControl，所以有平台回调时强制打开（不依赖 core 渲染）。
		if opts.Route == nil {
			opts.Route = &option.RouteOptions{}
		}
		opts.Route.AutoDetectInterface = true
	}
	inst, err := box.New(box.Options{Context: ctx, Options: opts})
	if err != nil {
		cancel()
		return platformPrefixed(fmt.Errorf("%s %w", errConfigInvalid, err))
	}
	if err := inst.Start(); err != nil {
		inst.Close()
		cancel()
		return platformPrefixed(err)
	}
	sbInstance, sbCancel, sbHome, sbTunFd = inst, cancel, homeDir, tunFd
	sbTraffic = service.PtrFromContext[trafficcontrol.Manager](ctx)
	sbLastUp, sbLastDn, sbLastAt = 0, 0, time.Now()
	return nil
}

// platformPrefixed：OpenInterface 的 platform_required 被 sing-box 包了一层（"initialize inbound/tun[…]: …"），
// 把前缀提到最前面，平台才能按 §27.f / §30.f 的前缀分类。
func platformPrefixed(err error) error {
	msg := err.Error()
	if strings.Contains(msg, errPlatformRequired) && !strings.HasPrefix(msg, errPlatformRequired) {
		return fmt.Errorf("%s %w", errPlatformRequired, err)
	}
	return err
}

// sing-box 没有进程内换配置：reload = 停 + 用新配置起（会断开现有连接，§27.b reloadIsDisruptive）。
// 新配置起不来时内核保持停止，返回错误，由平台按 §16.b③ 处理。
func singboxReload(cfg string) error {
	mu.Lock()
	defer mu.Unlock()
	if sbInstance == nil {
		return errors.New(errNotRunning + " sing-box is not running")
	}
	home, fd := sbHome, sbTunFd
	if home != "" {
		// libbox.CheckConfig 按进程工作目录解析相对路径（§27.j 的本地 rule_set）：先切回 home_dir
		if err := os.Chdir(home); err != nil {
			return err
		}
	}
	if err := libbox.CheckConfig(cfg); err != nil {
		return fmt.Errorf("%s %w", errConfigInvalid, err)
	}
	if fd >= 0 && zsPlat.currentHooks() == nil {
		stopSingboxLocked() // §30.b④：内核保持停止（旧实例还握着已清除的回调）
		return errors.New(errPlatformRequired + " platform callbacks were cleared while sing-box runs a tun (zs_set_platform)")
	}
	stopSingboxLocked()
	return startSingboxLocked(home, cfg, fd)
}

func singboxStop() {
	mu.Lock()
	defer mu.Unlock()
	stopSingboxLocked()
}

func stopSingboxLocked() {
	if sbInstance != nil {
		sbInstance.Close()
		sbCancel()
		sbInstance, sbCancel, sbTraffic, sbTunFd = nil, nil, nil, -1
	}
}

// zs_traffic：与 zm_traffic 同形状。总量 = 本次运行累计；速率 = 距上次调用的平均（平台按 1 s 轮询，与 zm_traffic 一致）。
// 配置里没有 clash_api（拿不到 Manager）或内核没在跑时全 0。
func singboxTraffic() (upBps, downBps, upTotal, downTotal int64) {
	mu.Lock()
	defer mu.Unlock()
	if sbTraffic == nil {
		return 0, 0, 0, 0
	}
	upTotal, downTotal = sbTraffic.Total()
	now := time.Now()
	if dt := now.Sub(sbLastAt).Seconds(); dt > 0 {
		upBps = int64(float64(upTotal-sbLastUp) / dt)
		downBps = int64(float64(downTotal-sbLastDn) / dt)
	}
	sbLastUp, sbLastDn, sbLastAt = upTotal, downTotal, now
	return
}

// 让 libbox 的移动端入口（CommandServer，平台回调的第二步要用）也链进来，体积数字接近最终产物。
var _ = libbox.NewCommandServer
