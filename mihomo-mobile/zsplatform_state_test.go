package main

import (
	"errors"
	"strings"
	"testing"
)

// 契约 §30：平台推来的网卡 JSON、默认网络、find_owner 结果的解析与通知（两种构建都跑）。
func TestParseInterfaces(t *testing.T) {
	list, err := parseInterfaces(`[
		{"name":"wlan0","index":30,"mtu":1500,"addresses":["192.168.1.5/24","fe80::1/64"],"flags":69,"type":"WiFi","dns":["192.168.1.1"]},
		{"name":"rmnet_data0","index":12,"mtu":1400,"addresses":[],"type":"cellular","metered":true},
		{"name":"wlan0","index":31,"type":"wifi"},
		{"name":"dummy0","index":5}
	]`)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 3 {
		t.Fatalf("同名只取第一块：%d", len(list))
	}
	if list[0].Type != "wifi" || list[0].typeOrdinal != 0 || len(list[0].prefixes) != 2 || list[0].Index != 30 {
		t.Fatalf("wlan0: %+v", list[0])
	}
	if list[1].typeOrdinal != 1 || !list[1].Metered {
		t.Fatalf("cellular: %+v", list[1])
	}
	if list[2].Type != "other" || list[2].typeOrdinal != 3 {
		t.Fatalf("缺 type = other：%+v", list[2])
	}
	for _, bad := range []string{
		`{}`,
		`[{"name":"","index":1}]`,
		`[{"name":"a","index":0}]`,
		`[{"name":"a","index":1,"addresses":["192.168.1.5"]}]`,
		`[{"name":"a","index":1,"type":"bluetooth"}]`,
	} {
		if _, err := parseInterfaces(bad); err == nil {
			t.Fatalf("应拒绝：%s", bad)
		}
	}
}

func TestPlatformStateNotifiesSubscribers(t *testing.T) {
	s := &platformState{subs: map[int]func(){}}
	n := 0
	cancel := s.subscribe(func() { n++ })
	if err := s.updateInterfaces(`[{"name":"wlan0","index":30,"type":"wifi"}]`); err != nil {
		t.Fatal(err)
	}
	if err := s.updateDefault(defaultIface{Name: "wlan0", Index: 30, Expensive: true}); err != nil {
		t.Fatal(err)
	}
	if err := s.updateDefault(defaultIface{Index: -1}); err != nil {
		t.Fatal("index -1 = 无网络，应接受：", err)
	}
	if n != 3 {
		t.Fatalf("通知次数 %d", n)
	}
	if err := s.updateInterfaces(`not json`); err == nil || n != 3 {
		t.Fatal("坏 JSON 不改状态、不通知")
	}
	if err := s.updateDefault(defaultIface{Name: "", Index: 3}); err == nil {
		t.Fatal("缺名字应拒绝")
	}
	cancel()
	_ = s.updateDefault(defaultIface{Name: "wlan0", Index: 30})
	if n != 3 {
		t.Fatal("取消订阅后仍被通知")
	}
	list, pushed, d := s.snapshot()
	if !pushed || len(list) != 1 || d == nil || d.Index != 30 || d.Expensive {
		t.Fatalf("snapshot: %v %v %+v", list, pushed, d)
	}
	s.reset()
	if _, pushed, d := s.snapshot(); pushed || d != nil || s.currentHooks() != nil {
		t.Fatal("reset")
	}
}

func TestPlatformHooksAndOwner(t *testing.T) {
	s := &platformState{subs: map[int]func(){}}
	if s.currentHooks() != nil {
		t.Fatal("默认无回调")
	}
	var got []int
	s.setHooks(&platformHooks{protect: func(fd int) error {
		got = append(got, fd)
		if fd == 9 {
			return errors.New("denied")
		}
		return nil
	}})
	h := s.currentHooks()
	if h.protect(7) != nil || h.protect(9) == nil || len(got) != 2 || h.findOwner != nil {
		t.Fatalf("protect: %v", got)
	}
	r, err := parseOwner(`{"uid":10123,"packages":["com.example.a","com.example.b"]}`)
	if err != nil || r.UID != 10123 || len(r.Packages) != 2 {
		t.Fatalf("owner: %+v %v", r, err)
	}
	if _, err := parseOwner(`{"uid":-1}`); err == nil {
		t.Fatal("uid < 0 应拒绝")
	}
	if _, err := parseOwner(`oops`); err == nil || !strings.Contains(err.Error(), "owner json") {
		t.Fatal(err)
	}
}
