#!/usr/bin/env bash
set -euo pipefail
source "$GITHUB_WORKSPACE/scripts/git_helpers.sh"

branch="gki-$ANDROID_VERSION-$KERNEL_VERSION"
info=$(python3 "$GITHUB_WORKSPACE/scripts/susfs_fixes/sources.py" "$branch")
read -r repo revision <<< "$info"
clone_with_retry "$repo" "$SUSFS4KSU" --branch "$branch" --no-checkout
cd "$SUSFS4KSU"
git checkout --detach "${revision:-HEAD}"
echo "SUSFS $branch ($repo): $(git rev-parse HEAD)"
echo "SUSFS_LATEST_COMMIT_DATE=$(git log -1 --format='%ci')" >> "$GITHUB_ENV"

if [[ "$KSU_VARIANT" == KernelSU-Next ]]; then
  # Keep SUSFS-core compatibility fixes separate from the recorded base. The
  # KernelSU-Next driver itself is checked out from the official manager commit.
  commits=(
    c295ff24c3108934d1ed800510d62a8724ee2925
    08cbf196246bfec6844beaaf89073a5b49df2895
    2e6b9936e3ab100c21b76f708f1076f95112836e
  )
  # These commits update common/fs/susfs.c. They are not KernelSU driver commits
  # and are not contained in the selected GKI SUSFS branch.
  if ! git cat-file -e "${commits[-1]}^{commit}" 2>/dev/null; then
    retry_git fetch --no-tags https://gitlab.com/pershoot/susfs4ksu.git "${commits[-1]}"
  fi
  for commit in "${commits[@]}"; do
    if git merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
      echo "SUSFS compatibility fix $commit is already present"
      continue
    fi
    git cherry-pick --no-commit "$commit" || {
      echo "::error::Cannot apply SUSFS compatibility fix $commit to $branch" >&2
      exit 1
    }
  done
fi
