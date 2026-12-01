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

# ===== BORE (Burst-Oriented Response Enhancer) 调度器 =====
# 模式：fix(默认)=启用并把新增字段重排进填充区 / off=不打补丁 / raw=原始布局(危险)
# 也可在 config/config 加一行 bore=off 覆盖，无需改本文件。
_bm="${BORE_MODE:-}"
if [ -z "$_bm" ]; then
  for _c in "${GITHUB_WORKSPACE:-}/config/config" "config/config"; do
    [ -f "$_c" ] && { _bm=$(sed -n 's/^[[:space:]]*bore[[:space:]]*=[[:space:]]*//p' "$_c" | tail -n1 | tr -d '[:space:]'); [ -n "$_bm" ] && break; }
  done
fi
_bm="${_bm:-fix}"

if [ -n "${KERNEL_ROOT:-}" ] && [ -d "$KERNEL_ROOT/common" ]; then
  _kv=$(sed -n 's/^VERSION *= *//p' "$KERNEL_ROOT/common/Makefile" | head -n1)
  _kp=$(sed -n 's/^PATCHLEVEL *= *//p' "$KERNEL_ROOT/common/Makefile" | head -n1)
  if [ "$_bm" = "off" ]; then
    echo "BORE: 已禁用（模式=off），跳过"
  elif [ "${_kv}.${_kp}" != "6.1" ]; then
    echo "BORE: 当前内核 ${_kv}.${_kp}，暂未适配，跳过"
  elif grep -q 'SCHED_BORE' "$KERNEL_ROOT/common/init/Kconfig" 2>/dev/null; then
    echo "BORE: 源码已存在 SCHED_BORE，跳过"
  else
    echo "==== 应用 BORE 调度器补丁 (模式=${_bm}) ===="
    _url="https://raw.githubusercontent.com/firelzrd/bore-scheduler/main/patches/legacy/linux-6.1-bore/0001-linux6.1.y-bore5.1.0.patch"
    rm -f /tmp/bore.patch
    for _i in 1 2 3 4 5; do
      wget -qO /tmp/bore.patch "$_url" && [ -s /tmp/bore.patch ] && break
      sleep 3
    done
    [ -s /tmp/bore.patch ] || { echo "::error::BORE 补丁下载失败"; exit 1; }
    if ! ( cd "$KERNEL_ROOT/common" && patch -p1 --batch --dry-run --forward -F 3 < /tmp/bore.patch ); then
      echo "::error::BORE 补丁与当前源码冲突，见上方 Hunk 输出"
      exit 1
    fi
    ( cd "$KERNEL_ROOT/common" && patch -p1 --batch --no-backup-if-mismatch --forward < /tmp/bore.patch )
    grep -q 'Burst-Oriented Response Enhancer' "$KERNEL_ROOT/common/init/Kconfig" \
      || { echo "::error::BORE 未写入 init/Kconfig"; exit 1; }

    if [ "$_bm" = "fix" ]; then
      # BORE 有两处必须同时处理，缺任一条都开不了机：
      #
      # 1) 结构体布局：BORE 把 8 个字段插在 prev_sum_exec_runtime 之后，会把
      #    nr_migrations/depth/parent/cfs_rq/my_q/runnable_weight 整体后移
      #    32 字节。厂商调度模块（sched_walt/migt/mist/sched_penalty 等）按
      #    原厂头文件编译，偏移位移会让它们在 first_stage_init 加载时 panic。
      #    -> 把这 8 个字段移到 runnable_weight 与 avg 之间的天然填充区。
      #
      # 2) 符号 CRC：CONFIG_MODVERSIONS=y 时内核逐个核对模块 __versions 里的
      #    CRC。struct sched_entity 一旦增删成员，genksyms 展开的 task_struct
      #    及其派生类型随之变化，8152 个导出符号中 5367 个 CRC 改变（含
      #    module_layout），所有厂商模块都会被 "disagrees about version of
      #    symbol" 拒绝加载。
      #    -> 用 #ifndef __GENKSYMS__ 把新增成员屏蔽在 genksyms 之外
      #       （Kbuild 计算 CRC 时预处理会定义 __GENKSYMS__，见
      #       scripts/Makefile.build 的 cmd_gensymtypes_c），使导出符号 CRC
      #       与原厂逐字节一致，同时编译器仍能看到完整布局。
      echo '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' | base64 -d | gzip -d > /tmp/bore_fix.py
      python3 /tmp/bore_fix.py "$KERNEL_ROOT/common/include/linux/sched.h" || exit 1
    else
      echo "::warning::BORE 使用原始布局（模式=${_bm}），sched_walt 等厂商模块会在启动阶段崩溃"
    fi

    if [ -n "${DEFCONFIG:-}" ] && [ -f "$DEFCONFIG" ]; then
      grep -q '^CONFIG_SCHED_BORE' "$DEFCONFIG" || echo "CONFIG_SCHED_BORE=y" >> "$DEFCONFIG"
      echo "已写入 CONFIG_SCHED_BORE=y"
    fi
    echo "==== BORE 处理完成 ===="
  fi
fi
