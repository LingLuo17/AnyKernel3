#!/usr/bin/env bash
# 应用 SUSFS 补丁及各内核版本所需的上下文修复
#
# 依赖环境变量：
#   ANDROID_VERSION KERNEL_VERSION KSU_VARIANT OS_PATCH_LEVEL SUB_LEVEL
#   KERNEL_ROOT SUSFS4KSU KERNEL_PATCHES LEGACY_SUKISU_CONFIG
# 调用前必须将工作目录设为 $KERNEL_ROOT
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 列出当前目录下不属于上游的 .rej（相对路径，已排序）。
# 上游分支可能自带已提交的 .rej（如 android15-6.6-2026-04 的 mm/rmap.c.rej，
# 是上游解决合并冲突时的残留），那不是本补丁的冲突；但 patch 失败时会覆盖同名文件，
# 所以只有「被 git 跟踪且未改动」的才视为上游自带。
# 不在 git 仓库里（本地验证）时 git 命令为空，退回全部 .rej
list_upstream_rej() {
  git ls-files -- '*.rej' 2>/dev/null | while IFS= read -r f; do
    git diff --quiet -- "$f" 2>/dev/null && echo "$f"
  done
}
list_untracked_rej() {
  comm -23 \
    <(find . -type f -name '*.rej' | sed 's|^\./||' | sort) \
    <(list_upstream_rej | sort)
}

echo "应用 SUSFS 补丁..."

