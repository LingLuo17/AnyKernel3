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
      # BORE 原本把 8 个字段插在 prev_sum_exec_runtime 之后，会把 nr_migrations/
      # depth/parent/cfs_rq/my_q/runnable_weight 整体后移 32 字节。厂商调度模块
      # （sched_walt/migt/mist 等）按原厂头文件编译，偏移位移会在启动阶段 panic。
      # 下面把 BORE 字段移到 runnable_weight 与 avg 之间的填充区，还原所有偏移。
      echo 'aW1wb3J0IHJlLCBzeXMKCnAgPSBzeXMuYXJndlsxXQpzID0gb3BlbihwLCBlbmNvZGluZz0ndXRmLTgnKS5yZWFkKCkKCiMgMSkg5a6a5L2NIEJPUkUg5a2X5q615Z2XCm0gPSByZS5zZWFyY2gocidcbigjaWZkZWYgQ09ORklHX1NDSEVEX0JPUkVcbi4qP1xuI2VuZGlmIC8vIENPTkZJR19TQ0hFRF9CT1JFKVxuJywgcywgcmUuUykKaWYgbm90IG06CiAgICBwcmludCgnRVJST1I6IHNjaGVkLmgg5Lit5pyq5om+5YiwIEJPUkUg5a2X5q615Z2XJykKICAgIHN5cy5leGl0KDEpCmIgPSBtLmdyb3VwKDEpCmlmICdidXJzdF90aW1lJyBub3QgaW4gYiBvciAnY2hpbGRfYnVyc3RfbGFzdF9jYWNoZWQnIG5vdCBpbiBiOgogICAgcHJpbnQoJ0VSUk9SOiBCT1JFIOWtl+auteWdl+WGheWuueW8guW4uCcpCiAgICBzeXMuZXhpdCgxKQoKIyAyKSDku44gcHJldl9zdW1fZXhlY19ydW50aW1lIOS5i+WQjuaRmOmZpApzMiA9IHMucmVwbGFjZSgnXG4nICsgYiArICdcblxuXHR1NjRcdFx0XHRcdG5yX21pZ3JhdGlvbnM7JywgJ1xuXG5cdHU2NFx0XHRcdFx0bnJfbWlncmF0aW9uczsnLCAxKQppZiBzMiA9PSBzOgogICAgcHJpbnQoJ0VSUk9SOiDmnKrog73ku47nu5PmnoTkvZPkuK3mrrXmkZjpmaQgQk9SRSDlnZcnKQogICAgc3lzLmV4aXQoMSkKCiMgMykg5o+S5YiwIHNjaGVkX2F2ZyDkuYvliY3vvIhydW5uYWJsZV93ZWlnaHQg5omA5ZyoICNlbmRpZiDkuYvlkI7vvIkKYSA9IHJlLnNlYXJjaChyJ1xuI2VuZGlmXG5cbigjaWZkZWYgQ09ORklHX1NNUFxuXHQvXCpcblx0IFwqIFBlciBlbnRpdHkgbG9hZCBhdmVyYWdlIHRyYWNraW5nXC4pJywgczIpCmlmIG5vdCBhOgogICAgcHJpbnQoJ0VSUk9SOiDmnKrmib7liLAgc2NoZWRfYXZnIOmUmueCuScpCiAgICBzeXMuZXhpdCgxKQpzMyA9IHMyWzphLnN0YXJ0KDEpXSArICdcblx0LyogQk9SRTog5paw5aKe5a2X5q61572u5LqO5aGr5YWF5Yy677yM5L+d5oyB5Y6f5pyJ5a2X5q615YGP56e7ICovXG4nICsgYiArICdcbicgKyBzMlthLnN0YXJ0KDEpOl0Kb3BlbihwLCAndycsIGVuY29kaW5nPSd1dGYtOCcpLndyaXRlKHMzKQoKIyA0KSDmoKHpqozvvJpCT1JFIOW/hemhu+S9jeS6jiBjZnNfcnEg5LmL5ZCO44CBYXZnIOS5i+WJjQppID0gczMuaW5kZXgoJ3N0cnVjdCBzY2hlZF9lbnRpdHkgeycpCmJvZHkgPSBzM1tpOnMzLmluZGV4KCdcbn07JywgaSldCmliID0gYm9keS5maW5kKCcjaWZkZWYgQ09ORklHX1NDSEVEX0JPUkUnKQppYyA9IGJvZHkuZmluZCgnKmNmc19ycTsnKQppciA9IGJvZHkuZmluZCgncnVubmFibGVfd2VpZ2h0OycpCmlhID0gYm9keS5maW5kKCdzdHJ1Y3Qgc2NoZWRfYXZnJykKb2sgPSBpYyA+PSAwIGFuZCBpciA+PSAwIGFuZCBpYSA+PSAwIGFuZCBpYyA8IGlyIDwgaWIgPCBpYQpwcmludCgn5biD5bGA5qCh6aqMIGNmc19ycT0lZCBydW5uYWJsZV93ZWlnaHQ9JWQgQk9SRT0lZCBhdmc9JWQgLT4gJXMnCiAgICAgICUgKGljLCBpciwgaWIsIGlhLCAnT0snIGlmIG9rIGVsc2UgJ0ZBSUwnKSkKaWYgbm90IG9rOgogICAgcHJpbnQoJ0VSUk9SOiBCT1JFIOWtl+auteS9jee9rumUmeivr++8jHNjaGVkX2VudGl0eSDluIPlsYDmnKrov5jljp/vvIznpoHmraLnu6fnu60nKQogICAgc3lzLmV4aXQoMSkK' | base64 -d > /tmp/bore_reorder.py
      python3 /tmp/bore_reorder.py "$KERNEL_ROOT/common/include/linux/sched.h" || exit 1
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
