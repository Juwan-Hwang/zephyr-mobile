//go:build !with_singbox

// 默认构建（只有 mihomo）：zs_* 照样导出（契约 §27.c，三端头文件 / 符号表不随变体变化），
// zs_version 返回空串，其余返回 kernel_unavailable。
package main

import "errors"

const hasSingbox = false

var errNoSingbox = errors.New(errKernelUnavailable + " sing-box is not compiled into this build (tools/build-mihomo.sh --with-singbox)")

func singboxVersion() string                       { return "" }
func singboxCheck(string) error                    { return errNoSingbox }
func singboxRunningLocked() bool                   { return false }
func singboxStart(string, string, int) error       { return errNoSingbox }
func singboxReload(string) error                   { return errNoSingbox }
func singboxStop()                                 {}
func singboxTraffic() (int64, int64, int64, int64) { return 0, 0, 0, 0 }
