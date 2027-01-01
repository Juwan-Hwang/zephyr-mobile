package main

// sing-box 的 C 导出（契约 §27.c），与 zm_* 并列、同一个库。返回的 char* 一律由调用方 zm_free。
//
//	char* zs_version(void)                                                   // "sing-box 1.14.13"；没编进来 = ""
//	char* zs_check(const char* config_json)                                  // NULL = 通过，否则错误串；相对路径按进程工作目录解析
//	char* zs_start(const char* home_dir, const char* config_json, int tun_fd) // NULL = 成功；tun_fd < 0 = 不接 TUN；
//	                                                                         // 配置里的相对路径（§27.j RuntimeConfig.files）相对 home_dir
//	char* zs_reload(const char* config_json)                                 // 停 + 起（断开现有连接）
//	void  zs_stop(void)
//	int   zs_running(void)
//	void  zs_traffic(int64_t* up_bps, int64_t* down_bps, int64_t* up_total, int64_t* down_total)  // 同 zm_traffic；需配置里有 clash_api
//
// 平台回调（契约 §30，zsplatform.go）：zs_set_platform / zs_update_interfaces / zs_update_default_interface；
// 注册后 zs_start 的 tun_fd >= 0 才可用。
//
// 错误串以 §27.f 的前缀开头（"kernel_unavailable: …"），平台按前缀映射 ErrorCode。

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

// §27.f 错误前缀（zm_start 在 sing-box 运行时也返回 kernel_busy）。
const (
	errKernelUnavailable = "kernel_unavailable:"
	errKernelBusy        = "kernel_busy:"
	errConfigInvalid     = "config_invalid:"
	errPlatformRequired  = "platform_required:"
	errNotRunning        = "not_running:"
)

//export zs_version
func zs_version() *C.char {
	if v := singboxVersion(); v != "" {
		return C.CString("sing-box " + v)
	}
	return C.CString("")
}

//export zs_check
func zs_check(cfg *C.char) *C.char { return cerr(singboxCheck(C.GoString(cfg))) }

//export zs_start
func zs_start(homeDir, cfg *C.char, tunFd C.int) *C.char {
	return cerr(singboxStart(C.GoString(homeDir), C.GoString(cfg), int(tunFd)))
}

//export zs_reload
func zs_reload(cfg *C.char) *C.char { return cerr(singboxReload(C.GoString(cfg))) }

//export zs_stop
func zs_stop() { singboxStop() }

//export zs_running
func zs_running() C.int {
	mu.Lock()
	defer mu.Unlock()
	if singboxRunningLocked() {
		return 1
	}
	return 0
}

//export zs_traffic
func zs_traffic(upBps, downBps, upTotal, downTotal *C.int64_t) {
	u, d, tu, td := singboxTraffic()
	if upBps != nil {
		*upBps = C.int64_t(u)
	}
	if downBps != nil {
		*downBps = C.int64_t(d)
	}
	if upTotal != nil {
		*upTotal = C.int64_t(tu)
	}
	if downTotal != nil {
		*downTotal = C.int64_t(td)
	}
}
