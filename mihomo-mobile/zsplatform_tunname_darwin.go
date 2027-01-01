//go:build with_singbox && darwin

package main

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// tunName：iOS（GOOS=ios 也满足 darwin 约束）的 NEPacketTunnelProvider 交来的是 utun 控制套接字，
// 用 getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME) 取接口名（libbox tun_name_darwin.go 同法）。
// 不是 utun 的 fd → 错误（与 linux 分支同一措辞，平台按 zs_start 的错误串处理）。
// <sys/kern_control.h> / <net/if_utun.h>；x/sys/unix 没导出这两个常量。
const (
	sysprotoControl = 2 // SYSPROTO_CONTROL
	utunOptIfname   = 2 // UTUN_OPT_IFNAME
)

func tunName(fd int) (string, error) {
	name, err := unix.GetsockoptString(fd, sysprotoControl, utunOptIfname)
	if err != nil {
		return "", fmt.Errorf("fd %d is not a tun device: %w", fd, err)
	}
	if name == "" {
		return "", fmt.Errorf("fd %d is not a tun device: empty utun name", fd)
	}
	return name, nil
}
