#!/usr/bin/env bash
# Run from kernel/common after saving the stock GKI defconfig.
set -euo pipefail

slot=$1
patches="$KERNEL_PATCHES/common/droidspaces"
case "$slot" in
  123|345|678) slots="${slot:0:1}_${slot:1:1}_${slot:2:1}" ;;
  *) echo "::error::未知的 Droidspaces 槽位 $slot"; exit 1 ;;
esac

# The SYSVIPC and mqueue changes must land together. Never enable the IPC
# configs after a partial patch, or use a different vendor slot implicitly.
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
stage_patch() {
  local file="$patches/$1" fuzz=${2:-2}
  [[ -s $file ]] || return 1
  if patch -d "$stage" --fuzz="$fuzz" --dry-run -R -f -p1 < "$file" >/dev/null 2>&1; then
    echo "已应用 $1"
  else
    patch -d "$stage" --fuzz="$fuzz" --batch --forward --no-backup-if-mismatch -p1 < "$file"
  fi
}

task_struct() {
  sed -n '/^struct task_struct {/,/^};/p' "$stage/include/linux/sched.h"
}

prepare_ipc() {
  local sched=include/linux/sched.h user=include/linux/sched/user.h
  local files=("$sched") n
  if [[ $KERNEL_VERSION == 5.10 ]]; then files+=("$user"); fi
  cp --parents "${files[@]}" "$stage/" || return 1

  case "$KERNEL_VERSION" in
    5.10|5.15|6.1|6.6)
      # Adjacent slots can be in use. Match the three selected reservations
      # inside task_struct before allowing variation in the outer context.
      for n in ${slots//_/ }; do
        task_struct | grep -F "ANDROID_KABI_RESERVE($n);" >/dev/null || return 1
      done
      stage_patch "fix_sysvipc_kabi_$slots.patch" 3 || return 1
      task_struct | grep -F "ANDROID_KABI_USE(${slot:0:1}, struct sysv_sem sysvsem)" >/dev/null || return 1
      task_struct | grep -F "ANDROID_KABI_RESERVE(${slot:2:1}), struct sysv_shm sysvshm)" >/dev/null || return 1
      if [[ $KERNEL_VERSION == 5.10 ]]; then
        stage_patch fix_abi_padding_for_posix_mqueue.patch || return 1
      fi
      ;;
    6.12) stage_patch fix_sysvipc_kabi_a16-6.12.patch || return 1 ;;
    *) return 1 ;;
  esac
}

# rust_binder.ko needs both symbols when IPC namespaces are enabled.
export_ipc() {
  local path=$1 symbol=$2
  if ! grep -Eq "^[[:space:]]*EXPORT_SYMBOL(_GPL)?\\($symbol\\);" "$path"; then
    grep -Eq "^(struct ipc_namespace $symbol = |void $symbol\\()" "$path" ||
      { echo "::error::$path 缺少 $symbol 定义"; exit 1; }
    printf '\nEXPORT_SYMBOL_GPL(%s);\n' "$symbol" >> "$path"
  fi
}

flags=(
  -e NAMESPACES -e PID_NS -e USER_NS -e DEVTMPFS
  -e BINFMT_MISC -e BINFMT_SCRIPT -e BINFMT_ELF -e OVERLAY_FS
  -e TMPFS_POSIX_ACL -e TMPFS_XATTR -e MACVLAN
  -e NETFILTER_XT_MATCH_ADDRTYPE -e IP6_NF_NAT -e IP6_NF_TARGET_MASQUERADE
  -e IP_NF_TARGET_REJECT -e IP6_NF_TARGET_REJECT -e NETFILTER_XT_TARGET_LOG
  -e NETFILTER_XT_MATCH_RECENT -e IP_SET -e IP_SET_HASH_IP -e IP_SET_HASH_NET
  -e NETFILTER_XT_SET
)

reason=""
if [[ $KERNEL_VERSION == 6.18 ]]; then
  # WildKernels omits the IPC fragment here: changing task_struct breaks GKI CRCs.
  reason="6.18 尚无保持 GKI ABI 的 SYSVIPC 补丁"
elif prepare_ipc; then
  cp "$stage/include/linux/sched.h" include/linux/sched.h
  if [[ $KERNEL_VERSION == 5.10 ]]; then
    cp "$stage/include/linux/sched/user.h" include/linux/sched/user.h
  fi
  flags+=(-e SYSVIPC -e POSIX_MQUEUE -e IPC_NS)
  if [[ $KERNEL_VERSION == 6.12 ]]; then
    export_ipc ipc/msgutil.c init_ipc_ns
    export_ipc ipc/namespace.c put_ipc_ns
  fi
  echo "DROIDSPACES_IPC=true" >> "$GITHUB_ENV"
else
  reason="$KERNEL_VERSION 的上游 kABI 补丁与所选槽位 $slot 或当前源码不匹配"
fi

if [[ -n $reason ]]; then
  echo "::notice::Droidspaces 保留原有 IPC 配置，$reason"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    echo "> **Droidspaces** 保留原有 IPC 配置，$reason。其余容器功能继续构建。" >> "$GITHUB_STEP_SUMMARY"
  fi
fi
if [[ $ANDROID_VERSION-$KERNEL_VERSION == android15-6.6 ]] &&
   grep -q '^CONFIG_ANDROID_PARANOID_NETWORK=y$' "$DEFCONFIG"; then
  flags+=(-d ANDROID_PARANOID_NETWORK)
fi
bash scripts/config --file "$DEFCONFIG" "${flags[@]}"
echo "Droidspaces 基础配置已启用 ($ANDROID_VERSION-$KERNEL_VERSION)"
