#!/usr/bin/env bash
# 原型用的构建期依赖补丁：让 metacubex/tailscale（mihomo 带进来）与 sagernet/tailscale（sing-box libbox 带进来）
# 能在同一进程共存。两个 fork 有同名包 tsweb/varz、metrics、derp/derpserver，init 里都 expvar.Publish /
# expvar.NewInt 同一批名字（process_start_unix_time 等），第二个注册时 expvar 直接 panic（CI 冒烟实测）。
#
# 做法与 mihomo-mobile/patches 相同：把模块拷到 $1 下改，再生成一个带 -replace 的 go.mod 副本
# （仓库里的 go.mod / go.sum 不变），打印副本路径，调用方用 GOFLAGS=-modfile=<副本> 构建。
# 改法：模块里每个非测试 .go 文件的 expvar.Publish( / expvar.NewInt( 换成包内的 zephyrPublish / zephyrNewInt——
# 名字已注册就跳过（NewInt 返回已有的 *expvar.Int），两个 fork 的初始化顺序怎样都不会 panic。
set -euo pipefail
dst=$1; mkdir -p "$dst"
cp go.mod "$dst/go.patched.mod"; cp go.sum "$dst/go.patched.sum"
for mod in github.com/metacubex/tailscale github.com/sagernet/tailscale; do
  dir=$(go mod download -json "$mod@$(go list -m -f '{{.Version}}' "$mod")" | sed -n 's/^\t"Dir": "\(.*\)",$/\1/p')
  [[ -d $dir ]] || { echo "patch-expvar: 找不到 $mod 的源码目录" >&2; exit 1; }
  out=$dst/$(basename "$(dirname "$mod")")-tailscale
  rm -rf "$out"; cp -r "$dir" "$out"; chmod -R u+w "$out"
  n=0
  while IFS= read -r f; do
    sed -i.orig -e 's/\bexpvar\.Publish(/zephyrPublish(/g' -e 's/\bexpvar\.NewInt(/zephyrNewInt(/g' "$f" && rm -f "$f.orig"
    printf '\nvar _ = expvar.Get // Zephyr：替换后 expvar 可能不再被直接用到\n' >> "$f"
    pkgdir=$(dirname "$f"); helper=$pkgdir/zephyr_expvar_once.go
    if [[ ! -f $helper ]]; then
      pkg=$(sed -n 's/^package \([A-Za-z0-9_]*\).*/\1/p' "$f" | head -1)
      cat > "$helper" <<EOF
package $pkg

// Zephyr 构建期补丁（kernels-proto/patch-expvar.sh）：metacubex/tailscale 与 sagernet/tailscale 同进程时
// 同名 expvar 只注册一次，避免 expvar.Publish 重复注册 panic。

import "expvar"

func zephyrPublish(name string, v expvar.Var) {
	if expvar.Get(name) == nil {
		expvar.Publish(name, v)
	}
}

func zephyrNewInt(name string) *expvar.Int {
	if v, ok := expvar.Get(name).(*expvar.Int); ok {
		return v
	}
	return expvar.NewInt(name)
}
EOF
    fi
    n=$((n+1))
  done < <(grep -rlE --include='*.go' 'expvar\.(Publish|NewInt)\(' "$out" | grep -v '_test\.go$' | grep -v '/cmd/' || true)
  # 只改到的那些文件的包可能有 build tag 限定的兄弟文件；helper 没有 tag，所以包在任何平台都能编。
  go mod edit -modfile="$dst/go.patched.mod" -replace="$mod=$out"
  echo "patch-expvar: $mod 改了 $n 个文件" >&2
done
echo "$dst/go.patched.mod"
