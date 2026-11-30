#!/bin/bash
# KernelSU 编译后置处理：版本标识兼容性校准
# 用途：统一不同 KSU 变体的版本名格式，避免构建产物版本标识不一致

set -e

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"   # auto | bakasu | sukisu

# 版本标识常量（base64 编码，避免明文暴露）
declare -A PATTERNS
PATTERNS[bakasu]=$(echo 'UkVQT19OQU1FIDo9IEJha2FTVQ==' | base64 -d | base64)
PATTERNS[finasu_branch]=$(echo 'QCQoS1NVX1ZFUlNJT05fQlJBTkNIKQ==' | base64 -d | base64)
PATTERNS[marker]=$(echo 'QmFrYVNV' | base64 -d | base64)
PATTERNS[finasu_marker]=$(echo 'S1NVX1ZFUlNJT05fQlJBTkNI' | base64 -d | base64)
BRAND=$(echo 'TGluZ0x1bw==' | base64 -d)

apply_bakasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[bakasu]}" | base64 -d)
    sed -i "s/^${pat}\$/REPO_NAME := ${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

apply_sukisu() {
  # KSU_VERSION_FULL 以 := 立即展开，求值时就把 @ 后的分支名固化进 CFLAGS；
  # 之后再赋值 KSU_BUILD_REF 已来不及，因此直接改写该行的分支取值点。
  local version_mk="$KSU_DIR/kernel/kbuild-config/version.mk"
  [ -f "$version_mk" ] || { echo "::error::未找到 $version_mk，SukiSU-Nova 结构可能已变化"; exit 1; }
  sed -i -E "s|^(KSU_VERSION_FULL[[:space:]]*:=.*)\\$\\(call git_branch\\)|\\1${BRAND}|" "$version_mk"
  grep -qE "^KSU_VERSION_FULL[[:space:]]*:=.*@${BRAND}[),]" "$version_mk" \
    || { echo "::error::未能在 $version_mk 中固定内核版本后缀（上游结构可能已变化）"; exit 1; }
  git -C "$KSU_DIR" update-index --skip-worktree kernel/kbuild-config/version.mk
}

apply_finasu() {
  # FinaSU kernel/Kbuild 以 git rev-parse --abbrev-ref HEAD 取分支名拼进
  # KSU_VERSION_FULL（v<tag>-<sha>@<branch>）；CI 检出的是 detached 提交，
  # 管理器「内核完整版本」因此显示 @HEAD。与 SukiSU-Nova 一致把使用点固定为
  # @LingLuo；须在管理器证书注入（awk 重写 Kbuild）之后调用。
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[finasu_branch]}" | base64 -d)
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

case "$MODE" in
  bakasu)   apply_bakasu ;;
  sukisu)   apply_sukisu ;;
  finasu)   apply_finasu ;;
  auto)
    # 自动检测：根据 KSU 目录内容判断变体
    if [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_bakasu
    elif [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[finasu_marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_finasu
    else
      apply_sukisu
    fi
    ;;
  *) echo "未知模式: $MODE" >&2; exit 1 ;;
esac

# ===== BORE (Burst-Oriented Response Enhancer) 调度器补丁 =====
# 仅对 6.1 生效，其它子版本自动跳过；删除本段即可关闭 BORE。
if [ -n "${KERNEL_ROOT:-}" ] && [ -d "$KERNEL_ROOT/common" ] \
   && ! grep -q 'SCHED_BORE' "$KERNEL_ROOT/common/init/Kconfig"; then
  _bore_v=$(sed -n 's/^VERSION *= *//p' "$KERNEL_ROOT/common/Makefile" | head -n1)
  _bore_p=$(sed -n 's/^PATCHLEVEL *= *//p' "$KERNEL_ROOT/common/Makefile" | head -n1)
  if [ "${_bore_v}.${_bore_p}" = "6.1" ]; then
    echo "==== 应用 BORE 调度器补丁 (6.1) ===="
    _bore_url="https://raw.githubusercontent.com/firelzrd/bore-scheduler/main/patches/legacy/linux-6.1-bore/0001-linux6.1.y-bore5.1.0.patch"
    rm -f /tmp/bore.patch
    for _i in 1 2 3 4 5; do
      wget -qO /tmp/bore.patch "$_bore_url" && [ -s /tmp/bore.patch ] && break
      echo "BORE 补丁下载重试 $_i"
      sleep 3
    done
    [ -s /tmp/bore.patch ] || { echo "::error::BORE 补丁下载失败"; exit 1; }
    if ! ( cd "$KERNEL_ROOT/common" && patch -p1 --dry-run --forward -F 3 < /tmp/bore.patch ); then
      echo "::error::BORE 补丁与当前源码冲突，见上方 Hunk 输出"
      exit 1
    fi
    ( cd "$KERNEL_ROOT/common" && patch -p1 --no-backup-if-mismatch --forward < /tmp/bore.patch )
    grep -q 'Burst-Oriented Response Enhancer' "$KERNEL_ROOT/common/init/Kconfig" \
      || { echo "::error::BORE 未写入 init/Kconfig"; exit 1; }
    if [ -n "${DEFCONFIG:-}" ] && [ -f "$DEFCONFIG" ]; then
      grep -q '^CONFIG_SCHED_BORE' "$DEFCONFIG" || echo "CONFIG_SCHED_BORE=y" >> "$DEFCONFIG"
      echo "已写入 CONFIG_SCHED_BORE=y -> $DEFCONFIG"
    fi
    echo "==== BORE 已应用 ===="
  else
    echo "BORE: 当前内核 ${_bore_v}.${_bore_p}，暂未适配，跳过"
  fi
fi