SUSFS_PATCH="50_add_susfs_in_gki-$ANDROID_VERSION-$KERNEL_VERSION.patch"
cp "$SUSFS4KSU/kernel_patches/$SUSFS_PATCH" ./common/
cp "$SUSFS4KSU"/kernel_patches/fs/* ./common/fs/
cp "$SUSFS4KSU"/kernel_patches/include/linux/* ./common/include/linux/

# FinaSU 上游自 cdf8711a + 5b83330b（2026-10-23）起树内原生集成 SUSFS，官方
# docs/builtin-integration.md 明确要求**不要**应用 susfs4ksu 的
# 10_enable_susfs_for_ksu.patch（该补丁面向上游 KernelSU 手动钩子模型，会把
# hook/tp_marker.o 等编译单元移出 Kbuild，而 FinaSU 的 kprobe 模型仍引用这些
# 符号，驱动侧一旦打补丁就会在 vmlinux 链接阶段报 undefined symbol）。
# 至此 FinaSU 与 SukiSU-Nova/BakaSU 形态一致：驱动侧不打补丁；差异仅在于 FinaSU
# 的原生集成较新，这里顺带校验其结构（内核侧 50_add 主补丁的内联钩子依赖
# 这些入口点/符号），漂移时立即报错而不是静默退化。
verify_finasu_native_susfs() {
  local FINASU_KSU="$KERNEL_ROOT/KernelSU/kernel"
  local OPT SYM

  if [ ! -f "$FINASU_KSU/extension/susfs.c" ]; then
    echo "::error::FinaSU 未包含原生 SUSFS 集成（缺少 KernelSU/kernel/extension/susfs.c）。" >&2
    echo "::error::当前检出的 FinaSU 早于 5b83330b（2026-10-23），或上游结构再次变化；" >&2
    echo "::error::旧的 10_enable 驱动侧补丁方案已随上游原生集成废弃，请确认 ksuCommit 指向最新 Release。" >&2
    exit 1
  fi

  # Kconfig 自带完整 KSU_SUSFS 菜单（「添加 SUSFS 配置」写入的 CONFIG_KSU_SUSFS*
  # 必须全部有对应定义，否则 olddefconfig 会静默丢弃）
  for OPT in KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT \
             KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
             KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP; do
    grep -q "^config $OPT\$" "$FINASU_KSU/Kconfig" \
      || { echo "::error::FinaSU Kconfig 缺少 config $OPT（上游结构可能已变化）" >&2; exit 1; }
  done

  # extension/susfs.c 提供 50_add 主补丁在 fs/exec.c 内联调用的入口点；
  # preinit 入口在较新 FinaSU 中已移到 kernel/preinit/preinit.c，兼容旧布局。
  for SYM in ksu_handle_execveat ksu_handle_execveat_sucompat ksu_handle_post_execveat_sucompat; do
    grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/extension/susfs.c" \
      || { echo "::error::FinaSU extension/susfs.c 缺少全局入口点: $SYM" >&2; exit 1; }
  done

  for SYM in ksu_setup_preinit_file ksu_preinit_handle_post_execveat; do
    if grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/preinit/preinit.c" 2>/dev/null; then
      continue
    fi
    grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/extension/susfs.c" \
      || { echo "::error::FinaSU 缺少全局入口点: $SYM（已检查 preinit/preinit.c 与 extension/susfs.c）" >&2; exit 1; }
  done

  # 三参数 SUSFS 实现（内核侧 kernel/sys.c 的 3 参调用依赖该签名）
  grep -q '^int ksu_handle_setresuid(uid_t ruid, uid_t euid, uid_t suid)$' "$FINASU_KSU/hook/setuid_hook.c" \
    || { echo "::error::FinaSU setuid_hook.c 缺少三参数 ksu_handle_setresuid（上游结构可能已变化）" >&2; exit 1; }

  # my_* 符号已全局导出（6.6/6.12 主补丁在 security/selinux/{hooks,selinuxfs}.c 内联调用）
  for SYM in my_write_context my_write_access my_setprocattr; do
    if [ "$SYM" = "my_setprocattr" ]; then
      grep -qE '^(KSU_SETPROCATTR_LINKAGE )?int (__nocfi )?my_setprocattr\(const char \*name, void \*value, size_t size\)$' "$FINASU_KSU/feature/selinux_hide.c" \
        || { echo "::error::FinaSU selinux_hide.c 未定义 my_setprocattr（SUSFS 内联 SELinux 钩子将无法链接）" >&2; exit 1; }
    else
      grep -qE "^(ssize_t|int) $SYM\(" "$FINASU_KSU/feature/selinux_hide.c" \
        || { echo "::error::FinaSU selinux_hide.c 未全局导出 $SYM（SUSFS 内联 SELinux 钩子将无法链接）" >&2; exit 1; }
    fi
  done

  # susfs_init() 由驱动 init 原生调用
  grep -q 'susfs_init();' "$FINASU_KSU/core/init.c" \
    || { echo "::error::FinaSU init.c 未调用 susfs_init()（上游结构可能已变化）" >&2; exit 1; }

  echo "FinaSU 原生 SUSFS 集成校验通过"
}

# FinaSU selinux_hide.c 的 cap_capable_fn / audit_log_n_untrustedstring_fn /
# security_validate_transition_fn 声明位于条件块外，但其唯一使用点
# my_inode_setxattr() 与 selinux_hide_init() 中的符号解析赋值都在
# #ifndef CONFIG_KSU_SUSFS 分支内。SUSFS 构建下三者成为未使用变量，
# clang -Werror,-Wunused-variable 直接中断编译。把声明包进同名条件，
# 与使用点保持一致；非 SUSFS 构建不受影响。上游已自行修复时跳过。
fix_finasu_selinux_hide_decls() {
  local f="$KERNEL_ROOT/KernelSU/kernel/feature/selinux_hide.c"
  [ -f "$f" ] || return 0
  grep -q 'cap_capable_fn' "$f" || return 0
  python3 - "$f" <<'PYEOF'
import re, sys

path = sys.argv[1]
s = open(path, encoding="utf-8", errors="surrogateescape").read()

# 三个声明的完整文本（含 6.6 版本分岔的 #if/#else/#endif）
pat = re.compile(
    r"static int \(\*cap_capable_fn\)[^\n]*\n[^\n]*\n"
    r"static void \(\*audit_log_n_untrustedstring_fn\)[^\n]*\n"
    r"#if LINUX_VERSION_CODE >= KERNEL_VERSION\(6, 6, 0\)\n"
    r"static int \(\*security_validate_transition_fn\)[^\n]*\n"
    r"#else\n"
    r"static int \(\*security_validate_transition_fn\)[^\n]*\n[^\n]*\n"
    r"#endif\n"
)
m = pat.search(s)
if not m:
    if "#ifndef CONFIG_KSU_SUSFS\nstatic int (*cap_capable_fn)" in s:
        print("selinux_hide.c: declarations already guarded, skip")
        sys.exit(0)
    print("::error::selinux_hide.c: 未找到预期的三处函数指针声明（上游结构可能已变化）", file=sys.stderr)
    sys.exit(1)

s = s[:m.start()] + "#ifndef CONFIG_KSU_SUSFS\n" + m.group(0) + "#endif\n" + s[m.end():]
open(path, "w", encoding="utf-8", errors="surrogateescape").write(s)
print("selinux_hide.c: wrapped cap_capable/audit_log/security_validate_transition declarations in #ifndef CONFIG_KSU_SUSFS")
PYEOF
}

apply_ksu_susfs_patch() (
  local patch="$2" rev
  local files=(kernel/feature/selinux_hide.c kernel/selinux/rules.c)
  cd "$1" || return 1

  # KernelSU #4128、#4129、#4141 改动了旧版 10_enable 要替换的代码。
  # 只匹配已知的补丁和文件版本，将上下文修正与原补丁交给同一次 git apply。
  # 这样无需切换 KernelSU 版本，也不会在补丁失败时留下回退过的文件。
  if ! git apply --check --whitespace=nowarn "$patch" 2>/dev/null &&
     grep -Fxq 'index 9d4dd6ff..a9ed3bb1 100644' "$patch" &&
     grep -Fxq 'index fe4cfd6b..090c9c12 100644' "$patch"; then
    for rev in a3958a6a 3a9ade2f 28e7f5ed; do
      if git diff --quiet "$rev" -- "${files[@]}" 2>/dev/null; then
        echo "KernelSU: 按 $rev 的文件版本适配 10_enable 补丁上下文"
        { git diff --no-renames "$rev" a142d896 -- "${files[@]}" && cat "$patch"; } |
          git apply --whitespace=nowarn -
        return
      fi
    done
  fi
  git apply --whitespace=nowarn "$patch"
)

verify_official_susfs_driver() {
  local LABEL="$1"
  local KDIR="$KERNEL_ROOT/KernelSU/kernel"
  local OPT
  for OPT in KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT \
             KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
             KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP \
             KSU_SUSFS_PRIORITY_UID_FILTER; do
    grep -qx "config $OPT" "$KDIR/Kconfig" \
      || { echo "::error::$LABEL Kconfig 缺少 config $OPT" >&2; exit 1; }
  done
  grep -q 'susfs_init();' "$KDIR/core/init.c" \
    || { echo "::error::$LABEL core/init.c 未调用 susfs_init()" >&2; exit 1; }
  grep -qE '^int ksu_handle_setresuid\(uid_t ruid, uid_t euid, uid_t suid\)' "$KDIR/hook/setuid_hook.c" \
    || { echo "::error::$LABEL setuid_hook.c 缺少三参数 ksu_handle_setresuid" >&2; exit 1; }

  echo "$LABEL SUSFS 驱动集成校验通过"
}

case "$KSU_VARIANT" in
  "SukiSU-Nova"|"BakaSU")
    echo "SukiSU-Nova/BakaSU 使用内置 SUSFS 支持"
    ;;
  "FinaSU")
    echo "FinaSU 使用树内原生 SUSFS 集成（驱动侧不打补丁，形态同 SukiSU-Nova/BakaSU）"
    verify_finasu_native_susfs
    fix_finasu_selinux_hide_decls
    ;;
  "KernelSU")
    echo "KernelSU: 应用 SUSFS 驱动补丁 10_enable_susfs_for_ksu.patch"
    KSU_DRV="$KERNEL_ROOT/KernelSU"
    TEN_PATCH="$SUSFS4KSU/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
    [ -f "$TEN_PATCH" ] || { echo "::error::缺少 $TEN_PATCH" >&2; exit 1; }
    if ! grep -qx 'config KSU_SUSFS' "$KSU_DRV/kernel/Kconfig"; then
      python3 - "$KSU_DRV" <<'PYEOF'
import os, sys

root = sys.argv[1]
pairs = [
    ("kernel/hook/setuid_hook.c",
     "        ksu_seccomp_allow_cache(current->seccomp.filter, __NR_reboot);\n"
     "        ksu_set_task_tracepoint_flag(current);\n"
     "        spin_unlock_irq(&current->sighand->siglock);\n\n"
     "        ksu_install_fd();",
     "        ksu_seccomp_allow_cache(current->seccomp.filter, __NR_reboot);\n"
     "        spin_unlock_irq(&current->sighand->siglock);\n\n"
     "        ksu_mark_task(current, true);\n"
     "        ksu_install_fd();"),
    ("kernel/hook/setuid_hook.c",
     "        ksu_set_task_tracepoint_flag(current);\n"
     "    } else {\n"
     "        ksu_clear_task_tracepoint_flag_if_needed(current);",
     "        ksu_mark_task(current, true);\n"
     "    } else {\n"
     "        ksu_unmark_current();"),
    ("kernel/policy/app_profile.c",
     "    for_each_thread (p, t) {\n"
     "        ksu_set_task_tracepoint_flag(t);\n"
     "    }",
     "    rcu_read_lock();\n"
     "    for_each_thread (p, t) {\n"
     "        ksu_mark_task(t, true);\n"
     "    }\n"
     "    rcu_read_unlock();"),
]
for rel, old, new in pairs:
    p = os.path.join(root, rel)
    s = open(p, encoding="utf-8").read()
    if new in s and old not in s:
        continue
    if s.count(old) != 1:
        raise SystemExit(f"::error::{rel}: 10_enable 前置上下文不匹配")
    open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new, 1))
PYEOF
      if ! apply_ksu_susfs_patch "$KSU_DRV" "$TEN_PATCH"; then
        echo "::error::KernelSU 应用 10_enable_susfs_for_ksu.patch 失败"
        exit 1
      fi
      if find "$KSU_DRV" -name '*.rej' -print -quit | grep -q .; then
        echo "::error::KernelSU 10_enable 补丁产生了 .rej 冲突文件"
        exit 1
      fi
    fi
    verify_official_susfs_driver "KernelSU"
    ;;
  "KernelSU-Next")
    echo "KernelSU-Next: 校验并适配 pershoot dev-susfs 原生 SUSFS 驱动"
    # 管理器使用官方 APK：UAPI 版本上报对齐所选官方提交，SUSFS 模式下钩子类型显示为 Inline (SuSFS)
    python3 - "$KERNEL_ROOT/KernelSU/kernel/supercall/dispatch.c" "${KSU_UAPI:-7}" <<'PYEOF'
import sys

path, uapi = sys.argv[1], sys.argv[2]
if not uapi.isdigit():
    raise SystemExit("::error::KSU_UAPI 不是有效数字: " + uapi)
s = open(path, encoding="utf-8", errors="surrogateescape").read()

old_uapi = "    cmd.uapi_version = KERNEL_SU_UAPI_VERSION;"
if s.count(old_uapi) != 1:
    raise SystemExit("::error::dispatch.c: uapi_version anchor mismatch")
s = s.replace(old_uapi, "    cmd.uapi_version = " + uapi + ";", 1)

old_mode = (
    "#elif defined(CONFIG_HAVE_SYSCALL_TRACEPOINTS) || defined(CONFIG_KPROBES)\n"
    "    strscpy(cmd.mode, \"Hybrid\", sizeof(cmd.mode));\n"
    "#else\n"
    "    strscpy(cmd.mode, \"Inline\", sizeof(cmd.mode));\n"
    "#endif\n"
)
new_mode = (
    "#else\n"
    "    strscpy(cmd.mode, \"Inline (SuSFS)\", sizeof(cmd.mode));\n"
    "#endif\n"
)
if s.count(old_mode) != 1:
    raise SystemExit("::error::dispatch.c: hook mode anchor mismatch")
s = s.replace(old_mode, new_mode, 1)
open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n").write(s)
print(f"dispatch.c: UAPI 已对齐为 {uapi}，SUSFS 钩子模式显示为 Inline (SuSFS)")
PYEOF
    verify_official_susfs_driver "KernelSU-Next"
    ;;
esac

# 10_enable 会重写 setuid_hook.c，等各变体的 SUSFS 驱动就绪后再保留过滤器。
case "$KSU_VARIANT" in
  KernelSU|KernelSU-Next|SukiSU-Nova)
    python3 "$SCRIPT_DIR/preserve_seccomp.py" "$KSU_VARIANT" "$KERNEL_ROOT/KernelSU/kernel/hook/setuid_hook.c"
    ;;
esac

cd "$KERNEL_ROOT/common"
CURRENT_SUB="$SUB_LEVEL"
if [[ ! "$CURRENT_SUB" =~ ^[0-9]+$ ]]; then
  CURRENT_SUB=99999
fi

# ---- susfs4ksu R28 getpriority/priority uid filter 开关归一化 ----
# 旧版驱动未定义该选项，但无条件调用辅助函数，导致 clang 的未使用函数和
# 隐式声明检查中断构建。仅为这些旧版保留 CONFIG_KSU_SUSFS 兜底；
# 新版 SukiSU-Nova/BakaSU/FinaSU 已原生提供该选项，必须保留其独立开关。
normalize_priority_uid_filter_guard() {
  if grep -RqsE '^[[:space:]]*config[[:space:]]+KSU_SUSFS_PRIORITY_UID_FILTER([[:space:]]|$)' \
    "$KERNEL_ROOT/KernelSU/kernel/Kconfig"; then
    echo "驱动已原生支持 PRIORITY_UID_FILTER，保留独立配置"
    return 0
  fi

  local f
  # 主补丁中的 +#ifdef/+#endif 行（不触碰上下文行，hunk 行数不变，可正常应用）
  [[ -f "$SUSFS_PATCH" ]] \
    && sed -i -E '/^[+ ]*#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$SUSFS_PATCH"
  # 已拷贝进内核树的源码与头文件
  for f in fs/susfs.c include/linux/susfs.h; do
    [[ -f "$f" ]] || continue
    sed -i -E '/^#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$f"
  done
}

normalize_priority_uid_filter_guard
echo "已把 PRIORITY_UID_FILTER 开关归一化为 CONFIG_KSU_SUSFS"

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
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le 43 ]]; then
    echo "临时调整 Android 12 5.10 base.c 上下文"
    perl -i -pe 's/(int|size_t)\s+this_len\s*=\s*min_t\s*\(\s*\1\s*,/size_t this_len = min_t(size_t,/;' fs/proc/base.c
  fi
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
  # 5.15.220(LTS) 原生含 #include <trace/hooks/{mm,blk}.h>。上游 rebase 后
  # 主补丁已把这两行当作 susfs_def.h 插入 hunk 的上下文，旧版「先删后补」的
  # 临时调整反而会让 hunk 整段被拒，故不再删除；缺失上下文的版本由
  # normalize_trace_ctx.py 归一化补丁副本处理。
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

# 6.12 主补丁的 fs/exec.c 首个 hunk 以 `#include <linux/dma-buf.h>`（紧跟 ksm.h）
# 作为插入 susfs_def.h 的上下文锚点。GKI 6.12.58+ 的 exec.c 原生就是这个形态，
# 补丁可直接匹配；6.12.23~38 没有这行 dma-buf.h，hunk 会被整段拒绝，exec.c 因此
# 缺少 susfs_def.h，do_execveat_common() 里的 susfs_is_current_proc_no_su()
# 变成隐式声明，clang -Werror 直接中断编译。
# 仅当源码缺少该上下文时改写补丁副本：丢掉这行陈旧上下文并重算 hunk 行数；
# 源码本身不做任何增删（原「先删 dma-buf.h、事后补到文件头」的错位调整已移除）。
normalize_exec_include_hunk() {
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import re
import sys

path = sys.argv[1]
src = open("fs/exec.c", encoding="utf-8", errors="surrogateescape").read()
if "#include <linux/ksm.h>\n#include <linux/dma-buf.h>" in src:
    print("fs/exec.c 原生含 dma-buf.h 锚点，主补丁可直接匹配，跳过归一化")
    raise SystemExit(0)

with open(path, encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines()

hdr = re.compile(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@')
out, i, dropped = [], 0, 0

while i < len(lines):
    line = lines[i]
    m = hdr.match(line)
    if not m:
        out.append(line)
        i += 1
        continue

    j = i + 1
    body = []
    while j < len(lines) and not lines[j].startswith(("@@", "diff --git")):
        body.append(lines[j])
        j += 1

    # 只处理「插入 susfs_def.h 且以 dma-buf.h 为上下文」的那个 hunk
    if any(l.strip() == "#include <linux/dma-buf.h>" for l in body) \
            and any("susfs_def.h" in l for l in body):
        kept = [l for l in body if l.strip() != "#include <linux/dma-buf.h>"]
        dropped += len(body) - len(kept)
        old = sum(1 for l in kept if l[:1] in (" ", "-"))
        new = sum(1 for l in kept if l[:1] in (" ", "+"))
        line = "@@ -%s,%d +%s,%d @@" % (m.group(1), old, m.group(3), new)
        body = kept

    out.append(line)
    out.extend(body)
    i = j

if dropped:
    with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write("\n".join(out) + "\n")
    print("fs/exec.c 补丁上下文已归一化（移除 %d 行陈旧 dma-buf 上下文）" % dropped)
else:
    print("fs/exec.c 补丁上下文无需归一化")
PYEOF
}

if [[ "$ANDROID_VERSION" == "android16" && "$KERNEL_VERSION" == "6.12" ]]; then
  echo "归一化 Android 16 6.12 主补丁的 fs/exec.c 头文件上下文"
  normalize_exec_include_hunk
fi

# 5.10.275+ / 5.15.226+ LTS 在 vfs_statx() 的 vfs_getattr() 后新增了
# `if (error) goto out_path;`，导致 SUSFS 主补丁中 vfs_statx() 的整段 hunk
# 上下文失配被拒，进而让前一个 hunk 声明的 `fname` 触发 -Werror,-Wunused-variable，
# 同时丢失 ksu_handle_stat 与 SUS_KSTAT 逻辑。按源码实际内容补齐该上下文行并重算 hunk 行数。
normalize_stat_vfs_statx_hunk() {
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import re
import sys

patch_path = sys.argv[1]
try:
    src = open("fs/stat.c", encoding="utf-8", errors="surrogateescape").read()
except OSError:
    raise SystemExit(0)

m_src = re.search(
    r"\terror = vfs_getattr\(&path, stat, request_mask, flags\);\n"
    r"((?:[ \t]*\n|\tif \(error\)\n\t\tgoto [A-Za-z0-9_]+;\n)+)"
    r"\tstat->mnt_id = real_mount\(path\.mnt\)->mnt_id;\n",
    src,
)
if not m_src or "if (error)" not in m_src.group(1):
    print("fs/stat.c vfs_statx 不含 vfs_getattr 错误早退，补丁无需归一化")
    raise SystemExit(0)

ctx_lines = [" " + l for l in m_src.group(1).splitlines()]

with open(patch_path, encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines()

hdr = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
out = []
cur_file = None
updated = 0
i = 0

while i < len(lines):
    line = lines[i]
    if line.startswith("+++ b/"):
        cur_file = line[6:].split("\t")[0].strip()
        out.append(line)
        i += 1
        continue

    m = hdr.match(line)
    if not m:
        out.append(line)
        i += 1
        continue

    j = i + 1
    body = []
    while j < len(lines) and not lines[j].startswith(("@@", "diff --git")):
        body.append(lines[j])
        j += 1

    if cur_file == "fs/stat.c":
        getattr_idx = next(
            (k for k, l in enumerate(body)
             if l == " \terror = vfs_getattr(&path, stat, request_mask, flags);"),
            None,
        )
        mnt_idx = next(
            (k for k, l in enumerate(body)
             if l == " \tstat->mnt_id = real_mount(path.mnt)->mnt_id;"),
            None,
        )
        if getattr_idx is not None and mnt_idx is not None and getattr_idx < mnt_idx:
            between = body[getattr_idx + 1 : mnt_idx]
            if not any(l[:1] == " " and "if (error)" in l for l in between):
                k = getattr_idx + 1
                while k < mnt_idx and body[k][:1] == " " and body[k][1:].strip() == "":
                    k += 1
                new_body = body[: getattr_idx + 1] + ctx_lines + body[k:]
                old_cnt = sum(1 for l in new_body if l[:1] in (" ", "-"))
                new_cnt = sum(1 for l in new_body if l[:1] in (" ", "+"))
                tail = line[m.end() :]
                line = "@@ -%s,%d +%s,%d @@%s" % (m.group(1), old_cnt, m.group(3), new_cnt, tail)
                body = new_body
                updated += 1

    out.append(line)
    out.extend(body)
    i = j

if updated:
    with open(patch_path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("fs/stat.c vfs_statx 补丁上下文已归一化（补入 %d 行 vfs_getattr 错误检查上下文）" % len(ctx_lines))
else:
    print("fs/stat.c vfs_statx 补丁上下文无需归一化")
PYEOF
}

# 上游 rebase 到 5.15.211 后，susfs_def.h 的插入 hunk 把 trace/hooks 头文件
# 当成了上下文：5.15.74~194 源码没有这些行，hunk 会整段被拒，最终因
# SUSFS_IS_INODE_* 隐式声明在 clang -Werror 处中断。按源码实际内容归一化补丁副本。
echo "归一化 SUSFS 头文件上下文"
python3 "$SCRIPT_DIR/normalize_trace_ctx.py" "$SUSFS_PATCH"

echo "归一化 fs/stat.c vfs_statx 上下文"
normalize_stat_vfs_statx_hunk

# 旧版 android14-6.1（如 6.1.25）的 scripts/kallsyms.c 尚未合入 AOSP 的 --lto-clang，
# 导致 SUSFS 6.1 主补丁中 usage() 与 long_options[] 两个 hunk 上下文失配被拒，
# 进而缺失 ksu_susfs_symbol_hide 声明与 --ksu-susfs-symbol-hide 选项。
normalize_kallsyms_lto_hunks() {
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import re
import sys

patch_path = sys.argv[1]
try:
    src = open("scripts/kallsyms.c", encoding="utf-8", errors="surrogateescape").read()
except OSError:
    raise SystemExit(0)

if "--lto-clang" in src:
    raise SystemExit(0)

with open(patch_path, encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines()

hdr = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
out = []
cur_file = None
updated = 0
i = 0

while i < len(lines):
    line = lines[i]
    if line.startswith("+++ b/"):
        cur_file = line[6:].split("\t")[0].strip()
        out.append(line)
        i += 1
        continue

    m = hdr.match(line)
    if not m:
        out.append(line)
        i += 1
        continue

    j = i + 1
    body = []
    while j < len(lines) and not lines[j].startswith(("@@", "diff --git")):
        body.append(lines[j])
        j += 1

    if cur_file == "scripts/kallsyms.c":
        new_body = []
        changed = False
        for l in body:
            if l[:1] == " " and '"lto-clang"' in l:
                changed = True
                continue
            if "[--base-relative] [--lto-clang]" in l:
                new_body.append(l.replace("[--base-relative] [--lto-clang]", "[--base-relative]"))
                changed = True
                continue
            new_body.append(l)
        if changed:
            old_cnt = sum(1 for l in new_body if l[:1] in (" ", "-"))
            new_cnt = sum(1 for l in new_body if l[:1] in (" ", "+"))
            tail = line[m.end() :]
            line = "@@ -%s,%d +%s,%d @@%s" % (m.group(1), old_cnt, m.group(3), new_cnt, tail)
            body = new_body
            updated += 1

    out.append(line)
    out.extend(body)
    i = j

if updated:
    with open(patch_path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("scripts/kallsyms.c 补丁上下文已归一化（移除 %d 个 hunk 中的 --lto-clang 上下文）" % updated)
PYEOF
}

normalize_kallsyms_lto_hunks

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

patch -p1 < "$SUSFS_PATCH" || true

# 部分主补丁把 show_fdinfo 回调扩为三参数但漏改 fanotify_fdinfo，开启 CONFIG_FANOTIFY 时触发 -Werror
python3 - <<'PYEOF'
import os, re

path = "fs/notify/fdinfo.c"
if not os.path.exists(path):
    print("fdinfo.c: not present, skip fanotify_fdinfo arity fix")
    raise SystemExit(0)

s = open(path, encoding="utf-8", errors="surrogateescape").read()
wide_show = re.compile(
    r"static void show_fdinfo\(struct seq_file \*m, struct file \*f,\s*\n"
    r"\s*void \(\*show\)\(struct seq_file \*m,\s*\n"
    r"\s*struct fsnotify_mark \*mark,\s*\n"
    r"\s*struct file \*file\)\)"
)
fan2 = re.compile(r"static void fanotify_fdinfo\(struct seq_file \*m, struct fsnotify_mark \*mark\)")
fan3 = re.compile(
    r"static void fanotify_fdinfo\(struct seq_file \*m, struct fsnotify_mark \*mark,"
    r"\s*\n?\s*struct file \*file\)"
)
if not wide_show.search(s) or fan3.search(s):
    print("fdinfo.c: fanotify_fdinfo 参数已匹配或无需调整，跳过")
    raise SystemExit(0)
if not fan2.search(s):
    print("fdinfo.c: 未找到两参数 fanotify_fdinfo，跳过")
    raise SystemExit(0)
s = fan2.sub(
    "static void fanotify_fdinfo(struct seq_file *m, struct fsnotify_mark *mark,\n"
    "\t\t\t     struct file *file)",
    s,
    count=1,
)
open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n").write(s)
print("fdinfo.c: fanotify_fdinfo 已补齐第三个参数 file")
PYEOF

# ==================== SUSFS：SELinux 钩子不再拦截 sandbox uid ====================
# 背景：susfs4ksu 主补丁的 SELinux 钩子条件写成 current_uid().val >= 10000，
#   把 Android 的 isolated / webview sandbox（90000~99999，WebView 渲染进程是
#   99000+）也纳入拦截。zygote 创建渲染进程时用 setcontext 设定 sandbox 域，
#   一旦走 SUSFS 的伪装策略校验就返回 EINVAL（bugreport 实测：
#   "selinux_android_setcontext: Error setting context for app with uid 99000 ...
#   Invalid argument"），渲染进程直接 abort → 管理器里的模块 WebUI 白屏。
# 处理：把拦截范围收窄到普通应用 uid（10000~89999），sandbox 进程一律走原生
#   selinux_setprocattr / sel_write_context；检测软件都在 10xxx，隐藏不受影响。
for f in security/selinux/hooks.c security/selinux/selinuxfs.c; do
  [ -f "$f" ] || continue
  if grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "$f: SELinux 钩子已排除 sandbox uid，跳过"
    continue
  fi
  n=$(grep -c 'current_uid()\.val >= 10000' "$f" 2>/dev/null || true)
  if [ "${n:-0}" -gt 0 ]; then
    sed -i 's/current_uid()\.val >= 10000/current_uid().val >= 10000 \&\& current_uid().val < 90000/g' "$f"
    echo "$f: SELinux 钩子已排除 sandbox uid（$n 处）"
  fi
done

# 守护：上游 2026-11-14/15 起把 SELinux 钩子抽成 handle_selinux_* 分发函数并
# 注册进 selinux_hooks[]（同时保留旧的内联形态），门控条件写法有
#   likely(current_uid().val >= 10000 && ksu_selinux_hide_running)
#   (likely(...))、多行 && 续行 等多种变体；未来还可能改用 AID_APP_START 别名。
# 上面 sed 按字面 "current_uid().val >= 10000" 全局替换，正常应全部命中；
# 若上游再改写法导致漏网，sandbox uid（90000~99999）会被 SELinux 隐藏钩子
# 拦截，WebView 渲染进程 setcontext 失败、模块 WebUI 白屏。
# 这里按 SELinux 语义断言：文件里凡出现 ksu_selinux_hide_running 门控，必须
# 同时存在 < 90000 收窄；否则立即报错，避免静默退化。
for f in security/selinux/hooks.c security/selinux/selinuxfs.c; do
  [ -f "$f" ] || continue
  if grep -q 'ksu_selinux_hide_running' "$f" \
    && ! grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "::error::$f 存在 SELinux 隐藏门（ksu_selinux_hide_running）但未收窄 sandbox uid（< 90000），上游写法已变化，请人工核对"
    exit 1
  fi
done

# ==================== FinaSU 新 selinux_hide 模型适配 ====================
# 自 FinaSU v0.1.0-preview1 起，kernel/feature/selinux_hide.c 换成了 tiann 新形态：
#   移除 fake_state；统一用 backup_sepolicy + security_context_to_sid_with_policy(..., &orig_sid_p, &orig_rc_p)（8 参）；
#   且该函数内部已做“双策略 + 全局 sidtab 同步”（KernelSU #3877/#3873）。
# 此形态下把 SUSFS 主补丁 <6.6 的 SELinux 代码也从 &fake_state 切到 backup_sepolicy + 8 参 _with_policy，
# 并补上权限检查顺序（df03912f）；sidtab 同步由上游 _with_policy 内置，无需外部再移植。
NEW_MODEL=0
FINASU_SELINUX_HIDE="$KERNEL_ROOT/KernelSU/kernel/feature/selinux_hide.c"
if [ -f "$FINASU_SELINUX_HIDE" ] && ! grep -q 'fake_state' "$FINASU_SELINUX_HIDE"; then
  NEW_MODEL=1
fi
# 触发条件：
#   <6.6（5.10/5.15/6.1）主补丁内联改 selinuxfs 调用点 / selinux_setprocattr，引用 &fake_state；
#   >=6.6（6.6/6.12）主补丁用 backup_sepolicy + 内核侧自含的 my_security_context_to_sid，
#   不引用 fake_state，无需本分支（条件里两个 grep 均不命中，自动跳过）。
# <6.6 必须从 fake_state 切到 backup_sepolicy + 8 参 _with_policy，否则新形态 FinaSU 无
# fake_state 定义会导致 ThinLTO 链接报 undefined symbol: fake_state。
if [ "$NEW_MODEL" = 1 ] && [ -f security/selinux/selinuxfs.c ] \
  && { grep -q 'static ssize_t my_write_context' security/selinux/selinuxfs.c \
       || grep -q '&fake_state' security/selinux/selinuxfs.c; }; then
  echo "检测到 FinaSU 新 selinux_hide 形态：SUSFS <6.6 的 SELinux 代码切换到 backup_sepolicy + 8 参 _with_policy"
  python3 - <<'PYEOF'
import re as _re, sys as _sys

NEW_FS_EXTERNS = (
    "extern struct selinux_policy *backup_sepolicy;\n"
    "extern int security_context_to_sid_with_policy(struct selinux_policy *policy, const char *scontext, u32 scontext_len, u32 *sid, u32 def_sid, gfp_t gfp_flags, u32 *orig_sid_p, int *orig_rc_p);\n"
    "extern int security_sid_to_context_with_policy(struct selinux_policy *policy, u32 sid, char **scontext, u32 *scontext_len);\n"
    "extern void security_compute_av_user_with_policy(struct selinux_policy *policy, u32 ssid, u32 tsid, u16 tclass, struct av_decision *avd);\n"
)
NEW_HK_EXTERNS = (
    "extern struct selinux_policy *backup_sepolicy;\n"
    "extern int security_context_to_sid_with_policy(struct selinux_policy *policy, const char *scontext, u32 scontext_len, u32 *sid, u32 def_sid, gfp_t gfp_flags, u32 *orig_sid_p, int *orig_rc_p);\n"
)

def _sub(path, name, old, new):
    s = open(path, encoding="utf-8", errors="surrogateescape").read()
    n = s.count(old)
    if n != 1:
        print("::warning::%s: %s count=%d (expect 1)" % (path, name, n))
        return
    open(path, "w", encoding="utf-8", errors="surrogateescape").write(s.replace(old, new, 1))
    print("%s: %s OK" % (path, name))

fs = "security/selinux/selinuxfs.c"
_sub(fs, "extern", "extern struct selinux_state fake_state;\n", NEW_FS_EXTERNS)
_sub(fs, "ctx", "security_context_to_sid(&fake_state, buf, size, &sid, GFP_KERNEL)",
     "security_context_to_sid_with_policy(backup_sepolicy, buf, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL)")
_sub(fs, "sid2ctx", "security_sid_to_context(&fake_state, sid, &canon, &len)",
     "security_sid_to_context_with_policy(backup_sepolicy, sid, &canon, &len)")
_sub(fs, "scon", "security_context_str_to_sid(&fake_state, scon, &ssid, GFP_KERNEL)",
     "security_context_to_sid_with_policy(backup_sepolicy, scon, strlen(scon), &ssid, SECSID_NULL, GFP_KERNEL, NULL, NULL)")
_sub(fs, "tcon", "security_context_str_to_sid(&fake_state, tcon, &tsid, GFP_KERNEL)",
     "security_context_to_sid_with_policy(backup_sepolicy, tcon, strlen(tcon), &tsid, SECSID_NULL, GFP_KERNEL, NULL, NULL)")
_sub(fs, "av", "security_compute_av_user(&fake_state, ssid, tsid, tclass, &avd)",
     "security_compute_av_user_with_policy(backup_sepolicy, ssid, tsid, tclass, &avd)")

hk = "security/selinux/hooks.c"
_sub(hk, "extern", "extern struct selinux_state fake_state;\n", NEW_HK_EXTERNS)

# <6.6 形态：resolve(&fake_state, value) -> _with_policy(8 参)
#   6.1 主补丁为多行 &sid；5.15 主补丁为单行 &tmp_sid。两种都归一化。
_hs = open(hk, encoding="utf-8", errors="surrogateescape").read()
_hs, _n = _re.subn(r"security_context_to_sid\(&fake_state, value, size,\s*\n\s*&sid, GFP_KERNEL\)",
                   "security_context_to_sid_with_policy(backup_sepolicy, value, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL)", _hs)
_hs, _n15 = _re.subn(r"security_context_to_sid\(&fake_state, value, size, &tmp_sid, GFP_KERNEL\)",
                     "security_context_to_sid_with_policy(backup_sepolicy, value, size, &tmp_sid, SECSID_NULL, GFP_KERNEL, NULL, NULL)", _hs)
print("%s: setprocattr.ctx <6.6=%d/%d" % (hk, _n, _n15))
open(hk, "w", encoding="utf-8", errors="surrogateescape").write(_hs)

# >=6.6 形态：把已有的 6 参 _with_policy 声明/调用补成 8 参（新模型签名）
#   6.6 主补丁在 security/selinux/{hooks,selinuxfs}.c 里自带 6 参 extern 声明，
#   只把调用补成 8 参会报 "too many arguments to function call, expected 6, have 8"。
#   因此 extern 声明必须与调用一起改成 8 参（新 FinaSU 的定义是 8 参）。
for _lab, _f in (("selinuxfs", fs), ("hooks", hk)):
    _s = open(_f, encoding="utf-8", errors="surrogateescape").read()
    # (?!, NULL, NULL) 保证幂等：<6.6 已由上文 _sub 切成 8 参的调用不再重复追加
    _s, _n2 = _re.subn(r"(security_context_to_sid_with_policy\(backup_sepolicy,[^;]*?, GFP_KERNEL)\)(?!, NULL, NULL)", r"\1, NULL, NULL)", _s)
    _s, _nd = _re.subn(r"(security_context_to_sid_with_policy\(struct selinux_policy \*policy, const char \*scontext, u32 scontext_len,\s*\n\s*u32 \*sid, u32 def_sid, gfp_t gfp_flags)\);", r"\1, u32 *orig_sid_p, int *orig_rc_p);", _s)
    open(_f, "w", encoding="utf-8", errors="surrogateescape").write(_s)
    print("%s: _with_policy 8-arg normalize=%d decl=%d" % (_lab, _n2, _nd))

_hs = open(hk, encoding="utf-8", errors="surrogateescape").read()
# 主补丁 setprocattr 两种形态：
#   旧形态（~2026-08 前的主补丁）：定义 my_setprocattr，内含无条件 SETCURRENT avc_has_perm
#     —— 需要 rm_early 移除 + seq 重排（df03912f）；
#   现行形态（2026-10 起的主补丁）：内联改 selinux_setprocattr，用 should_check_current +
#     fake_error 门控 —— 权限顺序天然满足 df03912f，且 fake 解析经上文 setprocattr.ctx
#     转换后已走 8 参 _with_policy（sidtab 同步内置），rm_early/seq 无目标代码。
if "should_check_current" in _hs and "fake_error = security_context_to_sid_with_policy(backup_sepolicy, value, size, &tmp_sid, SECSID_NULL, GFP_KERNEL, NULL, NULL)" in _hs:
    print("%s: 主补丁为现行门控形态（should_check_current+fake_error），rm_early_setcurrent/seq 不适用，侧信道语义已覆盖" % hk)
else:
    # 去掉无条件 SETCURRENT 检查（df03912f）：覆盖 <6.6(&selinux_state) 与 >=6.6(无 state) 两种形态
    _removed = False
    for _rm in ("\terror = avc_has_perm(&selinux_state,\n\t\t\t\t     mysid, mysid, SECCLASS_PROCESS,\n\t\t\t\t     PROCESS__SETCURRENT, NULL);\n\n\tif (error)\n\t\treturn error;\n\n",
                "\terror = avc_has_perm(mysid, mysid, SECCLASS_PROCESS,\n\t\t\t\t     PROCESS__SETCURRENT, NULL);\n\n\tif (error)\n\t\treturn error;\n\n"):
        if _hs.count(_rm) == 1:
            _hs = _hs.replace(_rm, "", 1)
            _removed = True
            print("%s: rm_early_setcurrent OK" % hk)
            break
    if not _removed:
        print("::warning::%s: rm_early_setcurrent not matched" % hk)
    # 仅在 backup 解析失败时才检查 SETCURRENT
    _seq_done = False
    for _old2, _new2, _lab in (
        ("\t\terror = security_context_to_sid_with_policy(backup_sepolicy, value, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL);\n\t\tif (error)\n\t\t\treturn error;\n",
         "\t\terror = security_context_to_sid_with_policy(backup_sepolicy, value, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL);\n\t\tif (error) {\n\t\t\tint perm_error = avc_has_perm(&selinux_state, mysid, mysid, SECCLASS_PROCESS, PROCESS__SETCURRENT, NULL);\n\t\t\treturn perm_error ?: error;\n\t\t}\n", "<6.6"),
        ("\t\terror = security_context_to_sid_with_policy(backup_sepolicy, str, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL);\n\t\tif (error)\n\t\t\treturn error;\n",
         "\t\terror = security_context_to_sid_with_policy(backup_sepolicy, str, size, &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL);\n\t\tif (error) {\n\t\t\tint perm_error = avc_has_perm(mysid, mysid, SECCLASS_PROCESS, PROCESS__SETCURRENT, NULL);\n\t\t\treturn perm_error ?: error;\n\t\t}\n", ">=6.6")):
        if _hs.count(_old2) == 1:
            _hs = _hs.replace(_old2, _new2, 1)
            _seq_done = True
            print("%s: seq(%s) OK" % (hk, _lab))
            break
    if not _seq_done:
        print("::warning::%s: seq not matched" % hk)
open(hk, "w", encoding="utf-8", errors="surrogateescape").write(_hs)
for _f in (fs, hk):
    _s = open(_f, encoding="utf-8", errors="surrogateescape").read()
    if "fake_state" in _s:
        _sys.stderr.write("::error::%s 仍有 fake_state 残留\n" % _f)
        _sys.exit(1)
PYEOF
  # 仅作信息输出；5.15 主补丁不含 perm_error（权限顺序重排只适配 my_write_context 形态），
  # 这里 grep 可能无命中，必须 || true，否则 set -e 会中断整个补丁步骤。
  grep -n 'backup_sepolicy' security/selinux/selinuxfs.c | head -3 || true
  grep -n 'perm_error' security/selinux/hooks.c | head -3 || true
fi

# ==================== 移植 KernelSU 的 SELinux 隐藏侧信道修复（旧 fake_state 形态）====================
# 仅当 SUSFS 主补丁为旧形态（定义 my_write_context/my_write_access/my_setprocattr）时适用。
# 检测方把 /sys/fs/selinux/{context,access} 与 setprocattr 当 oracle：比对
# 假策略(fake_state)与全局 selinux_state 的 SID、以及权限检查顺序，来识别隐藏。
# SUSFS 主补丁实现的 my_write_context / my_write_access / my_setprocattr 缺这两点，
# 这里按 KernelSU 的做法补齐：
#   - sidtab 同步（KernelSU #3873）：用假策略解析后再同步进全局 sidtab，消除 SID 差异；
#   - 权限检查顺序（KernelSU df03912f）：仅当 backup 解析失败时才做 SETCURRENT 检查。
# 现行主补丁（2026-10 起）已不定义这三个函数：<6.6 的门控内联形态与 NEW_MODEL 分支的
# 8 参 _with_policy 转换（sidtab 同步内置）已覆盖同等的侧信道修复，见下方 else 分支说明。
if [ "${NEW_MODEL:-0}" != 1 ] && [ -f security/selinux/selinuxfs.c ] && grep -q 'static ssize_t my_write_context' security/selinux/selinuxfs.c \
  && [ -f security/selinux/hooks.c ] && grep -q 'static int my_setprocattr' security/selinux/hooks.c; then
  python3 - <<'PYEOF'
import re

def sed(path, name, pat, repl):
    src = open(path, encoding="utf-8", errors="surrogateescape").read()
    new, n = re.subn(pat, repl, src, count=1)
    if n == 0:
        print("::warning::%s: %s not matched (skip)" % (path, name))
        return
    open(path, "w", encoding="utf-8", errors="surrogateescape").write(new)
    print("%s: %s OK" % (path, name))

fs = "security/selinux/selinuxfs.c"
# my_write_context（<6.6 用 fake_state；>=6.6 用 backup_sepolicy 的 _with_policy 解析）
sed(fs, "ctx(<6.6)", r"(\tlength = security_context_to_sid\(&fake_state, buf, size, &sid, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_to_sid(&selinux_state, buf, size, &tmp_sid, GFP_KERNEL);\n\t}\n")
sed(fs, "ctx(>=6.6)", r"(\tlength = security_context_to_sid_with_policy\(backup_sepolicy, buf, size, &sid, SECSID_NULL, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_to_sid(buf, size, &tmp_sid, GFP_KERNEL);\n\t}\n")
# my_write_access scon / tcon
sed(fs, "scon(<6.6)", r"(\tlength = security_context_str_to_sid\(&fake_state, scon, &ssid, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_str_to_sid(&selinux_state, scon, &tmp_sid, GFP_KERNEL);\n\t}\n")
sed(fs, "scon(>=6.6)", r"(\tlength = security_context_to_sid_with_policy\(backup_sepolicy, scon, strlen\(scon\), &ssid, SECSID_NULL, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_to_sid(scon, strlen(scon), &tmp_sid, GFP_KERNEL);\n\t}\n")
sed(fs, "tcon(<6.6)", r"(\tlength = security_context_str_to_sid\(&fake_state, tcon, &tsid, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_str_to_sid(&selinux_state, tcon, &tmp_sid, GFP_KERNEL);\n\t}\n")
sed(fs, "tcon(>=6.6)", r"(\tlength = security_context_to_sid_with_policy\(backup_sepolicy, tcon, strlen\(tcon\), &tsid, SECSID_NULL, GFP_KERNEL\);\n\tif \(length\)\n\t\tgoto out;\n)",
    "\\1\t{\n\t\tu32 tmp_sid;\n\t\t/* FINASU_SIDTAB_SYNC */\n\t\tsecurity_context_to_sid(tcon, strlen(tcon), &tmp_sid, GFP_KERNEL);\n\t}\n")

