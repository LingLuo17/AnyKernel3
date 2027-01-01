#!/usr/bin/env bash
# Called from KERNEL_ROOT with the source commit selected by get-manager.
set -euo pipefail
source "$GITHUB_WORKSPACE/scripts/git_helpers.sh"
source_info=$(python3 "$GITHUB_WORKSPACE/scripts/ksu_manager.py" "$KSU_VARIANT" --source)
read -r upstream branch <<< "$source_info"
repo="$upstream.git"

if [[ -n "$KSU_COMMIT" && ! "$KSU_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::Invalid manager commit"
  exit 1
fi
if [[ "$KSU_VARIANT" == KernelSU-Next && -z "$KSU_COMMIT" ]]; then
  echo "::error::KernelSU-Next requires the official manager commit"
  exit 1
fi

setup_sukisu() {
  local ref=main
  if [[ "$ENABLE_SUSFS" == true ]]; then
    branch=builtin
  fi
  clone_with_retry "$repo" KernelSU --branch "$branch" --depth 1 --single-branch --no-tags --filter=blob:none --sparse
  git -C KernelSU sparse-checkout set kernel uapi
  if [[ -n "$KSU_COMMIT" ]]; then
    ref=$KSU_COMMIT
    if [[ "$branch" == main && "$(git -C KernelSU rev-parse HEAD)" != "$ref" ]]; then
      retry_git -C KernelSU fetch --depth 1 --no-tags origin "$ref"
      git -C KernelSU checkout --detach "$ref"
    fi
  fi

  # Compare with the selected APK, without injecting APIs from a moving main branch.
  if [[ "$branch" == builtin ]]; then
    local route=branch/main
    if [[ -n "$KSU_COMMIT" ]]; then route="commit/$KSU_COMMIT"; fi
    local required provided
    required=$(curl -fsSL --retry 3 --max-time 60 "$upstream/raw/$route/uapi/supercall.h" | read_uapi)
    provided=$(read_uapi < KernelSU/uapi/supercall.h)
    if [[ ! "$required" =~ ^[0-9]+$ || ! "$provided" =~ ^[0-9]+$ ]] || (( provided < required )); then
      echo "::error::SukiSU-Nova UAPI mismatch (manager=$required, builtin=$provided)"
      exit 1
    fi
  fi

  local api="${upstream%/shirkneko/SukiSU}/api/v1/repos/shirkneko/SukiSU"
  SUKISU_MAIN_COMMIT_COUNT=$(curl -fsSL --retry 3 --max-time 30 -D - -o /dev/null "$api/commits?sha=$ref&limit=1" |
    tr -d '\r' | awk 'tolower($1) == "x-total-count:" { n=$2 } END { print n }')
  [[ "$SUKISU_MAIN_COMMIT_COUNT" =~ ^[0-9]+$ ]] || { echo "::error::Invalid SukiSU commit count"; exit 1; }
  SUKISU_RELEASE_TAG=$(curl -fsSL --retry 3 --max-time 30 "$api/releases/latest" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"].removeprefix("v"))')
  [[ "$SUKISU_RELEASE_TAG" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "::error::Invalid SukiSU release"; exit 1; }
  export SUKISU_MAIN_COMMIT_COUNT SUKISU_RELEASE_TAG
  version=$((30996 + SUKISU_MAIN_COMMIT_COUNT))
  bash "$GITHUB_WORKSPACE/scripts/ksu_post_setup.sh" KernelSU sukisu
}

read_uapi() {
  sed -nE 's/^.*KERNEL_SU_UAPI_VERSION[[:space:]=]+([0-9]+);?[[:space:]]*$/\1/p'
}

setup_finasu() {
  if [ -z "$KSU_CERT_SIZE" ] || [ -z "$KSU_CERT_HASH" ]; then
    echo "管理器证书未由 get-manager 传入，回退到 FinaSU 最新 Release APK 提取..."
    REL_APK=$(mktemp -d)/manager.apk
    REL_JSON=""
    for ATTEMPT in 1 2 3; do
      REL_JSON=$(curl -s --fail --max-time 30 \
        "https://api.github.com/repos/LyraVoid/FinaSU/releases/latest") \
        && [ -n "$REL_JSON" ] && break
      echo "获取 Release 信息失败，重试 ($ATTEMPT/3)..."
      sleep 5
    done
    REL_URL=$(printf '%s' "$REL_JSON" | python3 -c \
      "import json,sys; d=json.load(sys.stdin); print(next(a['browser_download_url'] for a in d.get('assets',[]) if a['name'].endswith('.apk')))" 2>/dev/null || true)
    if [ -z "$REL_URL" ]; then
      echo "::error::无法获取 FinaSU 管理器签名证书：get-manager 未传入且最新 Release 中没有 APK 资产，FinaSU 管理器将无法被内核识别"
      exit 1
    fi
    curl -sL --fail --retry 3 --max-time 300 -o "$REL_APK" "$REL_URL" || {
      echo "::error::下载 FinaSU Release APK 失败，无法提取管理器签名证书"
      exit 1
    }
    CERT_INFO=$(python3 "$GITHUB_WORKSPACE/scripts/finasu_compat/extract_manager_cert.py" "$REL_APK" | head -n1)
    KSU_CERT_SIZE=$(echo "$CERT_INFO" | awk '{print $1}')
    KSU_CERT_HASH=$(echo "$CERT_INFO" | awk '{print $2}')
  fi
  if [[ ! "$KSU_CERT_SIZE" =~ ^0x[0-9a-fA-F]+$ || ! "$KSU_CERT_HASH" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "::error::FinaSU 管理器签名证书提取失败，FinaSU 管理器将无法被内核识别"
    exit 1
  fi
  echo "注入 FinaSU 管理器签名证书到内核第二信任槽: size=$KSU_CERT_SIZE sha256=$KSU_CERT_HASH"
  awk -v size="$KSU_CERT_SIZE" -v hash="$KSU_CERT_HASH" '
    !done && /^ccflags-y \+= -DEXPECTED_HASH=/ {
      print
      print "# injected by GKI_FinaSU_SUSFS: trust the official FinaSU manager via the second signature slot"
      print "KSU_EXPECTED_SIZE2 := " size
      print "KSU_EXPECTED_HASH2 := " hash
      print "KSU_SECOND_SIGNATURE_RELEASE := 1"
      done = 1
      next
    }
    { print }
  ' KernelSU/kernel/Kbuild > KernelSU/kernel/Kbuild.new && mv KernelSU/kernel/Kbuild.new KernelSU/kernel/Kbuild
  grep -q "^KSU_EXPECTED_SIZE2 := " KernelSU/kernel/Kbuild \
    && grep -q "^KSU_EXPECTED_HASH2 := " KernelSU/kernel/Kbuild \
    && grep -q "^KSU_SECOND_SIGNATURE_RELEASE := 1" KernelSU/kernel/Kbuild \
    || { echo "::error::Kbuild 注入失败（锚点行缺失，FinaSU 上游 Kbuild 结构可能已变化）"; exit 1; }
  bash "$GITHUB_WORKSPACE/scripts/ksu_post_setup.sh" KernelSU finasu
}

version=""
if [[ "$KSU_VARIANT" == SukiSU-Nova ]]; then
  setup_sukisu
else
  clone_with_retry "$repo" KernelSU --branch "$branch" --no-checkout
  target=${KSU_COMMIT:-origin/$branch}
  if [[ -n "$KSU_COMMIT" ]] && ! git -C KernelSU cat-file -e "$KSU_COMMIT^{commit}" 2>/dev/null; then
    retry_git -C KernelSU fetch "$repo" "$KSU_COMMIT"
  fi
  git -C KernelSU checkout --detach "$target"
  [[ "$(git -C KernelSU rev-parse HEAD)" == "$(git -C KernelSU rev-parse "$target^{commit}")" ]]
  count=$(git -C KernelSU rev-list --count HEAD)
  version=$((30000 + count))
  case "$KSU_VARIANT" in
    KernelSU)
      sed -i '/fetch --unshallow/d' KernelSU/kernel/Kbuild
      printf '\nKSU_VERSION := %s\n' "$version" >> KernelSU/kernel/Kbuild
      ;;
    KernelSU-Next)
      # The manager CI derives both values from this exact official commit.
      tag=$(git -C KernelSU describe --tags --always)
      if [[ ! "$tag" =~ ^v[0-9]+(\.[0-9]+)+(-[0-9]+-g[0-9a-f]+)?$ || ${#tag} -ge 32 ]]; then
        echo "::error::Invalid official KernelSU-Next version tag: $tag"
        exit 1
      fi
      uapi=$(read_uapi < KernelSU/uapi/supercall.h)
      [[ "$uapi" =~ ^[0-9]+$ ]] || { echo "::error::Missing KernelSU-Next UAPI version"; exit 1; }
      echo "KernelSU-Next: source=$KSU_COMMIT version=$version tag=$tag UAPI=$uapi"
      echo "KSUN_BUILD_TAG=$tag" >> "$GITHUB_ENV"
      # The SUSFS port needs pristine upstream Kbuild as its patch base.
      if [[ "$ENABLE_SUSFS" != true ]]; then
        if ! sed -i '/^KSU_GIT_TAG :=/s/git describe --tags --abbrev=0/git describe --tags --always/' KernelSU/kernel/Kbuild ||
           ! grep -qF 'git describe --tags --always' KernelSU/kernel/Kbuild; then
          echo "::error::Could not preserve the official KernelSU-Next version tag"
          exit 1
        fi
      fi
      ;;
    BakaSU)
      version=$((30700 + count))
      bash "$GITHUB_WORKSPACE/scripts/ksu_post_setup.sh" KernelSU bakasu
      ;;
    FinaSU) setup_finasu ;;
  esac
fi

# All five variants expose the driver at KernelSU/kernel.
drivers=common/drivers
ln -sfnT ../../KernelSU/kernel "$drivers/kernelsu"
grep -q 'obj-.*CONFIG_KSU.*kernelsu/' "$drivers/Makefile" ||
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$drivers/Makefile"
grep -qF 'source "drivers/kernelsu/Kconfig"' "$drivers/Kconfig" ||
  printf '\nsource "drivers/kernelsu/Kconfig"\n' >> "$drivers/Kconfig"
echo "$KSU_VARIANT: driver=$(git -C KernelSU rev-parse HEAD) manager=${KSU_COMMIT:-unknown} version=$version"
echo "KSU_LATEST_COMMIT_DATE=$(git -C KernelSU log -1 --format='%ci')" >> "$GITHUB_ENV"
echo "KSU_BUILD_VERSION=$version" >> "$GITHUB_ENV"
