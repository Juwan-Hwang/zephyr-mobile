package main

// sing-box 平台回调的 Go 侧状态（契约 §30，`zs_set_platform` / `zs_update_interfaces` / `zs_update_default_interface`）。
// 本文件不依赖 cgo 与 sing-box：两种构建都编进来，单测在默认构建里也跑；C ABI 在 zsplatform.go，
// 接到 sing-box adapter.PlatformInterface 的部分在 zsplatform_singbox.go（with_singbox）。
//
// 为什么要平台回调：sing-box 没有 mihomo 那样"把 tun fd 写进配置"的入口，TUN 入站经 PlatformInterface.OpenInterface
// 拿 fd；Android 上出站 socket 必须 VpnService.protect(fd)，否则流量回环进 tun；Android 11+ 普通应用读不到
// netlink 路由 / 网卡（RTM_GETLINK 被拒），网卡列表与默认网络要由平台（ConnectivityManager）推进来。

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"sync"
)

// ownerRequest / ownerResult：FindConnectionOwner（按应用分流、连接页显示应用），可选。
type ownerRequest struct {
	IPProtocol int32 // 6 = TCP，17 = UDP
	SrcIP      string
	SrcPort    int32
	DstIP      string
	DstPort    int32
}

type ownerResult struct {
	UID      int32    `json:"uid"`
	Packages []string `json:"packages,omitempty"`
}

// platformHooks 是 C 回调的 Go 形态（便于单测注入）。protect 必填；findOwner 可为 nil（= 不支持）。
type platformHooks struct {
	protect   func(fd int) error
	findOwner func(req ownerRequest) (*ownerResult, error)
}

// netIface：平台推来的一块网卡（JSON 形状见契约 §30.c）。
type netIface struct {
	Name        string   `json:"name"`
	Index       int      `json:"index"`
	MTU         int      `json:"mtu"`
	Addresses   []string `json:"addresses"` // CIDR："192.168.1.5/24"、"fe80::1/64"
	Flags       uint32   `json:"flags"`     // Linux IFF_*（IFF_UP=0x1 …），与 java.net / libbox 相同
	Type        string   `json:"type"`      // wifi / cellular / ethernet / other
	DNSServers  []string `json:"dns,omitempty"`
	Metered     bool     `json:"metered,omitempty"`
	prefixes    []netip.Prefix
	typeOrdinal uint8
}

// defaultIface：当前默认（底层）网络；Index = -1 表示没有网络。
type defaultIface struct {
	Name        string
	Index       int
	Expensive   bool
	Constrained bool
}

var ifaceTypes = map[string]uint8{"wifi": 0, "cellular": 1, "ethernet": 2, "other": 3} // = sing-box C.InterfaceType

type platformState struct {
	mu      sync.Mutex
	hooks   *platformHooks
	ifaces  []netIface
	pushed  bool // 平台推过网卡列表（没推过时 sing-box 自己枚举）
	def     *defaultIface
	nextSub int
	subs    map[int]func() // 运行中的 sing-box 订阅网络变化（zsplatform_singbox.go）
}

var zsPlat = &platformState{subs: map[int]func(){}}

func (s *platformState) setHooks(h *platformHooks) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.hooks = h
}

func (s *platformState) currentHooks() *platformHooks {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.hooks
}

// parseInterfaces 校验并解析 zs_update_interfaces 的 JSON。名字为空、index ≤ 0、地址不是 CIDR、type 不认识 → 错误（整份不收）。
func parseInterfaces(raw string) ([]netIface, error) {
	var list []netIface
	if err := json.Unmarshal([]byte(raw), &list); err != nil {
		return nil, fmt.Errorf("interfaces json: %w", err)
	}
	seen := map[string]bool{}
	out := list[:0]
	for i := range list {
		it := list[i]
		if it.Name == "" || it.Index <= 0 {
			return nil, fmt.Errorf("interface #%d: name and index > 0 required", i)
		}
		if seen[it.Name] {
			continue // 同名只取第一块（libbox 同样按名字去重）
		}
		seen[it.Name] = true
		t := strings.ToLower(strings.TrimSpace(it.Type))
		if t == "" {
			t = "other"
		}
		ord, ok := ifaceTypes[t]
		if !ok {
			return nil, fmt.Errorf("interface %s: unknown type %q (wifi / cellular / ethernet / other)", it.Name, it.Type)
		}
		it.Type, it.typeOrdinal = t, ord
		for _, a := range it.Addresses {
			p, err := netip.ParsePrefix(strings.TrimSpace(a))
			if err != nil {
				return nil, fmt.Errorf("interface %s: address %q: %w", it.Name, a, err)
			}
			it.prefixes = append(it.prefixes, p)
		}
		out = append(out, it)
	}
	return out, nil
}

func (s *platformState) updateInterfaces(raw string) error {
	list, err := parseInterfaces(raw)
	if err != nil {
		return err
	}
	s.mu.Lock()
	s.ifaces, s.pushed = list, true
	subs := s.subscribers()
	s.mu.Unlock()
	for _, f := range subs {
		f()
	}
	return nil
}

func (s *platformState) updateDefault(d defaultIface) error {
	if d.Index != -1 && (d.Index <= 0 || d.Name == "") {
		return errors.New("default interface: name and index > 0 required (index -1 = no network)")
	}
	s.mu.Lock()
	s.def = &d
	subs := s.subscribers()
	s.mu.Unlock()
	for _, f := range subs {
		f()
	}
	return nil
}

// snapshot 返回网卡列表副本、是否推过、默认网络。
func (s *platformState) snapshot() ([]netIface, bool, *defaultIface) {
	s.mu.Lock()
	defer s.mu.Unlock()
	list := append([]netIface(nil), s.ifaces...)
	var d *defaultIface
	if s.def != nil {
		c := *s.def
		d = &c
	}
	return list, s.pushed, d
}

func (s *platformState) subscribers() []func() {
	out := make([]func(), 0, len(s.subs))
	for _, f := range s.subs {
		out = append(out, f)
	}
	return out
}

// subscribe 注册网络变化通知，返回取消函数。回调在 zs_update_* 的调用线程上执行，不持有 s.mu。
func (s *platformState) subscribe(f func()) func() {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := s.nextSub
	s.nextSub++
	s.subs[id] = f
	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.subs, id)
	}
}

// reset 只给测试用。
func (s *platformState) reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.hooks, s.ifaces, s.pushed, s.def = nil, nil, false, nil
	s.subs = map[int]func(){}
}

// parseOwner 解析 find_owner 回调返回的 JSON（`{"uid":10123,"packages":["com.example"]}`）。
func parseOwner(raw string) (*ownerResult, error) {
	var r ownerResult
	if err := json.Unmarshal([]byte(raw), &r); err != nil {
		return nil, fmt.Errorf("owner json: %w", err)
	}
	if r.UID < 0 {
		return nil, errors.New("owner: uid < 0")
	}
	return &r, nil
}