hk = "security/selinux/hooks.c"
# 去掉无条件 SETCURRENT 检查（<6.6 带 &selinux_state；>=6.6 不带）
sed(hk, "rm_early(<6.6)", r"\terror = avc_has_perm\(&selinux_state,\n\t\t\t\t     mysid, mysid, SECCLASS_PROCESS,\n\t\t\t\t     PROCESS__SETCURRENT, NULL\);\n\n\tif \(error\)\n\t\treturn error;\n\n", "")
sed(hk, "rm_early(>=6.6)", r"\terror = avc_has_perm\(mysid, mysid, SECCLASS_PROCESS,\n\t\t\t\t     PROCESS__SETCURRENT, NULL\);\n\n\tif \(error\)\n\t\treturn error;\n\n", "")
# 仅在 backup 解析失败时才检查 SETCURRENT，并同步全局 sidtab
sed(hk, "seq+sync(<6.6)", r"(\t\terror = security_context_to_sid\(&fake_state, value, size,\n\t\t\t\t\t\t&sid, GFP_KERNEL\);\n)\t\tif \(error\)\n\t\t\treturn error;\n",
    "\\1\t\tif (error) {\n\t\t\t/* FINASU_SEQ: 仅当 backup 解析失败时才做 SETCURRENT 检查（KernelSU df03912f） */\n\t\t\tint perm_error = avc_has_perm(&selinux_state, mysid, mysid, SECCLASS_PROCESS, PROCESS__SETCURRENT, NULL);\n\t\t\treturn perm_error ?: error;\n\t\t}\n\t\t{\n\t\t\tu32 tmp_sid;\n\t\t\t/* FINASU_SIDTAB_SYNC (KernelSU #3873) */\n\t\t\tsecurity_context_to_sid(&selinux_state, value, size, &tmp_sid, GFP_KERNEL);\n\t\t}\n")
