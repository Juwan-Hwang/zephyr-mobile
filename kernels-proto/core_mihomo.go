package main

import (
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
)

// 原型：直接走 hub.Parse，不含 mihomo-mobile 的补丁 / 地理数据预检 / socket hook。
func mihomoVersion() string         { return constant.Version }
func mihomoStart(yaml []byte) error { return hub.Parse(yaml) }
func mihomoStop()                   { executor.Shutdown() }
