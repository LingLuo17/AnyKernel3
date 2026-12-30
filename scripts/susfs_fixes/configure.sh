#!/usr/bin/env bash
# Both the enabled and disabled paths operate on the selected driver's Kconfig.
set -euo pipefail
cd "$KERNEL_ROOT"
kconfig=KernelSU/kernel/Kconfig
if [[ "$ENABLE_SUSFS" == false ]]; then
  if grep -qsE '^[[:space:]]*config[[:space:]]+KSU_SUSFS([[:space:]]|$)' "$kconfig"; then
    echo "# CONFIG_KSU_SUSFS is not set" >> "$DEFCONFIG"
  fi
  exit 0
fi
[[ "$ENABLE_SUSFS" == true ]] || { echo "::error::Invalid ENABLE_SUSFS"; exit 1; }

if [[ "$KSU_VARIANT" == FinaSU ]]; then
  bash KernelSU/kernel/tools/check_susfs_inline.sh common
fi

python3 "$GITHUB_WORKSPACE/scripts/susfs_fixes/inline.py" configure "$KSU_VARIANT" "$DEFCONFIG"

# KernelSU and Next have no separate inline selector. Check the resolved
# dispatcher objects, not shared helpers such as FinaSU's tp_marker.o.
kbuild=KernelSU/kernel/Kbuild
[[ -s "$kbuild" ]] || { echo "::error::Missing $kbuild"; exit 1; }
if ! grep -q '^ksu_other_hooks :=' "$kbuild"; then
  cat >> "$kbuild" <<'EOF'

ifneq ($(filter y m,$(CONFIG_KSU)),)
ksu_other_hooks := $(filter hook/syscall_hook_manager.o hook/syscall_event_bridge.o,$(kernelsu-objs) $(kernelsu-y))
ifneq ($(strip $(ksu_other_hooks)),)
$(error SUSFS Inline conflicts with $(ksu_other_hooks))
endif
endif
EOF
fi
