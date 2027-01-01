#!/usr/bin/env bash
# Prepare once. Only the compilation step is retried on timeout.
set -euo pipefail
cd "$KERNEL_ROOT"
build_config=common/build.config.gki.aarch64
fragment=arch/arm64/configs/ksu.fragment

prepare() {
  if [[ -f $build_config ]]; then
    sed -i -e 's/BUILD_SYSTEM_DLKM=1/BUILD_SYSTEM_DLKM=0/' \
      -e '\|MODULES_ORDER=android/gki_aarch64_modules|d' \
      -e '/KMI_SYMBOL_LIST_STRICT_MODE/d' "$build_config"
  fi
  # Legacy build.sh consumes the modified defconfig directly.
  if [[ -f build/build.sh ]]; then return; fi

  # diff returns 1 for a valid delta. Never restore the base on an I/O error.
  { diff "$DEFCONFIG.orig" "$DEFCONFIG" || [[ $? == 1 ]]; } |
    awk 'sub(/^> [[:space:]]*/, "")' > "common/$fragment"
  cp "$DEFCONFIG.orig" "$DEFCONFIG"
}

build() {
  if [[ -f build/build.sh ]]; then
    LTO=thin BUILD_CONFIG="$build_config" build/build.sh CC="/usr/bin/ccache clang"
  else
    local major minor lto=thin
    local -a options=()
    IFS=. read -r major minor <<< "$KERNEL_VERSION"
    if (( major > 6 || (major == 6 && minor >= 12) )); then lto=none; fi
    echo "=== KSU Fragment 内容 ==="
    cat "common/$fragment"
    echo "========================="
    if [[ -s common/$fragment ]]; then
      options+=("--defconfig_fragment=//common:$fragment")
    fi
    tools/bazel build --disk_cache="$HOME/.cache/bazel" --config=fast \
      --lto="$lto" "${options[@]}" //common:kernel_aarch64_dist
  fi
}

verify_image() {
  local image="$dist/Image" config="$log_dir/kernel.config"
  strings "$image" | grep 'Linux version'
  # Confirm the official KernelSU-Next commit's version was compiled into Image.
  if [[ ${KSU_VARIANT:-} == KernelSU-Next && -n ${KSU_BUILD_VERSION:-} ]]; then
    if ! LC_ALL=C grep -aEq "welcome to KernelSU version $KSU_BUILD_VERSION(,|$)" "$image" ||
       ! LC_ALL=C grep -azFxq -- "${KSUN_BUILD_TAG:?}" "$image"; then
      echo "::error::KernelSU-Next Image version does not match $KSUN_BUILD_TAG ($KSU_BUILD_VERSION)"
      return 1
    fi
  fi
  if [[ $ENABLE_SUSFS == true || $ENABLE_DROIDSPACES == true ||
        $ENABLE_BBG == true || $ENABLE_NETWORK == true ]]; then
    if ! sh common/scripts/extract-ikconfig "$image" > "$config"; then
      echo "::error::无法从 Image 提取最终内核配置，停止打包"
      return 1
    fi
    bash "$GITHUB_WORKSPACE/scripts/verify_features.sh" "$config"
    if [[ $ENABLE_SUSFS == true ]]; then
      python3 "$GITHUB_WORKSPACE/scripts/susfs_fixes/inline.py" verify "$KSU_VARIANT" "$config"
    fi
  fi
}

compile() {
  local log_dir="$GITHUB_WORKSPACE/build-logs" attempt=1 last status log dist
  mkdir -p "$log_dir"
  if [[ -s $log_dir/.compile-attempt ]] && read -r last < "$log_dir/.compile-attempt" &&
      [[ $last =~ ^[0-9]+$ ]]; then
    attempt=$((last + 1))
  fi
  echo "$attempt" > "$log_dir/.compile-attempt"
  log="$log_dir/compile-attempt-$attempt.log"
  if [[ -f build/build.sh ]]; then
    dist="$KERNEL_ROOT/out/$ANDROID_VERSION-$KERNEL_VERSION/dist"
  else
    dist="$KERNEL_ROOT/bazel-bin/common/kernel_aarch64"
  fi

  # Fail fast inside the build, but always record its exit code after tee.
  set +e
  (
    set -e
    echo "编译尝试: $attempt"
    echo "开始时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "当前 KSU 最新提交日期: ${KSU_LATEST_COMMIT_DATE:-未启用}"
    echo "当前 SUSFS 最新提交日期: ${SUSFS_LATEST_COMMIT_DATE:-未启用}"
    build
    verify_image
  ) 2>&1 | tee "$log"
  status=$?
  set -e
  {
    echo "结束时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "退出码: $status"
  } >> "$log"
  if (( status != 0 )); then return "$status"; fi
  echo "KERNEL_DIST=$dist" >> "$GITHUB_ENV"
}

case ${1:-} in
  prepare) prepare ;;
  compile) compile ;;
  *) echo "Usage: $0 {prepare|compile}" >&2; exit 2 ;;
esac