sed(hk, "seq+sync(>=6.6)", r"(\t\terror = security_context_to_sid_with_policy\(backup_sepolicy, str, size, &sid, SECSID_NULL, GFP_KERNEL\);\n)\t\tif \(error\)\n\t\t\treturn error;\n",
    "\\1\t\tif (error) {\n\t\t\t/* FINASU_SEQ: 仅当 backup 解析失败时才做 SETCURRENT 检查（KernelSU df03912f） */\n\t\t\tint perm_error = avc_has_perm(mysid, mysid, SECCLASS_PROCESS, PROCESS__SETCURRENT, NULL);\n\t\t\treturn perm_error ?: error;\n\t\t}\n\t\t{\n\t\t\tu32 tmp_sid;\n\t\t\t/* FINASU_SIDTAB_SYNC (KernelSU #3873) */\n\t\t\tsecurity_context_to_sid(str, size, &tmp_sid, GFP_KERNEL);\n\t\t}\n")
PYEOF
  # 仅作信息输出；旧形态模式部分失配时 grep 无命中，必须 || true，否则 pipefail 会中断整个补丁步骤
  grep -n 'FINASU_SIDTAB_SYNC' security/selinux/selinuxfs.c | head || true
  grep -n 'FINASU_SIDTAB_SYNC\|FINASU_SEQ' security/selinux/hooks.c | head || true
