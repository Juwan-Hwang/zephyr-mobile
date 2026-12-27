//go:build !nosingbox

package main

import (
	"context"
	"errors"
	"sync"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
)

const hasSingbox = true

var (
	sbMu       sync.Mutex
	sbInstance *box.Box
	sbCancel   context.CancelFunc
)

// 正式构建用 -X github.com/sagernet/sing-box/constant.Version= 注入版本号。
func singboxVersion() string { return libbox.Version() }

// libbox.CheckConfig：解析 + 构造一次 box 实例再关掉。
func singboxCheck(cfg string) error { return libbox.CheckConfig(cfg) }

// 与 libbox.baseContext 同样的注册表，但不接 PlatformInterface（TUN fd、本地 DNS、网络监视
// 由平台层提供，是正式实现要做的部分）。
func singboxStart(cfg string) error {
	sbMu.Lock()
	defer sbMu.Unlock()
	if sbInstance != nil {
		return errors.New("sing-box already running")
	}
	ctx, cancel := context.WithCancel(box.Context(context.Background(),
		include.InboundRegistry(), include.OutboundRegistry(), include.EndpointRegistry(),
		include.DNSTransportRegistry(), include.ServiceRegistry(), include.CertificateProviderRegistry()))
	opts, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(cfg))
	if err == nil {
		var inst *box.Box
		if inst, err = box.New(box.Options{Context: ctx, Options: opts}); err == nil {
			if err = inst.Start(); err == nil {
				sbInstance, sbCancel = inst, cancel
				return nil
			}
			inst.Close()
		}
	}
	cancel()
	return err
}

func singboxStop() {
	sbMu.Lock()
	defer sbMu.Unlock()
	if sbInstance != nil {
		sbInstance.Close()
		sbCancel()
		sbInstance, sbCancel = nil, nil
	}
}

// 让 libbox 的移动端入口（CommandServer：Android VpnService / iOS NetworkExtension 用的那套）也链进来，
// 体积估算才接近真实的 libbox。
var _ = libbox.NewCommandServer
