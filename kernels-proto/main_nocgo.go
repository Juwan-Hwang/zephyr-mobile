//go:build !cgo

package main

import (
	"fmt"
	"os"
)

// 纯 Go 入口：CGO_ENABLED=0 时用来测体积、做 GOOS=android/ios 类型检查。
// 用法：kernels-proto version | mihomo <config.yaml> | singbox <config.json>
func main() {
	if len(os.Args) < 2 {
		fmt.Println("mihomo", mihomoVersion(), "sing-box", singboxVersion(), "hasSingbox", hasSingbox)
		return
	}
	var err error
	switch os.Args[1] {
	case "mihomo", "singbox", "check":
		var b []byte
		if b, err = os.ReadFile(os.Args[2]); err != nil {
			break
		}
		switch os.Args[1] {
		case "mihomo":
			if err = mihomoStart(b); err == nil {
				mihomoStop()
			}
		case "singbox":
			if err = singboxStart(string(b)); err == nil {
				singboxStop()
			}
		default:
			err = singboxCheck(string(b))
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println("ok")
}
