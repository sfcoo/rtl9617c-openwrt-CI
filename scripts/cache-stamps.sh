#!/usr/bin/env bash
# =============================================================
# cache-stamps.sh —— 缓存 restore 之后的「让 make 认账」助手
#
# 移植自 qwe-qaq/Actions-OpenWrt-AN758X 的 pwrt-cache.sh 中 stamp 相关逻辑，
# 适配本仓库「toolchain 缓存 + 独立 ccache 缓存」的结构。本脚本不负责 key
# 计算/缓存清理（那些在 workflow 与 cache-roll.jq 里），只做三件事：
#
#   1) prepare <dir>  恢复缓存后刷新 stamp + 写 tmp/.build，让完整 make
#                    跳过已缓存的 host / toolchain；并比对「工具链指纹」
#                    决定 tools/toolchain 的 compile 戳是保留还是删除。
#   2) freeze  <dir>  把 build_dir 里 host 包的 .prepared/.configured/.built
#                     空戳镜像到 staging_dir/host/.builddir-stamps（随缓存走），
#                     避免恢复后 make 重跑 installed←built←configured←prepared。
#   3) fingerprint <dir> 把 tools/toolchain 构建输入的 sha256 写入
#                     staging_dir/host/.toolchain-fingerprint（随缓存走）。
#   4) status  <dir>  打印 host 工具链与戳的落地自检。
#
# 关键陷阱（详见 cmd_prepare 注释）：
#   - 只 touch 非 target 的 stamp；碰 target-*/stamp 会让 target 包不重编。
#   - 绝不在源码树造 tools/stamp-compile / toolchain/stamp-compile 空文件，
#     它们是 make 变量不是文件，造出来会被 timestamp.pl 误判源码变了。
#   - tools/toolchain 的 compile 戳用「工具链指纹」判断：指纹一致才保留。
#     前缀回退/旧代虽来自别的 commit，但只要 tools/toolchain 的构建输入没变，
#     旧工具链就仍然有效，可安全保留戳跳过重编（方案 A 的核心）。
#     旧缓存若没有指纹文件（移植前生成），回退到 CACHE_EXACT 判断。
#
# 用法: cache-stamps.sh {prepare|freeze|fingerprint|status} <openwrt_dir>
# 环境变量:
#   CACHE_EXACT  true = 当前缓存就是这个提交编的（精确命中；仅作指纹缺失时的回退）
# =============================================================

set -u

CMD="${1:-}"
OW="${2:-$PWD}"

# build_dir 戳镜像目录：放在 staging_dir/host 下，天然随 host* 缓存一起走，
# 无需改 workflow 的 with.path。戳全是 0 字节空文件，镜像通常 < 10KB。
HOST_STAMP_MIRROR="staging_dir/host/.builddir-stamps"

# 工具链指纹文件：放在 staging_dir/host 下，天然随 host* 缓存一起走。
# 记录的是「本份工具链是按哪些构建输入编出来的」，恢复后与当前源码比对，
# 一致就保留 compile 戳跳过重编（即使 key 只是前缀回退命中别的 commit）。
TOOLCHAIN_FP_FILE="staging_dir/host/.toolchain-fingerprint"

# 参与指纹的输入：决定 tools/toolchain 产物的核心文件。feeds / target 驱动
# 等普通源码变化不影响已编好的交叉工具链，刻意不纳入，避免频繁误判重编。
TOOLCHAIN_FP_INPUTS=(
  Makefile
  rules.mk
  include/version.mk
  include/toplevel.mk
  include/toolchain-build.mk
  config/Config-devel.in
  toolchain/Makefile
  tools/Makefile
)

# 计算当前源码的工具链指纹（相对路径 + 内容，稳定可复现）
compute_toolchain_fingerprint() {
  cd "$OW" || return 1
  {
    for f in "${TOOLCHAIN_FP_INPUTS[@]}"; do
      [ -f "$f" ] && sha256sum "$f"
    done
    while IFS= read -r -d '' f; do
      sha256sum "$f" 2>/dev/null
    done < <(find toolchain tools -mindepth 2 -maxdepth 2 -type f -name Makefile -print0 2>/dev/null)
  } | LC_ALL=C sort | sha256sum | awk '{print $1}'
}