else
  # 主补丁形态判定：
  #   旧形态定义 my_write_context/my_write_access/my_setprocattr，缺失即异常，保留告警；
  #   现行形态（2026-10 起的主补丁）不再定义这三个函数：<6.6 内联改 selinux_setprocattr /
  #   selinuxfs 调用点（should_check_current+fake_error 门控），>=6.6 用 backup_sepolicy +
  #   my_security_context_to_sid（内核侧自含）。侧信道修复（sidtab 同步 #3873、权限顺序
  #   df03912f）由 NEW_MODEL 分支的 8 参 _with_policy 转换与门控校验覆盖，无需旧形态移植。
  if grep -qE 'static ssize_t my_write_(context|access)' security/selinux/selinuxfs.c 2>/dev/null \
    || grep -q 'static int my_setprocattr' security/selinux/hooks.c 2>/dev/null; then
    echo "::warning::未找到 SUSFS 的 my_write_context/my_setprocattr，跳过 SELinux 侧信道移植"
  else
    echo "SUSFS 主补丁为现行形态（无 my_write_context/my_setprocattr）：侧信道修复由门控校验与 8 参 _with_policy 内置同步覆盖，无需旧形态移植"
  fi
fi

# ==================== SUSFS 路径隐藏回退（跨命名空间 / FUSE） ====================
# susfs_add_sus_path（非 loop）在“调用方命名空间”里 kern_path 解析路径；管理器/ksud 常解析不到
# /storage/emulated 这类 FUSE 路径（-ENOENT），于是规则加不进去、路径隐藏失效。
# 这里加回退：解析失败时自动改走 LOOP 机制（内核 workqueue 在 init 命名空间稍后解析并打标记）。
if [ -f fs/susfs.c ] && grep -qF 'void susfs_add_sus_path(void __user **user_info)' fs/susfs.c \
  && ! grep -qF 'FINASU_SUS_PATH_LOOP_FALLBACK' fs/susfs.c; then
  python3 - <<'PYEOF'
