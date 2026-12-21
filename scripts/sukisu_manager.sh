#!/usr/bin/env bash
set -euo pipefail

CHANNEL="${1:-release}"
REPO_API="https://git.nya.shirkneko.top:20003/api/v1/repos/shirkneko/SukiSU"

case "$CHANNEL" in
  最新*|测试*|latest*|test*|HEAD*) RELEASE_PATH="tags/manager-ci" ;;
  *) RELEASE_PATH="latest" ;;
esac

RELEASE=$(curl -fsSL --retry 3 --max-time 30 "$REPO_API/releases/$RELEASE_PATH")
TAG=$(jq -er '.tag_name' <<< "$RELEASE")
# 正式版可能只有不带 ABI 的通用包，分架构发布时优先 arm64-v8a。
ASSET=$(jq -r '
  [ .assets[]?
    | select(.name | test("_[0-9]+(-(arm64-v8a|universal))?-release\\.apk$"))
    | select(.name | test("debug|spoofed|wear"; "i") | not) ]
  | sort_by(.name | contains("-arm64-v8a-") | not)
  | .[0] // empty | [.name, .browser_download_url] | @tsv
' <<< "$RELEASE")
if [ -z "$ASSET" ]; then
  echo "::error::SukiSU-Nova $TAG 中没有可用的管理器 APK"
  exit 1
fi
IFS=$'\t' read -r APK_NAME URL <<< "$ASSET"
VERSION="${APK_NAME##*_}"
VERSION="${VERSION%%-*}"

REF="$TAG"
if [ "$RELEASE_PATH" = "tags/manager-ci" ]; then
  # 滚动标签和 main 都可能与本次 APK 不同步，优先使用发布说明记录的构建提交。
  REF=$(jq -r '[(.body // "") | capture("^- Commit: `(?<sha>[0-9a-f]{40})`"; "m").sha][0] // "main"' <<< "$RELEASE")
fi

# 通过上游 Forgejo API 一次获取目标 ref 的提交 SHA 与累计提交数（无需全量 git clone）
HDR_FILE=$(mktemp)
BODY_FILE=$(mktemp)
trap 'rm -f "$HDR_FILE" "$BODY_FILE"' EXIT
curl -fsSL --retry 3 --retry-delay 3 --max-time 30 -G \
  --data-urlencode "sha=$REF" --data "limit=1" \
  -D "$HDR_FILE" -o "$BODY_FILE" "$REPO_API/commits"

COMMIT=$(jq -r '.[0].sha // empty' "$BODY_FILE")
COUNT=$(tr -d '\r' < "$HDR_FILE" | sed -n 's/^[Xx]-[Tt]otal-[Cc]ount:[[:space:]]*\([0-9]*\).*/\1/p' | tail -n 1)
if [ -z "$COMMIT" ] || ! [[ "${COUNT:-}" =~ ^[0-9]+$ ]]; then
  echo "::error::无法从 SukiSU-Nova 上游 API 获取 $REF 对应的提交或版本计数"
  exit 1
fi
ACTUAL_VERSION=$((30000 + COUNT + 996))
if [ "$VERSION" -ne "$ACTUAL_VERSION" ]; then
  echo "::error::SukiSU-Nova $TAG 的 APK 版本 $VERSION 与 $REF 对应的版本 $ACTUAL_VERSION 不一致"
  exit 1
fi

mkdir -p manager-artifacts
curl -fsSL --retry 3 --max-time 300 -o "manager-artifacts/$(basename "$APK_NAME")" "$URL"
echo "SukiSU-Nova $TAG: 管理器 $VERSION，内核版本来源提交 $COMMIT"
echo "MANAGER_VERSION=$VERSION" >> "$GITHUB_ENV"
{
  echo "managerVer=$VERSION"
  echo "ksuCommit=$COMMIT"
  if [ "$RELEASE_PATH" = "latest" ]; then
    echo "channelTag=$TAG"
  fi
} >> "$GITHUB_OUTPUT"
