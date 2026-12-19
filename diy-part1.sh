#!/bin/bash
# ================================================================
# diy-part1.sh —— 拉取可选 LuCI 插件到 package/custom
# 运行目录：上游源码根目录；时机：feeds install 之后、加载 .config / defconfig 之前
#
# 由 workflow 的 plugins 输入注入 DIY_PLUGINS：
#   none   —— 不拉任何插件（默认，最安全）
#   common —— passwall / smartdns / mosdns / taskplan / nikki / fluent
#   all    —— 下表全部插件
#   也可直接填空格分隔的包名，例如 "luci-app-tailscale luci-app-openclash"
#
# ⚠ 拉进 package/custom 只是让包可被索引；还需要把
#   CONFIG_PACKAGE_<包名>=y 写进 configs/common.config 才会真正编译。
# ⚠ 源码树/feeds 已有同名包时会跳过，避免 package index 出现重复包。
# ================================================================

set -u

MODE="${DIY_PLUGINS:-none}"
PKG_DIR="package/custom"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "=========================================="
echo "拉取可选插件 (diy-part1.sh): ${MODE}"
echo "=========================================="

clone() {
  local url="$1" dir="$2" br="$3"
  if [ -n "$br" ]; then
    git clone --depth 1 -b "$br" "$url" "$dir" >/dev/null 2>&1
  else
    git clone --depth 1 "$url" "$dir" >/dev/null 2>&1
  fi
}

# ---- ttyd 修复：libwebsockets 5.1.0 下启动后立即退出 ----
# 两套源码 feed 锁定的 packages 提交里 ttyd 仍是 1.7.7-r1，搭配 libwebsockets 5.1.0
# 时会打印 "Listening on port: 7681" 后立即退出（openwrt/packages#31418），
# LuCI 终端因此提示连接被拒绝。这里按上游修复补丁并提升 PKG_RELEASE；
# 若后续 feed 已自带修复则跳过。
TTYD_FIX_PATCH="$SCRIPT_DIR/scripts/ttyd/110-run-libuv-loop-directly.patch"
if [ -f "$TTYD_FIX_PATCH" ]; then
  for ttyd_dir in $(find feeds -maxdepth 4 -type d -name ttyd 2>/dev/null); do
    [ -f "$ttyd_dir/Makefile" ] || continue
    grep -q '^PKG_NAME:=ttyd$' "$ttyd_dir/Makefile" || continue
    if [ -f "$ttyd_dir/patches/110-run-libuv-loop-directly.patch" ]; then
      echo "跳过 ttyd 修复：feed 已自带补丁 ($ttyd_dir)"
      continue
    fi
    grep -q '^PKG_VERSION:=1\.7\.7$' "$ttyd_dir/Makefile" || continue
    grep -q '^PKG_RELEASE:=1$' "$ttyd_dir/Makefile" || continue
    mkdir -p "$ttyd_dir/patches"
    cp "$TTYD_FIX_PATCH" "$ttyd_dir/patches/110-run-libuv-loop-directly.patch"
    sed -i 's/^PKG_RELEASE:=1$/PKG_RELEASE:=2/' "$ttyd_dir/Makefile"
    echo "✅ ttyd 已打 libwebsockets 5.1 修复补丁 -> $ttyd_dir"
  done
fi

# ---- 主题兜底（与 plugins 模式无关，始终执行）----
# Argon 主题原本来自第三方 kenzok8 feed；lyq1996 上游 2026-12-08 起删除了该 feed，
# luci-theme-argon 包消失，固件就没有可用主题。这里检测：
#   - 源码树/feeds 里有 Argon（ImmortalWrt 源自带）→ 保持 Argon，不动
#   - 没有 Argon（lyq1996 源）→ 默认拉入 Fluent 主题
# Fluent 的设置页 fluent-config 内置在主包内（view/fluent-config.js + /etc/config/fluent），
# 不需要单独包；默认主题切换由 diy-part2.sh 的 uci-defaults 负责。
mkdir -p "$PKG_DIR"
has_argon=0
if find feeds package -maxdepth 6 -type d -name "luci-theme-argon" 2>/dev/null | grep -q .; then
  has_argon=1
fi

