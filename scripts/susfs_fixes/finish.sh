#!/usr/bin/env bash
# Resolve known rejects and restore temporary source adjustments. Sourced by apply.sh.

# fs/proc/task_mmu.c（6.12.69+）：show_smap 重构（vma_pages → vma_data_pages）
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

# 还原仅用于补丁匹配的临时源码调整
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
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

fix_missing_vm_flags_clear
