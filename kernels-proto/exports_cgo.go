//go:build cgo

package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

func cerr(err error) *C.char {
	if err == nil {
		return nil
	}
	return C.CString(err.Error())
}

//export zm_version
func zm_version() *C.char { return C.CString(mihomoVersion()) }

//export zm_start
func zm_start(cfg *C.char) *C.char { return cerr(mihomoStart([]byte(C.GoString(cfg)))) }

//export zm_stop
func zm_stop() { mihomoStop() }

// zs_version：没编 sing-box（-tags nosingbox）时返回空串。
//
//export zs_version
func zs_version() *C.char { return C.CString(singboxVersion()) }

//export zs_check
func zs_check(cfg *C.char) *C.char { return cerr(singboxCheck(C.GoString(cfg))) }

//export zs_start
func zs_start(cfg *C.char) *C.char { return cerr(singboxStart(C.GoString(cfg))) }

//export zs_stop
func zs_stop() { singboxStop() }

func main() {}