# ---------------------------------------------------------------
# freeze —— 冻结 build_dir 的 host 戳到 staging_dir 镜像
#
# host 包的四个戳拆在两处：
#   INSTALLED  = staging_dir/hostpkg/stamp/.<pkg>_installed   ✅ 随缓存
#   BUILT      = build_dir/host/<pkg>/.built                  ❌ 不随缓存
#   CONFIGURED = build_dir/host/<pkg>/.configured             ❌
#   PREPARED   = build_dir/host/<pkg>/.prepared_<md5>         ❌
# 依赖链 installed ← built ← configured ← prepared。恢复后缺了后三层，
# make 会整条链重做。这里只冻「戳」不冻内容（内容已在 staging_dir 里）。
#
# 本仓库用 rustup 预装目标 rust（非源码自举），但仍会编译 host 侧通用包
# （cmake / bison / python3 等），冻它们的戳同样能省掉重复 configure/build。
# ---------------------------------------------------------------
cmd_freeze() {
  cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

  rm -rf "$HOST_STAMP_MIRROR"
  mkdir -p "$HOST_STAMP_MIRROR"

  local n=0 rel
  while IFS= read -r -d '' f; do
    rel="${f#./}"
    mkdir -p "$HOST_STAMP_MIRROR/$(dirname "$rel")"
    cp -a "$f" "$HOST_STAMP_MIRROR/$rel" 2>/dev/null || continue
    n=$(( n + 1 ))
  done < <(find build_dir/host build_dir/hostpkg \
             -maxdepth 2 -type f \
             \( -name '.prepared*' -o -name '.configured' -o -name '.built' \) \
             -print0 2>/dev/null)

  echo "已冻结 build_dir 戳 $n 个 ($(du -sh "$HOST_STAMP_MIRROR" 2>/dev/null | cut -f1)) -> $HOST_STAMP_MIRROR"
  [ "$n" -gt 0 ] || echo "::warning::一个 host 戳都没找到 —— build_dir 可能已被清理"
}

# ---------------------------------------------------------------
# thaw —— 从镜像还原 build_dir 戳（保持构建时的旧 mtime）
# ---------------------------------------------------------------
thaw_host_stamps() {
  [ -d "$HOST_STAMP_MIRROR" ] || return 0

  local n=0 rel
  while IFS= read -r -d '' f; do
    rel="${f#./}"
    mkdir -p "$(dirname "$rel")"
    cp -a "$HOST_STAMP_MIRROR/$rel" "$rel" 2>/dev/null || continue
    n=$(( n + 1 ))
  done < <(cd "$HOST_STAMP_MIRROR" && find . -type f -print0)

  if [ "$n" -gt 0 ]; then
    echo "已还原 build_dir 戳 $n 个 —— 这些 host 包 make 会跳过，不再重跑整条链"
  else
    echo "::warning::戳镜像存在但还原了 0 个"
  fi
}

# ---------------------------------------------------------------
# host 工具链落地自检：确认缓存恢复出来的东西是完整的
# ---------------------------------------------------------------
host_self_check() {
  echo "=== host 工具链自检 ==="
  local go_hit rustc_hit
  go_hit=$(find staging_dir -path '*/bin/go' \( -type f -o -type l \) 2>/dev/null | head -1)
  rustc_hit=$(find staging_dir -path '*/bin/rustc' \( -type f -o -type l \) 2>/dev/null | head -1)
  probe_bin() {
    local name="$1" p="$2"
    if [ -z "$p" ]; then echo "  $name : 不存在"; return 0; fi
    if [ -L "$p" ] && [ ! -e "$p" ]; then
      echo "  $name : 悬空符号链接 -> $(readlink "$p")（本仓库用 rustup 预装，建议忽略或重编）"
    elif [ -L "$p" ]; then
      echo "  $name : 符号链接 -> $(readlink "$p")"
    else
      echo "  $name : 真实文件 $p"
      "$p" --version 2>/dev/null | head -1 | sed 's/^/          /' || true
    fi
  }
  probe_bin gcc   "$([ -x staging_dir/host/bin/gcc ] && echo staging_dir/host/bin/gcc)"
  probe_bin go    "$go_hit"
  probe_bin rustc "$rustc_hit"

  local nbuilt nconf nprep ninst
  nbuilt=$(find build_dir/host build_dir/hostpkg -maxdepth 2 -type f -name '.built'      2>/dev/null | wc -l)
  nconf=$( find build_dir/host build_dir/hostpkg -maxdepth 2 -type f -name '.configured' 2>/dev/null | wc -l)
  nprep=$( find build_dir/host build_dir/hostpkg -maxdepth 2 -type f -name '.prepared*'  2>/dev/null | wc -l)
  ninst=$(find staging_dir/host/stamp staging_dir/hostpkg/stamp -maxdepth 1 -type f -name '*_installed' 2>/dev/null | wc -l)
  echo "  host 戳 installed=$ninst(staging_dir)  built=$nbuilt configured=$nconf prepared=$nprep(build_dir)"
}

# ---------------------------------------------------------------
# fingerprint —— 把当前源码的工具链指纹写入缓存目录
# 在 tools/toolchain 真正编完后调用；这份指纹会随 host* 缓存保存，
# 下一轮 prepare 据此判断缓存里的工具链是否仍适用于当前源码。
# ---------------------------------------------------------------
cmd_fingerprint() {
  cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }
  local fp
  fp=$(compute_toolchain_fingerprint)
  [ -n "$fp" ] || { echo "::error::工具链指纹计算为空"; exit 1; }
  mkdir -p "$(dirname "$TOOLCHAIN_FP_FILE")"
  printf '%s\n' "$fp" > "$TOOLCHAIN_FP_FILE"
  echo "工具链指纹: $fp -> $TOOLCHAIN_FP_FILE"
}