p = "fs/susfs.c"
s = open(p, encoding="utf-8", errors="surrogateescape").read()
old1 = "void susfs_add_sus_path(void __user **user_info) {"
new1 = "void susfs_add_sus_path_loop(void __user **user_info);\n" + old1
if s.count(old1) != 1:
    print("::warning::fs/susfs.c: susfs_add_sus_path 签名不是预期形态，跳过")
else:
    s = s.replace(old1, new1, 1)
    old2 = ("\tif (copy_from_user(&info, (struct st_susfs_sus_path __user*)*user_info, sizeof(info))) {\n"
            "\t\tinfo.err = -EFAULT;\n"
            "\t\tgoto out_copy_to_user;\n"
            "\t}\n\n"
            "\tinfo.err = kern_path(info.target_pathname, LOOKUP_FOLLOW, &path);\n"
            "\tif (info.err) {\n"
            "\t\tSUSFS_LOGE(\"failed opening file '%s'\\n\", info.target_pathname);\n"
            "\t\tgoto out_copy_to_user;\n"
            "\t}\n")
    new2 = ("\tif (copy_from_user(&info, (struct st_susfs_sus_path __user*)*user_info, sizeof(info))) {\n"
            "\t\tinfo.err = -EFAULT;\n"
            "\t\tgoto out_copy_to_user;\n"
            "\t}\n\n"
            "\tinfo.err = kern_path(info.target_pathname, LOOKUP_FOLLOW, &path);\n"
            "\tif (info.err) {\n"
            "\t\tSUSFS_LOGE(\"failed opening '%s' in current ns, fallback to sus_path_loop\\n\", info.target_pathname);\n"
            "\t\t/* FINASU_SUS_PATH_LOOP_FALLBACK: 调用方命名空间解析不到（常见于 /storage/emulated 等 FUSE 路径）时，\n"
            "\t\t   退回 LOOP 机制，交由内核 workqueue 在 init 命名空间稍后解析并重新打标记 */\n"
            "\t\tsusfs_add_sus_path_loop(user_info);\n"
            "\t\treturn;\n"
            "\t}\n")
    if s.count(old2) != 1:
        print("::warning::fs/susfs.c: susfs_add_sus_path 代码形态不是预期，跳过回退")
    else:
        open(p, "w", encoding="utf-8", errors="surrogateescape").write(s.replace(old2, new2, 1))
        print("fs/susfs.c: 已加 SUSFS 路径隐藏 LOOP 回退")
PYEOF
  grep -n 'FINASU_SUS_PATH_LOOP_FALLBACK' fs/susfs.c | head
else
  echo "::warning::未找到 fs/susfs.c 的 susfs_add_sus_path，跳过路径隐藏回退"
fi


# ---- 预期冲突处理：上游已包含同款修改的 .rej 剔除，真实缺失的手工补齐 ----

