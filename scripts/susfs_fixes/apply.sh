#!/usr/bin/env bash
# 应用 SUSFS 补丁及各内核版本所需的上下文修复
#
# 依赖环境变量：
#   ANDROID_VERSION KERNEL_VERSION KSU_VARIANT OS_PATCH_LEVEL SUB_LEVEL
#   KERNEL_ROOT SUSFS4KSU
# 调用前必须将工作目录设为 $KERNEL_ROOT
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cd "$KERNEL_ROOT"
echo "应用 SUSFS 补丁..."

SUSFS_PATCH="50_add_susfs_in_gki-$ANDROID_VERSION-$KERNEL_VERSION.patch"
cp "$SUSFS4KSU/kernel_patches/$SUSFS_PATCH" ./common/
cp "$SUSFS4KSU"/kernel_patches/fs/* ./common/fs/
cp "$SUSFS4KSU"/kernel_patches/include/linux/* ./common/include/linux/

source "$SCRIPT_DIR/driver.sh"

cd "$KERNEL_ROOT/common"
CURRENT_SUB="$SUB_LEVEL"
if [[ ! "$CURRENT_SUB" =~ ^[0-9]+$ ]]; then
  CURRENT_SUB=99999
fi

source "$SCRIPT_DIR/prepare.sh"

PATCH_OUTPUT=""
PATCH_STATUS=0
if PATCH_OUTPUT=$(patch --batch --forward -p1 < "$SUSFS_PATCH" 2>&1); then
  PATCH_STATUS=0
else
  PATCH_STATUS=$?
fi
printf '%s\n' "$PATCH_OUTPUT"
if [ "$PATCH_STATUS" -ne 0 ]; then
  if grep -qiE 'malformed patch|only garbage was found|unexpectedly ends|can.t find file to patch|no file to patch|patch: \*\*\*\*' <<< "$PATCH_OUTPUT"; then
    echo "::error::SUSFS 主补丁格式错误或目标文件缺失"
    exit 1
  fi
  if ! grep -qE 'Hunk .* FAILED|Reversed \(or previously applied\)|Skipping patch' <<< "$PATCH_OUTPUT"; then
    echo "::error::SUSFS 主补丁以未识别的错误退出（状态 $PATCH_STATUS）"
    exit 1
  fi
  echo "::warning::SUSFS 主补丁存在上下文差异，继续执行已知兼容修复，结尾会检查所有剩余拒绝文件"
fi

source "$SCRIPT_DIR/compat.sh"
source "$SCRIPT_DIR/finish.sh"

# 守护：主补丁若再次因上下文漂移漏掉 susfs_def.h，在这里给出可读错误，
# 而不是等到编译 fs/proc/task_mmu.c 时才报一串 SUSFS_IS_INODE_* 隐式声明
for SUSFS_SRC in fs/proc/task_mmu.c fs/namespace.c; do
  [[ -f "$SUSFS_SRC" ]] || continue
  if grep -qE 'SUSFS_IS_INODE_|CL_COPY_MNT_NS' "$SUSFS_SRC" \
    && ! grep -qF '#include <linux/susfs_def.h>' "$SUSFS_SRC"; then
    echo "::error::$SUSFS_SRC 使用了 SUSFS 宏但缺少 linux/susfs_def.h，主补丁 hunk 未应用"
    exit 1
  fi
done

# Do not hide a failed scan behind a successful mapfile process substitution.
rejects=$(python3 "$SCRIPT_DIR/list_rejects.py" "$KERNEL_ROOT")
if [[ -n "$rejects" ]]; then
  echo "::error::SUSFS 补丁修复后仍有未解决的 .rej 文件"
  printf '%s\n' "$rejects"
  exit 1
fi
