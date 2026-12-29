#!/usr/bin/env bash
# Run from kernel/common. Only copy a complete, verified backport into the tree.
set -euo pipefail

patches="$KERNEL_PATCHES/common/ntsync"
driver=drivers/misc/ntsync.c
uapi=include/uapi/linux/ntsync.h
family="$ANDROID_VERSION-$KERNEL_VERSION"

skip() {
  echo "::notice::NTSync 已跳过 ($family)：$1"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    echo "> **NTSync 已跳过** ($family) $1" >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 0
}

complete() {
  local op
  [[ -s $driver && -s $uapi ]] || return 1
  for op in CREATE_SEM CREATE_MUTEX CREATE_EVENT WAIT_ANY WAIT_ALL; do
    grep -qw "NTSYNC_IOC_$op" "$driver" && grep -qw "NTSYNC_IOC_$op" "$uapi" || return 1
  done
  awk '
    /^(menuconfig|config|endmenu|source|menu)([[:space:]]|$)/ {
      active = ($1 == "config" && $2 == "NTSYNC")
      if (active) found++
    }
    active && $1 == "depends" && /BROKEN/ { broken = 1 }
    END { exit !(found == 1 && !broken) }
  ' drivers/misc/Kconfig &&
    grep -Eq '^obj-\$\(CONFIG_NTSYNC\)[[:space:]]*\+=[[:space:]]*ntsync\.o([[:space:]]|$)' drivers/misc/Makefile &&
    grep -Eq '^#[[:space:]]*define[[:space:]]+lockdep_assert\(' include/linux/lockdep.h &&
    grep -qw LOCK_STATE_NOT_HELD include/linux/lockdep.h
}

apply_patch() {
  if [[ ! -s $1 ]] || ! patch -d "$stage" -p1 --forward --batch --fuzz=0 < "$1"; then
    skip "无法完整应用上游补丁 $(basename "$1")"
  fi
}

# Linux stable prerequisites used by WildKernels. Test the source, since LTS
# backports can differ even for kernels with the same sublevel.
lockdep_patch() {
  local rev=cf92b9f129306fd4e61ad4a0fd108db12876e586
  local url="https://raw.githubusercontent.com/WildKernels/GKI_KernelSU_SUSFS/$rev/.github/actions/ntsync/patches"
  curl -fsSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 60 \
    "$url/$1" -o "$stage/$1" || skip "无法下载 $1"
  echo "$2  $stage/$1" | sha256sum -c - || skip "$1 校验失败"
  apply_patch "$stage/$1"
}

if complete; then
  echo "使用内核自带的完整 NTSync 驱动"
else
  case "$family" in
    android12-5.10|android13-5.10) platform=android12-5.10 ;;
    android13-5.15|android14-5.15) platform=android13-5.15 ;;
    android14-6.1|android15-6.6|android16-6.12) platform=$family ;;
    *) skip "内核驱动不完整，且没有对应的上游补丁" ;;
  esac

  # 6.12 has a semaphore-only driver marked BROKEN. Replace that pair only
  # after both the platform patch and the full driver have passed checks.
  if [[ -e $driver || -e $uapi ]]; then
    [[ $platform == android16-6.12 ]] || skip "已有驱动或 UAPI 与上游补丁不匹配"
    for path in "$driver" "$uapi"; do
      if [[ ! -s $path ]] || ! grep -qw NTSYNC_IOC_SEM_POST "$path" || grep -qw NTSYNC_IOC_WAIT_ANY "$path"; then
        skip "已有驱动或 UAPI 与 6.12 的信号量驱动不匹配"
      fi
    done
  fi

  stage=$(mktemp -d)
  trap 'rm -rf -- "$stage"' EXIT
  files=(drivers/misc/Kconfig drivers/misc/Makefile include/linux/lockdep.h)
  if [[ $KERNEL_VERSION == 5.10 ]]; then
    files+=(kernel/locking/lockdep.c)
  fi
  for path in "${files[@]}"; do
    [[ -f $path ]] || skip "内核缺少 $path"
  done
  cp --parents "${files[@]}" "$stage/"
  if [[ $KERNEL_VERSION == 5.10 ]]; then
    if ! grep -Fq '!!hlock->read == read' kernel/locking/lockdep.c; then
      lockdep_patch 0001-lockdep-detect-recursive-read.patch 0fd75ce04d08036968e016fa99f3f56f431e7fa373163f7c4eca8125216a52a0
    fi
    if ! grep -q 'lockdep_assert_none_held_once(' include/linux/lockdep.h; then
      lockdep_patch 0002-lockdep-assert-none-held.patch cb98a696674527ef8b52422f63772fb1c17c99bbac252df00b3874470d552822
    fi
  fi

  apply_patch "$patches/ntsync_compat_$platform.patch"
  apply_patch "$patches/ntsync_base.patch"
  (cd "$stage" && complete) || skip "补丁未提供完整的驱动、UAPI 或 lockdep 支持"
  mkdir -p include/uapi/linux
  for path in "${files[@]}" "$driver" "$uapi"; do
    cmp -s "$stage/$path" "$path" || cp -- "$stage/$path" "$path"
  done
fi

bash scripts/config --file "$DEFCONFIG" -e NTSYNC
echo "NTSYNC_ENABLED=true" >> "$GITHUB_ENV"
echo "NTSync 已启用 ($family)"
