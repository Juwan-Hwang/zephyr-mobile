package main

// 调 C 函数指针（契约 §30 的 protect / find_owner）。单独一个文件、不含 //export：
// cgo 规定有 //export 的文件 preamble 只能放声明，函数定义（哪怕 static inline）放这里，不进 libzmihomo.h。

/*
#include <stdint.h>
#include <stdlib.h>

typedef int   (*zs_call_protect_fn)(void* ctx, int fd);
typedef char* (*zs_call_find_owner_fn)(void* ctx, int ip_protocol, const char* src_ip, int src_port, const char* dst_ip, int dst_port);

static inline int zs_call_protect(uintptr_t fn, uintptr_t ctx, int fd) {
	return ((zs_call_protect_fn)fn)((void*)ctx, fd);
}

static inline char* zs_call_find_owner(uintptr_t fn, uintptr_t ctx, int proto, const char* src, int sport, const char* dst, int dport) {
	return ((zs_call_find_owner_fn)fn)((void*)ctx, proto, src, sport, dst, dport);
}
*/
import "C"

import "unsafe"

func callProtect(fn, ctx uintptr, fd int) int {
	return int(C.zs_call_protect(C.uintptr_t(fn), C.uintptr_t(ctx), C.int(fd)))
}

// callFindOwner：平台返回 NULL = 查不到（ok = false）；非 NULL 的串由平台 malloc，这里 free。
func callFindOwner(fn, ctx uintptr, r ownerRequest) (string, bool) {
	src, dst := C.CString(r.SrcIP), C.CString(r.DstIP)
	defer C.free(unsafe.Pointer(src))
	defer C.free(unsafe.Pointer(dst))
	out := C.zs_call_find_owner(C.uintptr_t(fn), C.uintptr_t(ctx), C.int(r.IPProtocol), src, C.int(r.SrcPort), dst, C.int(r.DstPort))
	if out == nil {
		return "", false
	}
	defer C.free(unsafe.Pointer(out))
	return C.GoString(out), true
}