# ---------------------------------------------------------------
# prepare —— 恢复缓存之后的「让 make 认账」步骤
#
# 范围只到「非 target」：
#   staging_dir/host/stamp、hostpkg/stamp、toolchain-*/stamp 是 host 侧产物，
#   恢复后本就该当作已装好；target-*/stamp 是固件包安装标记，碰了会让 target
#   侧包不重编 —— 那是错的（源码树每次都可能是新的）。
# ---------------------------------------------------------------
cmd_prepare() {
  cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

  # 先还原 build_dir 戳再刷新 staging 戳：还原的戳保持旧 mtime，
  # installed 刷成「现在」，这样 installed 比 built 新，make 不重跑 install。
  thaw_host_stamps

  local nstamp=0
  while IFS= read -r d; do
    [ -d "$d" ] || continue
    find "$d" -type f -exec touch {} + 2>/dev/null || true
    nstamp=$(( nstamp + $(find "$d" -type f 2>/dev/null | wc -l) ))
  done <<< "$(find staging_dir -type d -name stamp -not -path '*target*' 2>/dev/null)"

  # ⚠ 绝不 touch 源码树里的 tools/stamp-compile / toolchain/stamp-compile。
  #   它们是 make 变量，指向 staging_dir 下的 .tools_compile_* / .toolchain_compile；
  #   在源码树造同名空文件只会被 timestamp.pl 判定「源码变了」→ 白重编。
  #
  # compile 戳去留按「工具链指纹」判断，而非 commit 是否精确命中：
  #   - 缓存里有指纹文件且与当前源码一致 → 工具链构建输入没变，即使来自旧
  #     commit 也能安全复用 → 保留戳，world 跳过（方案 A 的核心收益）。
  #   - 指纹不一致 → 上游确实改了 tools/toolchain → 删戳重编（ccache 加速）。
  #   - 缓存无指纹文件（本脚本移植前的旧缓存）→ 回退到 CACHE_EXACT 判断。
  local cur_fp cached_fp=""
  cur_fp=$(compute_toolchain_fingerprint)
  [ -f "$TOOLCHAIN_FP_FILE" ] && cached_fp=$(tr -d '[:space:]' < "$TOOLCHAIN_FP_FILE")

  local keep_compile=false
  if [ -n "$cached_fp" ]; then
    if [ "$cached_fp" = "$cur_fp" ]; then
      keep_compile=true
      echo "工具链指纹一致 ($cur_fp)：保留 compile 戳，world 跳过 tools/toolchain"
    else
      echo "工具链指纹变化 ($cached_fp -> $cur_fp)：上游改了工具链构建输入，删戳重编"
    fi
  elif [ "${CACHE_EXACT:-false}" = "true" ]; then
    keep_compile=true
    echo "缓存无指纹文件但精确命中：保留 compile 戳，world 跳过 tools/toolchain"
  else
    echo "缓存无指纹文件且非精确命中：删戳重编（ccache 加速）"
  fi

  if [ "$keep_compile" != "true" ]; then
    rm -f staging_dir/host/stamp/.tools_compile* 2>/dev/null || true
    for d in staging_dir/toolchain-*/stamp; do
      [ -d "$d" ] || continue
      rm -f "$d"/.toolchain_compile 2>/dev/null || true
    done
  fi

  # 把结果交给 workflow：need_rebuild=true 表示本轮完整 make 会重编
  # tools/toolchain（显式 Build 步骤被跳过的情况），编译成功后要刷新指纹
  # 并补存当前 commit 的精确缓存，避免下一轮再次回退重编。
  if [ "${GITHUB_OUTPUT:-}" != "" ]; then
    if [ "$keep_compile" = "true" ]; then
      echo "need_rebuild=false" >> "$GITHUB_OUTPUT"
    else
      echo "need_rebuild=true" >> "$GITHUB_OUTPUT"
    fi
  fi
  echo "指纹结论: keep_compile=$keep_compile  need_rebuild=$([ "$keep_compile" = 'true' ] && echo false || echo true)"

  # 构建环境已初始化标志：没有它 make 会重走 prereq / prepare 阶段。
  mkdir -p tmp
  echo "1" > tmp/.build
  touch staging_dir/.prepared staging_dir/host/.prereq-build tmp/.build 2>/dev/null || true

  # 目录本身也刷一下，避免「目录比内容旧」触发不必要的重建。
  find staging_dir -maxdepth 1 -type d -exec touch {} + 2>/dev/null || true

  echo "已刷新非 target stamp: ${nstamp} 个；已写入 tmp/.build"
  host_self_check
}

case "$CMD" in
  prepare)     cmd_prepare ;;
  freeze)      cmd_freeze ;;
  fingerprint) cmd_fingerprint ;;
  status)      host_self_check ;;
  *)
    echo "用法: $0 {prepare|freeze|fingerprint|status} <openwrt_dir>" >&2
    exit 2
    ;;
esac
