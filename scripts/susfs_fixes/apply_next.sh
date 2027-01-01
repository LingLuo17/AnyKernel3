#!/usr/bin/env bash
# Apply the unified WildKernels port to the manager's official Next revision.
set -euo pipefail

cd "$KERNEL_ROOT/KernelSU"
if [[ $(git rev-parse HEAD) != "$KSU_COMMIT" ]]; then
  echo "::error::KernelSU-Next checkout differs from the manager commit"
  exit 1
fi

header="$SUSFS4KSU/kernel_patches/include/linux/susfs.h"
version=$(awk -F'"' '/^#define[[:space:]]+SUSFS_VERSION[[:space:]]/ { print $2; exit }' "$header")
if [[ ! "$version" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "::error::Unknown SUSFS version in $header"
  exit 1
fi
patches="$KERNEL_PATCHES/next/susfs_fix_patches/$version"
port="$patches/0001-susfs-port-to-kernelsu-next-dev.patch"
mode="$patches/overwrite_hook_mode.patch"
if [[ ! -s "$port" || ! -s "$mode" ]]; then
  echo "::error::Missing unified KernelSU-Next patches for SUSFS $version"
  exit 1
fi
echo "KernelSU-Next $KSU_COMMIT, SUSFS $version, kernel_patches $(git -C "$KERNEL_PATCHES" rev-parse HEAD)"
git apply --whitespace=nowarn "$port" "$mode"

if ! sed -i '/^KSU_GIT_TAG :=/s/git describe --tags --abbrev=0/git describe --tags --always/' kernel/Kbuild ||
   ! grep -qF 'git describe --tags --always' kernel/Kbuild; then
  echo "::error::Could not preserve the official KernelSU-Next version tag"
  exit 1
fi

if ! git diff --quiet HEAD -- uapi || ! grep -qx 'config KSU_SUSFS' kernel/Kconfig ||
   grep -Eq 'hook/(syscall_hook_manager|syscall_event_bridge|tp_marker|lsm_hook)\.o' kernel/Kbuild; then
  echo "::error::Unexpected KernelSU-Next UAPI or hook configuration after applying SUSFS $version"
  exit 1
fi

# Out-of-tree builds may already include srctree in src. Kleaf on 6.12+
# also needs absolute paths for the driver's exported headers.
sed -i 's|^KSU_KERNEL_DIR := $(srctree)/$(src)$|KSU_KERNEL_DIR := $(if $(wildcard $(srctree)/$(src)/Kbuild),$(srctree)/$(src),$(src))|' kernel/Kbuild
if [[ "$KERNEL_VERSION" == 6.12 || "$KERNEL_VERSION" == 6.18 ]]; then
  sed -i -E '/^KSU_KERNEL_DIR := .*[$][(]src[)]/s/^KSU_KERNEL_DIR := (.*)$/KSU_KERNEL_DIR := $(abspath \1)/' kernel/Kbuild
  sed -i '/^ccflags-y .* -I$(KSU_KERNEL_DIR)\/include$/s@$@ -I$(KSU_KERNEL_DIR)/include/uapi@' kernel/Kbuild
  grep -Fq 'KSU_KERNEL_DIR := $(abspath ' kernel/Kbuild &&
    grep -Fq -- '-I$(KSU_KERNEL_DIR)/include/uapi' kernel/Kbuild ||
    { echo "::error::Unexpected KernelSU-Next include paths for $KERNEL_VERSION"; exit 1; }
fi
