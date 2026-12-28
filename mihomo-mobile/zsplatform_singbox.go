//go:build with_singbox

package main

// 契约 §30：把 zs_set_platform 注册的回调与平台推来的网络状态接成 sing-box 的 adapter.PlatformInterface。
// 只实现 Android TUN 需要的部分（对照 libbox 的 platformInterfaceWrapper 与 experimental/boxdd 的 linux 实现）：
//   - OpenInterface：用 zs_start 交来的 tun fd（平台的 VpnService 已建好），dup 一份交给 sing-tun，不自己建 / 配网卡；
//   - AutoDetectInterfaceControl：出站 socket → 平台 protect(fd)，失败即该连接失败（不走默认路由，防回环 / 泄漏）；
//   - 默认网络监视器、网卡列表：用 zs_update_default_interface / zs_update_interfaces 推来的数据；
//   - FindConnectionOwner：平台给了 find_owner 才启用。
// 其余（通知、Wi-Fi 状态、邻居表、shell、bridge）一律不用。

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"unsafe"

	"github.com/sagernet/sing-box/adapter"
	sbconst "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	E "github.com/sagernet/sing/common/exceptions"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
	"golang.org/x/sys/unix"
)

var (
	_ adapter.PlatformInterface   = (*zsPlatform)(nil)
	_ tun.DefaultInterfaceMonitor = (*zsMonitor)(nil)
)

// zsPlatform：每次 zs_start / zs_reload 新建一个（随 box 生命周期），hooks 在创建时取快照。
type zsPlatform struct {
	hooks   *platformHooks
	tunFd   int // 平台持有的原始 fd（-1 = 没给）；OpenInterface 每次 dup，关闭的只是副本
	access  sync.Mutex
	nm      adapter.NetworkManager
	myName  string
	myAddrs []netip.Addr
	monitor *zsMonitor
}

func newZsPlatform(h *platformHooks, tunFd int) *zsPlatform {
	return &zsPlatform{hooks: h, tunFd: tunFd}
}

func (p *zsPlatform) Initialize(nm adapter.NetworkManager) error {
	p.access.Lock()
	defer p.access.Unlock()
	p.nm = nm
	return nil
}

func (p *zsPlatform) UsePlatformAutoDetectInterfaceControl() bool {
	return p.hooks != nil && p.hooks.protect != nil
}

func (p *zsPlatform) AutoDetectInterfaceControl(fd int) error {
	if p.hooks == nil || p.hooks.protect == nil {
		return os.ErrInvalid
	}
	return p.hooks.protect(fd)
}

func (p *zsPlatform) UsePlatformInterface() bool { return true }

func (p *zsPlatform) OpenInterface(options *tun.Options, _ option.TunPlatformOptions) (tun.Tun, error) {
	if p.tunFd < 0 {
		return nil, E.New(errPlatformRequired, " config has a tun inbound but zs_start got tun_fd = -1")
	}
	if len(options.IncludeUID) > 0 || len(options.ExcludeUID) > 0 || len(options.IncludeAndroidUser) > 0 {
		// 平台的 VpnService 已按应用分流（addAllowed/DisallowedApplication），sing-box 这边不能再做
		return nil, E.New("platform: include/exclude uid and android_user are applied by the platform VpnService, not in the tun inbound")
	}
	name, err := tunName(p.tunFd)
	if err != nil {
		return nil, E.Cause(err, "query tun name")
	}
	dupFd, err := unix.Dup(p.tunFd)
	if err != nil {
		return nil, E.Cause(err, "dup tun fd")
	}
	options.Name = name
	options.FileDescriptor = dupFd
	if options.InterfaceMonitor != nil {
		options.InterfaceMonitor.RegisterMyInterface(name)
	}
	addrs := make([]netip.Addr, 0, len(options.Inet4Address)+len(options.Inet6Address))
	for _, pf := range options.Inet4Address {
		addrs = append(addrs, pf.Addr())
	}
	for _, pf := range options.Inet6Address {
		addrs = append(addrs, pf.Addr())
	}
	p.access.Lock()
	p.myName, p.myAddrs = name, addrs
	p.access.Unlock()
	t, err := tun.New(*options)
	if err != nil {
		unix.Close(dupFd)
		return nil, err
	}
	return t, nil
}

// tunName：TUNGETIFF 取 tun 设备名（libbox tun_name_linux.go 同法）。不是 tun 的 fd → 错误。
func tunName(fd int) (string, error) {
	var ifr [unix.IFNAMSIZ + 64]byte
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(unix.TUNGETIFF), uintptr(unsafe.Pointer(&ifr[0]))); errno != 0 {
		return "", fmt.Errorf("fd %d is not a tun device: %w", fd, errno)
	}
	return unix.ByteSliceToString(ifr[:]), nil
}

