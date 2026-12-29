#!/usr/bin/env bash
# Retry network operations only. Never retry a failed patch or delete a checkout.
retry_git() {
  local attempt delay
  for attempt in 1 2 3 4 5; do
    if git "$@"; then return 0; fi
    if (( attempt == 5 )); then return 1; fi
    delay=$((15 * (1 << (attempt - 1)) + RANDOM % 10))
    echo "::warning::Git 请求失败（$attempt/5），$delay 秒后重试" >&2
    sleep "$delay" || return 1
  done
}

clone_with_retry() {
  local repo="$1" dest="$2" parent base temp attempt delay rc=1
  shift 2
  if [[ -e "$dest" || -L "$dest" ]]; then
    echo "::error::Clone destination already exists: $dest" >&2
    return 1
  fi

  parent=$(dirname -- "$dest")
  base=$(basename -- "$dest")
  for attempt in 1 2 3 4 5; do
    temp=$(mktemp -d "$parent/.$base.clone.XXXXXX") || return 1
    if git clone "$@" "$repo" "$temp"; then
      if mv -- "$temp" "$dest"; then
        return 0
      else
        rc=$?
      fi
    else
      rc=$?
    fi
    rm -rf -- "$temp"
    if (( attempt < 5 )); then
      delay=$((15 * (1 << (attempt - 1)) + RANDOM % 10))
      echo "::warning::Clone failed ($attempt/5, exit $rc), retrying in ${delay}s" >&2
      sleep "$delay" || return 1
    fi
  done

  echo "::error::Clone failed after 5 attempts: $repo" >&2
  return "$rc"
}
