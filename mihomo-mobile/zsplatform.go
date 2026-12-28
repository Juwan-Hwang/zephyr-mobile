package main

// sing-box 平台回调的 C ABI（契约 §30），与 zs_* 并列。默认构建（没编 sing-box）同样导出，返回 kernel_unavailable。
//
//	typedef int   (*zs_protect_fn)(void* ctx, int fd);
//	typedef char* (*zs_find_owner_fn)(void* ctx, int ip_protocol, const char* src_ip, int src_port,
//	                                  const char* dst_ip, int dst_port);
//	char* zs_set_platform(zs_protect_fn protect, zs_find_owner_fn find_owner, void* ctx);  // protect = NULL：清除
//	char* zs_update_interfaces(const char* interfaces_json);
//	char* zs_update_default_interface(const char* name, int index, int expensive, int constrained);  // index -1 = 无网络
//
// 返回的 char* 一律 zm_free；NULL = 成功。回调在 Go 的工作线程上调用（Android 需 AttachCurrentThread），
// 必须线程安全、不阻塞（protect 每个出站 socket 调一次）；find_owner 返回的串由平台 malloc，Go 用 free 释放。
// 本文件的 preamble 只有声明（cgo 会把它抄进 libzmihomo.h）；调函数指针的 static inline 在 zsplatform_call.go。

/*
#include <stdint.h>
#include <stdlib.h>

typedef int   (*zs_protect_fn)(void* ctx, int fd);
typedef char* (*zs_find_owner_fn)(void* ctx, int ip_protocol, const char* src_ip, int src_port, const char* dst_ip, int dst_port);
*/
import "C"

import (
	"errors"
	"fmt"
	"unsafe"
)

var errPlatformUnavailable = errors.New(errKernelUnavailable + " sing-box is not compiled into this build (tools/build-mihomo.sh --with-singbox)")

//export zs_set_platform
func zs_set_platform(protect C.zs_protect_fn, findOwner C.zs_find_owner_fn, ctx unsafe.Pointer) *C.char {
	if !hasSingbox {
		return cerr(errPlatformUnavailable)
	}
	if protect == nil {
		zsPlat.setHooks(nil)
		return nil
	}
	pf, c := uintptr(unsafe.Pointer(protect)), uintptr(ctx)
	h := &platformHooks{protect: func(fd int) error {
		if rc := callProtect(pf, c, fd); rc != 0 {
			return fmt.Errorf("protect(%d) failed: %d", fd, rc)
		}
		return nil
	}}
	if findOwner != nil {
		ff := uintptr(unsafe.Pointer(findOwner))
		h.findOwner = func(r ownerRequest) (*ownerResult, error) {
			out, ok := callFindOwner(ff, c, r)
			if !ok {
				return nil, errors.New("connection owner not found")
			}
			return parseOwner(out)
		}
	}
	zsPlat.setHooks(h)
	return nil
}

//export zs_update_interfaces
func zs_update_interfaces(raw *C.char) *C.char {
	if !hasSingbox {
		return cerr(errPlatformUnavailable)
	}
	if raw == nil {
		return cerr(errors.New("interfaces json is NULL"))
	}
	return cerr(zsPlat.updateInterfaces(C.GoString(raw)))
}

//export zs_update_default_interface
func zs_update_default_interface(name *C.char, index, expensive, constrained C.int) *C.char {
	if !hasSingbox {
		return cerr(errPlatformUnavailable)
	}
	n := ""
	if name != nil {
		n = C.GoString(name)
	}
	return cerr(zsPlat.updateDefault(defaultIface{Name: n, Index: int(index), Expensive: expensive != 0, Constrained: constrained != 0}))
}
