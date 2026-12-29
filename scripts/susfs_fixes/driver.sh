#!/usr/bin/env bash
# Driver-specific checks and existing compatibility patches. Sourced by apply.sh.

verify_finasu_native_susfs() {
  local FINASU_KSU="$KERNEL_ROOT/KernelSU/kernel"
  local SYM

  if [ ! -f "$FINASU_KSU/extension/susfs.c" ]; then
    echo "::error::FinaSU 未包含原生 SUSFS 集成（缺少 KernelSU/kernel/extension/susfs.c）。" >&2
    exit 1
  fi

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

apply_ksu_susfs_patch() (
  local patch="$2" check_output line path ref index_file candidate="" failed_paths=""
  cd "$1" || return 1

  if check_output=$(git apply --check --whitespace=nowarn "$patch" 2>&1); then
    git apply --whitespace=nowarn "$patch"
    return
  fi

  while IFS= read -r line; do
    path=$(printf '%s\n' "$line" | sed -nE 's/^error: patch failed: (.*):[0-9]+$/\1/p')
    [[ "$path" == kernel/* ]] || continue
    if ! printf '%s\n' "$failed_paths" | grep -Fxq "$path"; then
      if [[ -n "$failed_paths" ]]; then
        failed_paths="$failed_paths $path"
      else
        failed_paths="$path"
      fi
    fi
  done <<< "$check_output"

  if [[ -z "$failed_paths" ]]; then
    printf '%s\n' "$check_output" >&2
    echo "::error::KernelSU SUSFS 补丁失败，未能识别冲突文件" >&2
    return 1
  fi

  # Stable manager tags can lag behind the source state expected by 10_enable.
  # Find an upstream ref where the full patch applies, then update only rejected
  # files so manager identity and unrelated driver code stay intact.
  for ref in origin/main a142d896; do
    git rev-parse --verify "$ref^{commit}" >/dev/null 2>&1 || continue
    index_file=$(mktemp) || return 1
    rm -f "$index_file"
    if GIT_INDEX_FILE="$index_file" git read-tree "$ref" && GIT_INDEX_FILE="$index_file" git apply --cached --check --whitespace=nowarn "$patch"; then
      candidate="$ref"
      rm -f "$index_file"
      break
    fi
    rm -f "$index_file"
  done

  if [[ -z "$candidate" ]]; then
    printf '%s\n' "$check_output" >&2
    echo "::error::SUSFS 10_enable 补丁无法应用于 KernelSU 当前源码或已知上游基线" >&2
    return 1
  fi
  if git diff --quiet HEAD "$candidate" -- $failed_paths; then
    echo "::error::KernelSU 冲突文件与补丁基线相同，拒绝跳过冲突" >&2
    return 1
  fi

  echo "KernelSU: 从 $candidate 同步 SUSFS 冲突文件的上游修复: $failed_paths"
  if ! git diff --binary HEAD "$candidate" -- $failed_paths | git apply --whitespace=nowarn -; then
    echo "::error::无法同步 KernelSU SUSFS 冲突文件的上游修复" >&2
    return 1
  fi
  git apply --check --whitespace=nowarn "$patch" || return 1
  git apply --whitespace=nowarn "$patch"
)

verify_official_susfs_driver() {
  local LABEL="$1"
  local KDIR="$KERNEL_ROOT/KernelSU/kernel"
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
    verify_finasu_native_susfs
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
  *) echo "::error::Unknown KernelSU variant: $KSU_VARIANT" >&2; exit 1 ;;
esac

# 10_enable 会重写 setuid_hook.c，等各变体的 SUSFS 驱动就绪后再保留过滤器。
case "$KSU_VARIANT" in
  KernelSU|KernelSU-Next|SukiSU-Nova)
    python3 "$SCRIPT_DIR/preserve_seccomp.py" "$KSU_VARIANT" "$KERNEL_ROOT/KernelSU/kernel/hook/setuid_hook.c"
    ;;
esac