func (p *zsPlatform) ProcessPlatformOptions(option.TunPlatformOptions) error { return nil }

func (p *zsPlatform) UsePlatformDefaultInterfaceMonitor() bool { return true }

func (p *zsPlatform) CreateDefaultInterfaceMonitor(l logger.Logger) tun.DefaultInterfaceMonitor {
	m := &zsMonitor{p: p, logger: l}
	p.access.Lock()
	p.monitor = m
	p.access.Unlock()
	return m
}

// 平台推过网卡列表才用平台的；没推过时让 sing-box 自己枚举（桌面 / CI linux 冒烟可用，Android 11+ 会失败，平台必须推）。
func (p *zsPlatform) UsePlatformNetworkInterfaces() bool {
	_, pushed, _ := zsPlat.snapshot()
	return pushed
}

func (p *zsPlatform) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	list, pushed, def := zsPlat.snapshot()
	if !pushed {
		return nil, os.ErrInvalid
	}
	p.access.Lock()
	my := p.myName
	p.access.Unlock()
	out := make([]adapter.NetworkInterface, 0, len(list))
	for _, it := range list {
		isDefault := def != nil && def.Index == it.Index && it.Name != my
		var gw []netip.Addr
		out = append(out, adapter.NetworkInterface{
			Interface: control.Interface{
				Index:     it.Index,
				MTU:       it.MTU,
				Name:      it.Name,
				Addresses: it.prefixes,
				Flags:     linkFlags(it.Flags),
			},
			Type:        sbconst.InterfaceType(it.typeOrdinal),
			DNSServers:  it.DNSServers,
			Gateways:    gw,
			Expensive:   it.Metered || isDefault && def.Expensive,
			Constrained: isDefault && def.Constrained,
		})
	}
	return out, nil
}

// linkFlags：Linux IFF_* → net.Flags（libbox link_flags_unix.go 同表）。
func linkFlags(raw uint32) net.Flags {
	var f net.Flags
	for bit, flag := range map[uint32]net.Flags{
		syscall.IFF_UP: net.FlagUp, syscall.IFF_RUNNING: net.FlagRunning, syscall.IFF_BROADCAST: net.FlagBroadcast,
		syscall.IFF_LOOPBACK: net.FlagLoopback, syscall.IFF_POINTOPOINT: net.FlagPointToPoint, syscall.IFF_MULTICAST: net.FlagMulticast,
	} {
		if raw&bit != 0 {
			f |= flag
		}
	}
	return f
}

func (p *zsPlatform) UnderNetworkExtension() bool              { return false }
func (p *zsPlatform) UnderAppStore() bool                      { return false }
func (p *zsPlatform) NetworkExtensionIncludeAllNetworks() bool { return false }
func (p *zsPlatform) ClearDNSCache()                           {}
func (p *zsPlatform) RequestPermissionForWIFIState() error     { return nil }
func (p *zsPlatform) ReadWIFIState(context.Context) adapter.WIFIState {
	return adapter.WIFIState{}
}
func (p *zsPlatform) UsePlatformWIFIMonitor() bool { return false }

func (p *zsPlatform) UsePlatformConnectionOwnerFinder() bool {
	return p.hooks != nil && p.hooks.findOwner != nil
}

func (p *zsPlatform) FindConnectionOwner(r *adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	if p.hooks == nil || p.hooks.findOwner == nil {
		return nil, os.ErrInvalid
	}
	res, err := p.hooks.findOwner(ownerRequest{IPProtocol: r.IpProtocol, SrcIP: r.SourceAddress, SrcPort: r.SourcePort, DstIP: r.DestinationAddress, DstPort: r.DestinationPort})
	if err != nil {
		return nil, err
	}
	return &adapter.ConnectionOwner{UserId: res.UID, AndroidPackageNames: res.Packages}, nil
}

