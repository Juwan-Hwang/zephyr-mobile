//go:build with_singbox && linux

package main

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/unix"
)

// tunName：TUNGETIFF 取 tun 设备名（libbox tun_name_linux.go 同法）。不是 tun 的 fd → 错误。
// Android（GOOS=android 也满足 linux 约束）与鸿蒙、linux 冒烟走这里。
func tunName(fd int) (string, error) {
	var ifr [unix.IFNAMSIZ + 64]byte
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(unix.TUNGETIFF), uintptr(unsafe.Pointer(&ifr[0]))); errno != 0 {
		return "", fmt.Errorf("fd %d is not a tun device: %w", fd, errno)
	}
	return unix.ByteSliceToString(ifr[:]), nil
}