if [ "$has_argon" -eq 0 ]; then
  if find package -maxdepth 6 -type d -name "luci-theme-fluent" 2>/dev/null | grep -q .; then
    echo "跳过 luci-theme-fluent：源码树已存在同名包"
  else
    tmp="$(mktemp -d)/fluent"
    if clone "https://github.com/LazuliKao/luci-theme-fluent" "$tmp" "package" \
       && [ -f "$tmp/luci-theme-fluent/Makefile" ]; then
      cp -r "$tmp/luci-theme-fluent" "$PKG_DIR/luci-theme-fluent"
      echo "✅ 无 Argon，已注入默认主题 luci-theme-fluent（含 fluent-config）-> $PKG_DIR/luci-theme-fluent"
    else
      echo "::warning::luci-theme-fluent 拉取失败，固件可能没有可用主题"
    fi
  fi
else
  echo "检测到上游 Argon 主题，保持 Argon 为默认"
fi

# ---- mwan3 nftables 版（dl12345，替代 feed 的 iptables 版）----
for _pkg in mwan3 luci-app-mwan3; do
  for _d in $(find package/feeds -maxdepth 3 -name "$_pkg" 2>/dev/null); do
    if [ -L "$_d" ]; then rm -f "$_d"; else rm -rf "$_d"; fi
    echo "移除 feed 旧版 $_pkg: $_d"
  done
done
_tmp_mwan3="$(mktemp -d)/mwan3"
if clone "https://github.com/dl12345/mwan3" "$_tmp_mwan3" "openwrt-25.12" && [ -f "$_tmp_mwan3/Makefile" ]; then
  rm -rf "$PKG_DIR/mwan3"
  cp -r "$_tmp_mwan3" "$PKG_DIR/mwan3"
  rm -rf "$PKG_DIR/mwan3/.git" "$PKG_DIR/mwan3/.github"
  echo "✅ mwan3 nftables 版 -> $PKG_DIR/mwan3"
else
  echo "::warning::mwan3 nftables 版拉取失败，将回退 feed 版"
fi
_tmp_luci_mwan3="$(mktemp -d)/luci-app-mwan3"
if clone "https://github.com/dl12345/luci-app-mwan3" "$_tmp_luci_mwan3" "openwrt-25.12" && [ -f "$_tmp_luci_mwan3/Makefile" ]; then
  rm -rf "$PKG_DIR/luci-app-mwan3"
  cp -r "$_tmp_luci_mwan3" "$PKG_DIR/luci-app-mwan3"
  rm -rf "$PKG_DIR/luci-app-mwan3/.git" "$PKG_DIR/luci-app-mwan3/.github"
  echo "✅ luci-app-mwan3 nftables 版 -> $PKG_DIR/luci-app-mwan3"
else
  echo "::warning::luci-app-mwan3 nftables 版拉取失败，将回退 feed 版"
fi

# ---- pon-control Rust 工具链修复：优先 rustup cargo（std 在 rustup 里）----
for _mk in $(find feeds -maxdepth 4 -path '*rtl9617c-pon-control/Makefile' 2>/dev/null); do
  sed -i 's|^RTL9617C_CARGO?=.*|RTL9617C_CARGO?=$(HOME)/.cargo/bin/cargo|' "$_mk"
  echo "pon-control cargo 改走 rustup: $_mk"
done

if [ "$MODE" = "none" ] || [ -z "$MODE" ]; then
  echo "未启用可选插件（主题兜底已处理）"
  exit 0
fi

# name|repo|branch|subdir(可空)
PLUGINS="
luci-app-passwall|https://github.com/Openwrt-Passwall/openwrt-passwall|main|luci-app-passwall
luci-app-openclash|https://github.com/vernesong/OpenClash|master|luci-app-openclash
luci-app-mosdns|https://github.com/sbwml/luci-app-mosdns|v5|luci-app-mosdns
luci-app-smartdns|https://github.com/pymumu/luci-app-smartdns|master|
luci-app-tailscale|https://github.com/asvow/luci-app-tailscale|main|
luci-app-openlist2|https://github.com/sbwml/luci-app-openlist2|main|luci-app-openlist2
luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|luci-app-lucky
luci-app-owq-wol|https://github.com/isalikai/luci-app-owq-wol|main|
luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|luci-app-watchdog
luci-app-taskplan|https://github.com/sirpdboy/luci-app-taskplan|main|luci-app-taskplan
luci-app-easytier|https://github.com/EasyTier/luci-app-easytier|main|luci-app-easytier
luci-theme-fluent|https://github.com/LazuliKao/luci-theme-fluent|package|luci-theme-fluent
luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|luci-app-nikki
"

