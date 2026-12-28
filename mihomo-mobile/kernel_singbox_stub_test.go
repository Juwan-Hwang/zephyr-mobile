//go:build !with_singbox

package main

import (
	"strings"
	"testing"
)

// 默认构建：zs_* 存在但 sing-box 没编进来（契约 §27.c / §27.f）。
func TestSingboxStubUnavailable(t *testing.T) {
	if singboxVersion() != "" {
		t.Fatal("stub singboxVersion should be empty")
	}
	for name, err := range map[string]error{
		"check":  singboxCheck("{}"),
		"start":  singboxStart("", "{}", -1),
		"reload": singboxReload("{}"),
	} {
		if err == nil || !strings.HasPrefix(err.Error(), errKernelUnavailable) {
			t.Fatalf("%s: want %q prefix, got %v", name, errKernelUnavailable, err)
		}
	}
	singboxStop()
	if singboxRunningLocked() {
		t.Fatal("stub must never report running")
	}
}