func (p *zsPlatform) UsePlatformNotification() bool                             { return false }
func (p *zsPlatform) SendNotification(*adapter.Notification) error              { return os.ErrInvalid }
func (p *zsPlatform) CancelNotification(string, int32) error                    { return nil }
func (p *zsPlatform) UsePlatformNeighborResolver() bool                         { return false }
func (p *zsPlatform) StartNeighborMonitor(adapter.NeighborUpdateListener) error { return os.ErrInvalid }
func (p *zsPlatform) CloseNeighborMonitor(adapter.NeighborUpdateListener) error { return nil }
func (p *zsPlatform) UsePlatformShell() bool                                    { return false }
func (p *zsPlatform) CheckPlatformShell() error                                 { return os.ErrInvalid }
func (p *zsPlatform) OpenShellSession(*adapter.PlatformUser, string, []string, string, int32, int32) (adapter.ShellSession, error) {
	return nil, os.ErrInvalid
}
func (p *zsPlatform) LookupUser(string) (*adapter.PlatformUser, error) { return nil, os.ErrInvalid }
func (p *zsPlatform) LookupSFTPServer() (string, error)                { return "", os.ErrInvalid }
func (p *zsPlatform) ReadSystemSSHHostKey() ([]byte, error)            { return nil, os.ErrInvalid }
func (p *zsPlatform) TailscaleHostname() string                        { return "" }
func (p *zsPlatform) UsePlatformBridge() bool                          { return false }
func (p *zsPlatform) CreateBridge(adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, os.ErrInvalid
}

func (p *zsPlatform) MyInterfaceAddress() []netip.Addr {
	p.access.Lock()
	defer p.access.Unlock()
	return append([]netip.Addr(nil), p.myAddrs...)
}

// ── 默认网络监视器：数据来自 zs_update_default_interface（libbox platformDefaultInterfaceMonitor 的推送版） ──

type zsMonitor struct {
	p           *zsPlatform
	logger      logger.Logger
	refreshMu   sync.Mutex // 串行化 refresh：快照与写 m.def 在同一段临界区，旧通知不会覆盖新结果
	access      sync.Mutex
	callbacks   list.List[tun.DefaultInterfaceUpdateCallback]
	def         *control.Interface
	initialized bool
	my          []string
	unsubscribe func()
}

func (m *zsMonitor) Start() error {
	m.access.Lock()
	m.unsubscribe = zsPlat.subscribe(m.refresh)
	m.access.Unlock()
	m.refresh()
	return nil
}

func (m *zsMonitor) Close() error {
	m.access.Lock()
	defer m.access.Unlock()
	if m.unsubscribe != nil {
		m.unsubscribe()
		m.unsubscribe = nil
	}
	return nil
}

// refresh：网卡列表或默认网络变了 → 让 NetworkManager 重读网卡，再按 index 找默认网卡，变了才通知回调。
func (m *zsMonitor) refresh() {
	m.refreshMu.Lock()
	defer m.refreshMu.Unlock()
	_, _, d := zsPlat.snapshot()
	m.p.access.Lock()
	nm := m.p.nm
	m.p.access.Unlock()
	if nm == nil || d == nil {
		return // 平台还没推默认网络：保持未知（sing-box 出站等到有默认网络再拨）
	}
	if err := nm.UpdateInterfaces(); err != nil && m.logger != nil {
		m.logger.Error(E.Cause(err, "update interfaces"))
	}
	m.access.Lock()
	if d.Index == -1 {
		changed := m.def != nil || !m.initialized
		m.def, m.initialized = nil, true
		cbs := m.callbacks.Array()
		m.access.Unlock()
		if changed {
			for _, cb := range cbs {
				cb(nil, 0)
			}
		}
		return
	}
	nif, err := nm.InterfaceFinder().ByIndex(d.Index)
	if err != nil {
		m.access.Unlock()
		if m.logger != nil {
			m.logger.Error(E.Cause(err, "find default interface ", d.Name, " (push zs_update_interfaces before zs_update_default_interface)"))
		}
		return
	}
	old := m.def
	m.def = nif
	if m.initialized && old != nil && old.Name == nif.Name && old.Index == nif.Index {
		m.access.Unlock()
		return
	}
	m.initialized = true
	cbs := m.callbacks.Array()
	m.access.Unlock()
	for _, cb := range cbs {
		cb(nif, 0)
	}
}

func (m *zsMonitor) DefaultInterface() *control.Interface {
	m.access.Lock()
	defer m.access.Unlock()
	return m.def
}

func (m *zsMonitor) OverrideAndroidVPN() bool { return false }
func (m *zsMonitor) AndroidVPNEnabled() bool  { return false }

func (m *zsMonitor) RegisterCallback(cb tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	m.access.Lock()
	defer m.access.Unlock()
	return m.callbacks.PushBack(cb)
}

func (m *zsMonitor) UnregisterCallback(e *list.Element[tun.DefaultInterfaceUpdateCallback]) {
	m.access.Lock()
	defer m.access.Unlock()
	m.callbacks.Remove(e)
}

func (m *zsMonitor) RegisterMyInterface(name string) {
	m.access.Lock()
	defer m.access.Unlock()
	m.my = append(m.my, name)
}

func (m *zsMonitor) MyInterfaces() []string {
	m.access.Lock()
	defer m.access.Unlock()
	return append([]string(nil), m.my...)
}