case "$MODE" in
  common)
    ENABLED="luci-app-passwall luci-app-smartdns luci-app-mosdns luci-app-taskplan luci-app-nikki luci-theme-fluent" ;;
  all)
    ENABLED=$(printf '%s\n' "$PLUGINS" | cut -d'|' -f1 | tr '\n' ' ') ;;
  *)
    ENABLED="$MODE" ;;
esac

mkdir -p "$PKG_DIR"

add_plugin() {
  local name="$1" url="$2" br="$3" sub="$4"

  if find package -maxdepth 5 -type d -name "$name" 2>/dev/null | grep -q .; then
    echo "跳过 $name：源码树已存在同名包"
    return 0
  fi

  local tmp src=""
  tmp="$(mktemp -d)/src"
  if ! clone "$url" "$tmp" "$br"; then
    echo "::warning::$name 拉取失败，跳过"
    return 0
  fi

  if [ -n "$sub" ] && [ -f "$tmp/$sub/Makefile" ]; then
    src="$tmp/$sub"
  elif [ -f "$tmp/$name/Makefile" ]; then
    src="$tmp/$name"
  elif [ -f "$tmp/Makefile" ]; then
    src="$tmp"
  fi

  if [ -z "$src" ]; then
    echo "::warning::$name 未找到 Makefile，跳过"
    return 0
  fi

  rm -rf "$PKG_DIR/$name"
  cp -r "$src" "$PKG_DIR/$name"
  echo "✅ $name -> $PKG_DIR/$name"
}

while IFS='|' read -r name url br sub; do
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done <<EOF
$PLUGINS
EOF

# lucky 编译链：前端 LUCI_DEPENDS:=+lucky，后端 lucky 同仓库同版本，需一并拷入
case " $ENABLED " in
  *" luci-app-lucky "*)
    tmp="$(mktemp -d)/lucky"
    if clone https://github.com/sirpdboy/luci-app-lucky "$tmp" main \
       && [ -f "$tmp/lucky/Makefile" ] \
       && ! find -L package -maxdepth 5 -type d -name lucky 2>/dev/null | grep -q .; then
      cp -r "$tmp/lucky" "$PKG_DIR/lucky"
      echo "✅ lucky 后端 -> $PKG_DIR/lucky"
    fi
    ;;
esac

# watchdog 是 monorepo：前端依赖 watchdog 本体，两个包都要拷
case " $ENABLED " in
  *" luci-app-watchdog "*)
    tmp="$(mktemp -d)/wd"
    if clone https://github.com/sirpdboy/luci-app-watchdog "$tmp" main \
       && [ -f "$tmp/watchdog/Makefile" ]; then
      rm -rf "$PKG_DIR/watchdog"
      cp -r "$tmp/watchdog" "$PKG_DIR/"
      echo "✅ watchdog 后端 -> $PKG_DIR/watchdog"
    fi
    ;;
esac

# nikki 是 monorepo：luci-app-nikki 依赖 nikki，nikki 依赖 mihomo 虚拟包
# 需把 nikki 核心与 mihomo-meta 一并拷进 package/custom（meta 版提供 mihomo）
case " $ENABLED " in
  *" luci-app-nikki "*)
    tmp="$(mktemp -d)/nikki"
    if clone https://github.com/nikkinikki-org/OpenWrt-nikki "$tmp" main; then
      for p in nikki mihomo-meta; do
        if [ -f "$tmp/$p/Makefile" ] && [ ! -d "$PKG_DIR/$p" ]; then
          cp -r "$tmp/$p" "$PKG_DIR/$p"
          echo "✅ $p -> $PKG_DIR/$p"
        elif [ -d "$PKG_DIR/$p" ]; then
          echo "跳过 $p：$PKG_DIR/$p 已存在"
        fi
      done
    else
      echo "::warning::nikki 依赖包拉取失败，luci-app-nikki 可能编译失败"
    fi
    ;;
esac

echo "diy-part1.sh 完成"
