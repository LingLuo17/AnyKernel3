#!/usr/bin/env bash
# Prepare GKI source and patch context. Sourced by apply.sh.

# 兼容缺少 VMA padding 接口的 5.10.66～209、5.15.74～144 和 6.1.25～68
if grep -qF 'VMA_PAD_START(vma)' "$SUSFS_PATCH" \
  && ! grep -Rqs 'VMA_PAD_START' ./include/linux; then
  echo "目标内核未提供 VMA_PAD_START，使用 vma->vm_end 兼容 SUSFS OPEN_REDIRECT"
  sed -i 's/VMA_PAD_START(vma)/vma->vm_end/g' "$SUSFS_PATCH"
fi

adjust_legacy_fdinfo_context() {
  sed -i '/^[[:space:]]*\/\*$/,/^[[:space:]]*u32 mask = mark->mask & IN_ALL_EVENTS;$/d' fs/notify/fdinfo.c
  perl -i -pe 's/\bmask,\s*mark->ignored_mask/inotify_mark_user_mask(mark)/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:%x/ignored_mask:0/g' fs/notify/fdinfo.c
}

restore_legacy_fdinfo_context() {
  perl -i -pe 's/^(\s+if \(inode\) \{)/$1\n\t\t\/\*\n\t\t * IN_ALL_EVENTS represents all of the mask bits\n\t\t * that we expose to userspace.  There is at\n\t\t * least one bit (FS_EVENT_ON_CHILD) which is\n\t\t * used only internally to the kernel.\n\t\t *\/\n\t\tu32 mask = mark->mask & IN_ALL_EVENTS;/m' fs/notify/fdinfo.c
  perl -i -pe 's/\binotify_mark_user_mask\(mark\)/mask, mark->ignored_mask/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:0/ignored_mask:%x/g' fs/notify/fdinfo.c
}

# 临时调整旧内核源码上下文，使 SUSFS 主补丁可以匹配
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "临时调整 Android 12 5.10 fdinfo.c 上下文"
    adjust_legacy_fdinfo_context
  fi
fi

# Android 13 的 5.10.107 仍使用旧式 fdinfo 上下文，与 Android 12 旧版本相同
if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.10" && "$CURRENT_SUB" -le 107 ]]; then
  echo "临时调整 Android 13 5.10 fdinfo.c 上下文"
  adjust_legacy_fdinfo_context
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "临时调整 Android 13 5.15 namespace.c/open.c/fdinfo.c 上下文"
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/namespace.c; then
      sed -i '/^#include <linux\/shmem_fs.h>$/a #include <linux/mnt_idmapping.h>' fs/namespace.c
    fi
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/open.c; then
      sed -i '/^#include <linux\/compat.h>$/a #include <linux/mnt_idmapping.h>' fs/open.c
    fi
    adjust_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]] && ! grep -qF '#include <trace/hooks/sched.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 sched.h 上下文"
    sed -i '/^#include <trace\/events\/oom.h>$/a #include <trace/hooks/sched.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 dma-buf.h 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -ge 157 ]]; then
    echo "临时调整 Android 14 6.1 namespace.c 上下文"
    sed -i '/^#include <trace\/hooks\/blk.h>$/d' fs/namespace.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 15 6.6 base.c 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]] && ! grep -qF '#include <linux/zswap.h>' mm/memory.c; then
    echo "临时调整 Android 15 6.6 memory.c 上下文"
    sed -i '/^#include <linux\/sched\/sysctl.h>$/a #include <linux/zswap.h>' mm/memory.c
  fi
fi

python3 "$SCRIPT_DIR/normalize_patch.py" "$SUSFS_PATCH" "$ANDROID_VERSION-$KERNEL_VERSION"

# 主补丁声明单参数 ksu_handle_sys_read，驱动实现为三参数；统一签名避免 ThinLTO/CFI 跨编译单元类型冲突
if grep -qF 'void ksu_handle_sys_read(unsigned int fd, char __user **buf_ptr, size_t *count_ptr)' \
    "$KERNEL_ROOT/KernelSU/kernel/runtime/ksud_integration.c" 2>/dev/null; then
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import sys

path = sys.argv[1]
s = open(path, encoding="utf-8", errors="surrogateescape").read()
old_decl = "void ksu_handle_sys_read(unsigned int fd);"
new_decl = "void ksu_handle_sys_read(unsigned int fd, char __user **buf_ptr, size_t *count_ptr);"
old_call = "ksu_handle_sys_read(fd);"
new_call = "ksu_handle_sys_read(fd, NULL, NULL);"
if s.count(old_decl) != 1 or s.count(old_call) != 1:
    raise SystemExit("::error::50_add 中 ksu_handle_sys_read 声明/调用形态异常")
s = s.replace(old_decl, new_decl, 1).replace(old_call, new_call, 1)
open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n").write(s)
print("ksu_handle_sys_read 声明与调用已对齐驱动三参数原型")
PYEOF
fi

# pershoot selinux_hide.c 的函数指针在 6.6+ 需显式与 NULL 比较，规避 -Werror=pointer-bool-conversion
SELINUX_HIDE_C="$KERNEL_ROOT/KernelSU/kernel/feature/selinux_hide.c"
if [ -f "$SELINUX_HIDE_C" ] && grep -qF 'static void (*security_dump_masked_av_fn)' "$SELINUX_HIDE_C"; then
  sed -i 's/if (security_dump_masked_av_fn)/if (security_dump_masked_av_fn != NULL)/g; s/if (context_struct_compute_av_fn)/if (context_struct_compute_av_fn != NULL)/g' "$SELINUX_HIDE_C"
  echo "已修正 selinux_hide.c 函数指针 NULL 比较"
fi
