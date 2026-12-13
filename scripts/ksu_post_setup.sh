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
  # builtin 拆分出 kbuild-config/version.mk；main 仍在 kernel/Kbuild。
  # KSU_VERSION_FULL 以 := 立即展开，求值时就把 @ 后的分支名固化进 CFLAGS；
  # 之后再赋值 KSU_BUILD_REF 已来不及，因此直接改写该行的分支取值点。
  local version_file="$KSU_DIR/kernel/Kbuild"
  local version_target="Kbuild"
  if [ -f "$KSU_DIR/kernel/kbuild-config/version.mk" ]; then
    version_file="$KSU_DIR/kernel/kbuild-config/version.mk"
    version_target="kbuild-config/version.mk"
  fi
  [ -f "$version_file" ] || { echo "::error::未找到 $version_file，SukiSU-Nova 结构可能已变化"; exit 1; }
  sed -i -E "s|^(KSU_VERSION_FULL[[:space:]]*:=.*)\\\$\(call git_branch\)|\1${BRAND}|" "$version_file"
  grep -qE "^KSU_VERSION_FULL[[:space:]]*:=.*@${BRAND}[),]" "$version_file" \
    || { echo "::error::未能在 $version_file 中固定内核版本后缀（上游结构可能已变化）"; exit 1; }
  # 浅克隆场景禁止编译期触发 git fetch --unshallow，并直接固定提交计数与正式版号
  sed -i '/fetch --unshallow/d' "$version_file"
  if [[ "${SUKISU_MAIN_COMMIT_COUNT:-}" =~ ^[0-9]+$ ]]; then
    sed -i -E "s|^RELEASE_COMMITS[[:space:]]*:=.*|RELEASE_COMMITS := ${SUKISU_MAIN_COMMIT_COUNT}|" "$version_file"
  fi
  if [ -n "${SUKISU_RELEASE_TAG:-}" ]; then
    sed -i -E "s|^KSU_RELEASE_VER[[:space:]]*:=.*|KSU_RELEASE_VER := ${SUKISU_RELEASE_TAG}|" "$version_file"
  fi
  git -C "$KSU_DIR" update-index --skip-worktree "kernel/$version_target"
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