# 1) fs/unicode：ASB 内核已包含上游 "unicode: don't special case ignorable code
#    points" 提交，主补丁删除 ignore_init / 重生成 utf8data 的 hunk 已天然满足
if [[ -f fs/unicode/mkutf8data.c.rej ]] && ! grep -q 'ignore_init' fs/unicode/mkutf8data.c; then
  echo "fs/unicode .rej 为上游已包含同款修改，剔除预期冲突文件"
  rm -f fs/unicode/*.rej
fi

# 2) mm/rmap.c：6.6.127+ 已包含 huge_pmd_unshare 的 tlb 化改造
if [[ -f mm/rmap.c.rej ]] && grep -q 'tlb_gather_mmu_vma' mm/rmap.c; then
  echo "mm/rmap.c .rej 为上游已包含同款修改，剔除预期冲突文件"
  rm -f mm/rmap.c.rej
fi

# 3) fs/proc/task_mmu.c（6.12.69+）：show_smap 重构（vma_pages → vma_data_pages）
#    导致 SUS_MAP 检查 hunk 上下文失配被拒，属于真实缺失，手工补回
if [[ -f fs/proc/task_mmu.c.rej ]] \
  && grep -qF 'static int show_smap(struct seq_file *m, void *v)' fs/proc/task_mmu.c; then
  SHOW_SMAP_BODY="$(sed -n '/^static int show_smap(struct seq_file \*m, void \*v)/,/^}/p' fs/proc/task_mmu.c)"
  if [[ -n "$SHOW_SMAP_BODY" ]] && ! grep -qF 'SUSFS_IS_INODE_SUS_MAP' <<< "$SHOW_SMAP_BODY"; then
    echo "为 show_smap 手工补入 SUS_MAP 检查（6.12.69+ 上下文漂移）"
    perl -0pi -e 's/(static int show_smap\(struct seq_file \*m, void \*v\)\n\{\n\tstruct vm_area_struct \*vma = v;\n\tstruct mem_size_stats mss = \{\};\n)/$1\n#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n\tif (vma->vm_file) {\n\t\tif (SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))\n\t\t\treturn 0;\n\t}\n#endif \/\/ #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n/' fs/proc/task_mmu.c
    if ! grep -qF 'SUSFS_IS_INODE_SUS_MAP' fs/proc/task_mmu.c; then
      echo "::error::show_smap SUS_MAP 检查手工补丁失败，请人工核对 fs/proc/task_mmu.c"
      exit 1
    fi
  fi

  # 同一个文件在 6.12.69+ 还把 show_smaps_rollup 重写成 VMA_ITERATOR + for_each_vma
  # （删掉了 out_unlock 分支），主补丁那两段 hunk 依赖旧上下文全部被拒；虽然不影响
  # 编译，但 SUS_MAP 标记的 VMA 会经 /proc/<pid>/smaps_rollup 泄露。这里在 do 循环
  # 入口整段跳过该 VMA，并同步 last_vma_end，语义与主补丁的 bypass_orig_flow 一致。
  if grep -qF 'bypass_orig_flow' fs/proc/task_mmu.c.rej \
    && ! sed -n '/^static int show_smaps_rollup(struct seq_file \*m, void \*v)/,/^}/p' fs/proc/task_mmu.c \
      | grep -qF 'SUSFS_IS_INODE_SUS_MAP'; then
    echo "为 show_smaps_rollup 手工补入 SUS_MAP 跳过逻辑（6.12.69+ 上下文漂移）"
    python3 - <<'PYEOF'
import re

p = "fs/proc/task_mmu.c"
s = open(p, encoding="utf-8", errors="surrogateescape").read()
start = s.find("static int show_smaps_rollup(struct seq_file *m, void *v)")
end = s.find("\n}\n", start)
if start < 0 or end < 0:
    print("::error::fs/proc/task_mmu.c: 未找到 show_smaps_rollup")
    raise SystemExit(1)
body = s[start:end]
matches = list(re.finditer(r"\tdo \{\n(\t\tsmap_gather_stats\([^;\n]+\);\n)", body))
if "SUSFS_IS_INODE_SUS_MAP" in body:
    print("show_smaps_rollup 已含 SUS_MAP 检查，跳过")
elif len(matches) != 1:
    print("::error::show_smaps_rollup 循环入口形态不是预期，跳过")
    raise SystemExit(1)
else:
    m = matches[0]
    insert = (
        "\tdo {\n"
        "#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
        "\t\t/* SUS_MAP 标记的 VMA 整体跳过，避免 rollup 中泄露 */\n"
        "\t\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file))) {\n"
        "\t\t\tlast_vma_end = vma->vm_end;\n"
        "\t\t\tcontinue;\n"
        "\t\t}\n"
        "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
        + m.group(1)
    )
    s = s[:start] + body[:m.start()] + insert + body[m.end():] + s[end:]
    open(p, "w", encoding="utf-8", errors="surrogateescape").write(s)
    print("show_smaps_rollup: 已补入 SUS_MAP 跳过逻辑")
PYEOF
    if ! sed -n '/^static int show_smaps_rollup(struct seq_file \*m, void \*v)/,/^}/p' fs/proc/task_mmu.c \
      | grep -qF 'SUSFS_IS_INODE_SUS_MAP'; then
      echo "::error::show_smaps_rollup SUS_MAP 跳过逻辑手工补丁失败，请人工核对 fs/proc/task_mmu.c"
      exit 1
    fi
  fi

  # 拒绝内容已全部补齐，删除 .rej，避免继续污染 Rejects 产物
  TASK_MMU_UNRESOLVED=0
  if grep -qF 'bypass_orig_flow' fs/proc/task_mmu.c.rej \
    && ! sed -n '/^static int show_smaps_rollup(struct seq_file \*m, void \*v)/,/^}/p' fs/proc/task_mmu.c \
      | grep -qF 'SUSFS_IS_INODE_SUS_MAP'; then
    TASK_MMU_UNRESOLVED=1
  fi
  if grep -qF 'static int show_smap(struct seq_file *m, void *v)' fs/proc/task_mmu.c.rej \
    && ! sed -n '/^static int show_smap(struct seq_file \*m, void \*v)/,/^}/p' fs/proc/task_mmu.c \
      | grep -qF 'SUSFS_IS_INODE_SUS_MAP'; then
    TASK_MMU_UNRESOLVED=1
  fi
  if [[ "$TASK_MMU_UNRESOLVED" -eq 0 ]]; then
    # 仅当拒绝内容全部落在已处理的两个函数上时才删除，避免掩盖新出现的漂移
    UNKNOWN_HUNK="$(grep '^@@' fs/proc/task_mmu.c.rej | grep -vE 'show_smap|show_smaps_rollup' || true)"
    if [[ -z "$UNKNOWN_HUNK" ]]; then
      echo "fs/proc/task_mmu.c 拒绝内容已全部补齐，剔除 .rej"
      rm -f fs/proc/task_mmu.c.rej
    else
      echo "::warning title=task_mmu 冲突::仍有未识别的 hunk，保留 .rej 供排查："
      echo "$UNKNOWN_HUNK"
    fi
  fi
fi

# 上游 5.10 主补丁把 susfs_sus_kstat_spoof_vfs_statfs 的 extern 声明放在了
# fs/statfs.c 的使用点之后（vfs_statfs 之前），clang -Werror 报隐式声明；
# 声明属于 SUSFS 接口，直接补进公共头 include/linux/susfs_def.h：
# 不依赖 statfs.c 内锚点与行号比较，声明重复合法，上游后续自行修复也不冲突。
# 注意：FinaSU 的 setuid_hook.c / sucompat.c 会在仅有 <linux/types.h> 等基础
# 头文件时就包含 susfs_def.h，此时 struct kstatfs 尚未声明，原型内引入新
# struct 标签会触发 clang -Werror,-Wvisibility（上游内核构建日志实证），
# 因此必须连同 struct 前置声明一起插入。
SUSFS_DEF_H="$KERNEL_ROOT/common/include/linux/susfs_def.h"
if [[ -f fs/statfs.c ]] && grep -qF 'susfs_sus_kstat_spoof_vfs_statfs(' fs/statfs.c \
  && [[ -f "$SUSFS_DEF_H" ]] \
  && ! grep -qF 'susfs_sus_kstat_spoof_vfs_statfs(' "$SUSFS_DEF_H"; then
  echo "将 susfs_sus_kstat_spoof_vfs_statfs 声明补入 include/linux/susfs_def.h"
  sed -i '/^#endif \/\/ #ifndef KSU_SUSFS_DEF_H$/i struct inode;\nstruct kstatfs;\nextern int susfs_sus_kstat_spoof_vfs_statfs(struct inode *inode, struct kstatfs *buf, bool *is_fuse);' "$SUSFS_DEF_H"
fi

# 上游 2026-12-05 将 KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS 重构到 scripts/kallsyms.c 编译期剔除，
# 存在两处问题：
# 1) 6.6 / 6.12 上游内核已移除 is_ignored_symbol() 内的 ignored_symbols 与指针变量 p，
#    SUSFS 主补丁直接写入 `for (p = ksu_susfs_prefixes; *p; p++)` 导致未声明标识符编译失败；
# 2) ksu_susfs_prefixes[] 含单字符符号名 "g"，裸前缀匹配 !strncmp(name, *p, strlen(*p))
#    会在全版本内核（5.10~6.12）把所有 g 开头内核符号（如 getname_flags）从 kallsyms 误剔。
# 仅在 is_ignored_symbol() 前文未声明 p 时于块内补声明（避免与 5.10/5.15/6.1 及上游后续修复
# 冲突），并改为按符号边界（精确名、.llvm/.cfi/$ 后缀及显式下划线前缀）匹配。
if [[ -f scripts/kallsyms.c ]] && grep -qF 'ksu_susfs_prefixes' scripts/kallsyms.c; then
  python3 - <<'PYEOF'
import re
import sys

path = "scripts/kallsyms.c"
src = open(path, encoding="utf-8", errors="surrogateescape").read()

start = src.find("static bool is_ignored_symbol(")
if start < 0:
    print("::error::scripts/kallsyms.c: 未找到 is_ignored_symbol()")
    sys.exit(1)
end = src.find("\n}\n", start)
if end < 0:
    print("::error::scripts/kallsyms.c: 未找到 is_ignored_symbol() 结束位置")
    sys.exit(1)

body = src[start:end]
if "(*p)[len - 1] == '_'" in body:
    print("scripts/kallsyms.c: is_ignored_symbol() 已完成 SUSFS 符号隐藏修复，跳过")
    sys.exit(0)

pat = re.compile(
    r"(?P<indent>[ \t]*)if\s*\(\s*ksu_susfs_symbol_hide\s*\)\s*(?:"
    r"for\s*\(\s*(?:const\s+char\s*\*\s*const\s*\*)?p\s*=\s*ksu_susfs_prefixes\s*;\s*\*p\s*;\s*p\+\+\s*\)\s*"
    r"if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;"
    r"|"
    r"\{\s*(?:const\s+char\s*\*\s*const\s*\*p\s*;\s*)?"
    r"for\s*\(\s*(?:const\s+char\s*\*\s*const\s*\*)?p\s*=\s*ksu_susfs_prefixes\s*;\s*\*p\s*;\s*p\+\+\s*\)\s*(?:"
    r"if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;"
    r"|"
    r"\{\s*if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;\s*\}"
    r")\s*\}"
    r")"
)

