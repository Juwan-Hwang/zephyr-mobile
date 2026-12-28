// kernels-proto：可行性原型——mihomo 与 sing-box（experimental/libbox）能否链进同一个 Go 模块 / 同一个
// c-archive（iOS）或 c-shared（Android / 鸿蒙）产物。不进正式构建，结论见 FINDINGS.md。
//
// 文件划分：
//
//	core_mihomo.go      纯 Go：mihomo 启停（hub.Parse / executor.Shutdown）
//	core_singbox.go     纯 Go：sing-box 启停（box.New + libbox 注册表），-tags nosingbox 时不编
//	exports_cgo.go      cgo：zm_* / zs_* C 导出（c-shared / c-archive 用）
//	main_nocgo.go       CGO_ENABLED=0：可执行文件入口，测体积、跨平台类型检查、启动冒烟
//	patch-expvar.sh     构建期补丁：两个 tailscale fork 的同名 expvar 只注册一次（不打则启动 panic）
//
// 构建变体（同一 go.mod，MVS 选出的依赖版本一致，体积差只来自多链进来的代码）：
//
//	默认                     mihomo + sing-box
//	-tags nosingbox          只有 mihomo（基线）
package main