m = pat.search(body)
if not m:
    has_any_p = bool(re.search(r"\bchar\s*\*\s*(?:const\s+)?\*p\b", body))
    if not has_any_p and "for (p = ksu_susfs_prefixes" in body:
        print("::error::scripts/kallsyms.c: is_ignored_symbol() 缺少变量 p 且循环形态已变化")
        sys.exit(1)
    print("scripts/kallsyms.c: ksu_susfs_symbol_hide 循环形态已更新，跳过改写")
    sys.exit(0)

has_outer_p = bool(re.search(r"\bchar\s*\*\s*(?:const\s+)?\*p\s*;", body[: m.start()]))
ind = m.group("indent")
decl = "" if has_outer_p else f"{ind}\tconst char * const *p;\n"
replacement = (
    f"{ind}if (ksu_susfs_symbol_hide) {{\n"
    f"{decl}"
    f"{ind}\tfor (p = ksu_susfs_prefixes; *p; p++) {{\n"
    f"{ind}\t\tsize_t len = strlen(*p);\n"
    f"{ind}\t\tif (len > 0 && !strncmp(name, *p, len) &&\n"
    f"{ind}\t\t    ((*p)[len - 1] == '_' || name[len] == '\\0' ||\n"
    f"{ind}\t\t     name[len] == '.' || name[len] == '$'))\n"
    f"{ind}\t\t\treturn true;\n"
    f"{ind}\t}}\n"
    f"{ind}}}"
)

new_body = body[: m.start()] + replacement + body[m.end() :]
new_src = src[:start] + new_body + src[end:]
with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
    f.write(new_src)

mode = "复用外层 p" if has_outer_p else "补入块内 p 声明"
print(f"scripts/kallsyms.c: 已修复 SUSFS 符号隐藏循环（{mode}，启用边界匹配）")
PYEOF
fi

# 在编译前报告 SUSFS 主补丁产生的冲突文件，上游自带的已提交 .rej 不计入
mapfile -t SUSFS_REJ_FILES < <(list_untracked_rej)
SUSFS_REJ_COUNT=${#SUSFS_REJ_FILES[@]}
if [ "$SUSFS_REJ_COUNT" -gt 0 ]; then
  echo "::warning title=SUSFS 补丁冲突::SUSFS 主补丁产生了 ${SUSFS_REJ_COUNT} 个 .rej 冲突文件，可能导致后续编译失败（详见 Rejects 产物）"
  printf '%s\n' "${SUSFS_REJ_FILES[@]}"
fi

# 还原仅用于补丁匹配的临时源码调整
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le 43 ]]; then
    echo "还原 Android 12 5.10 base.c 临时调整"
    sed -i 's/^size_t this_len = min_t(size_t, count, PAGE_SIZE);$/int this_len = min_t(int, count, PAGE_SIZE);/' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "还原 Android 12 5.10 fdinfo.c 临时调整"
    restore_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.10" && "$CURRENT_SUB" -le 107 ]]; then
  echo "还原 Android 13 5.10 fdinfo.c 临时调整"
  restore_legacy_fdinfo_context
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "还原 Android 13 5.15 临时调整"
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/namespace.c
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/open.c
    restore_legacy_fdinfo_context
    sed -i 's|i_uid_into_mnt(i_user_ns(&fi->inode), &fi->inode).val|i_uid_into_mnt(\&init_user_ns, \&fi->inode).val|g' fs/susfs.c
    sed -i 's|i_uid_into_mnt(i_user_ns(inode), inode).val|i_uid_into_mnt(\&init_user_ns, inode).val|g' fs/susfs.c
  fi
  if [[ "$OS_PATCH_LEVEL" == "lts" ]]; then
    echo "还原 Android 13 5.15 LTS 头文件上下文"
    if ! grep -qF '#include <trace/hooks/blk.h>' fs/namespace.c; then
      sed -i '/^#include "internal.h"$/a #include <trace/hooks/blk.h>' fs/namespace.c
    fi
    if ! grep -qF '#include <trace/hooks/mm.h>' fs/proc/task_mmu.c; then
      sed -i '/^#include <linux\/pkeys.h>$/a #include <trace/hooks/mm.h>' fs/proc/task_mmu.c
    fi
  fi
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]]; then
    sed -i '/^#include <trace\/hooks\/sched.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]]; then
    echo "还原 Android 14 6.1 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -ge 157 ]] && ! grep -qF '#include <trace/hooks/blk.h>' fs/namespace.c; then
    echo "还原 Android 14 6.1 namespace.c 临时调整"
    sed -i '/^#include "internal.h"$/a #include <trace/hooks/blk.h>' fs/namespace.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]]; then
    echo "还原 Android 15 6.6 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]]; then
    echo "还原 Android 15 6.6 memory.c 临时调整"
    sed -i '/^#include <linux\/zswap.h>$/d' mm/memory.c
  fi
fi

fix_missing_vm_flags_clear() {
  # Google 2024-11 及更新的 deprecated 分支带入了 16KB 页迁移的 VMA padding：
  # mm/mmap.c 的 copy_vma() 调用 vm_flags_clear()，但同分支 include/linux 未
  # 提供该（6.3+ 才引入的）helper，clang -Werror 报隐式声明中断编译。
  # 按源码内容检测：helper 齐备（6.6+ 原生）或无调用时自动跳过，
  # 不再按 OS_PATCH_LEVEL 猜测命中范围（android13-5.10 / android14-5.15 的
  # 2024-11 分支与 android12-5.10 / android13-5.15 同样命中）。
  if grep -qF 'vm_flags_clear(new_vma, VM_PAD_MASK);' ./mm/mmap.c \
    && ! grep -Rqs 'vm_flags_clear' ./include/linux; then
    sed -i 's/vm_flags_clear(new_vma, VM_PAD_MASK);/new_vma->vm_flags \&= ~VM_PAD_MASK;/' ./mm/mmap.c
    echo "已替换 mm/mmap.c 缺失 helper 的 vm_flags_clear 调用（VMA padding 半回移兼容）"
  fi
}

fix_task_mmu_show_pad() {
  local max_sub="$1"
  local excluded_patch_level="${2:-}"

  # 仅固定旧版 SUSFS 补丁会引入 goto show_pad，最新版已不再包含该代码
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le "$max_sub" ]] \
    && { [[ -z "$excluded_patch_level" ]] || [[ "$OS_PATCH_LEVEL" != "$excluded_patch_level" ]]; }; then
    sed -i -e 's/goto show_pad;/return 0;/' ./fs/proc/task_mmu.c
  fi
}

# mmap.c 的 vm_flags_clear 半回移修复对所有内核统一按内容检测（函数内部自带
# 守卫，helper 齐备或无调用时为空操作），覆盖各 android 版本 2024-11 起
# 持续更新的 deprecated 分支
fix_missing_vm_flags_clear

# Android 12 - 5.10 修复
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  fix_task_mmu_show_pad 209
fi

# Android 13 - 5.15 修复
if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  fix_task_mmu_show_pad 148 "2024-05"
fi

# Android 14 - 6.1 修复
if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  fix_task_mmu_show_pad 75 "2024-05"
fi

# Android 15 - 6.6 修复
if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  # 修复老版 SukiSU-Nova 6.6.50~6.6.58: task_mmu.c 打入 SUSFS 后使用 vma，但旧源码没有对应声明
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -ge 50 && "$CURRENT_SUB" -le 58 ]] \
    && grep -qF 'vma = find_vma(mm, start_vaddr);' ./fs/proc/task_mmu.c; then
    TASK_MMU_PATCH="$KERNEL_PATCHES/wild/archived/susfs_fix_patches/v2.1.0/a15-6.6/task_mmu.c.patch"
    if [ ! -f "$TASK_MMU_PATCH" ]; then
      echo "::error::补丁不存在: $TASK_MMU_PATCH"
      exit 1
    fi
    cp "$TASK_MMU_PATCH" ./
    if patch -p1 --dry-run < task_mmu.c.patch >/dev/null 2>&1; then
      patch -p1 --no-backup-if-mismatch < task_mmu.c.patch
      echo "已应用 Android 15 6.6.50~6.6.58 task_mmu.c 归档修复补丁"
    else
      echo "Android 15 6.6.50~6.6.58 task_mmu.c 归档修复补丁已应用或当前上下文不匹配，跳过"
    fi
  fi
fi

# Android 16 - 6.12 修复
if [[ "$ANDROID_VERSION" == "android16" && "$KERNEL_VERSION" == "6.12" ]]; then
  # 固定旧版 SukiSU-Nova 在 6.12 上会重复定义 setresuid hook
  SETUID_HOOK="$KERNEL_ROOT/common/drivers/kernelsu/setuid_hook.c"
  if [[ -n "$LEGACY_SUKISU_CONFIG" && -f "$SETUID_HOOK" ]] \
    && grep -qF 'defined(CONFIG_KSU_MANUAL_HOOK))' "$SETUID_HOOK"; then
    sed -i 's/defined(CONFIG_KSU_MANUAL_HOOK))/!defined(CONFIG_KSU_SUSFS) \&\& defined(CONFIG_KSU_MANUAL_HOOK))/' "$SETUID_HOOK"
    echo "已修复 setuid_hook.c 重复定义问题"
  fi
fi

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
