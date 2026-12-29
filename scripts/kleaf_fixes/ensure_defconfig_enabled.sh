#!/usr/bin/env bash
set -euo pipefail

if (( $# < 2 )); then
  echo "usage: $0 <defconfig> <symbol>..." >&2
  exit 2
fi

defconfig=$1
shift
if [[ ! -f "$defconfig" ]]; then
  echo "::error::defconfig not found: $defconfig"
  exit 1
fi

for symbol in "$@"; do
  if [[ ! "$symbol" =~ ^[A-Z0-9_]+$ ]]; then
    echo "::error::invalid Kconfig symbol: $symbol"
    exit 2
  fi

  key="CONFIG_$symbol"
  tmp=$(mktemp "${defconfig}.tmp.XXXXXX")
  if ! awk -v key="$key" '
    BEGIN {
      prefix = key "="
      unset = "# " key " is not set"
      found = 0
    }
    index($0, prefix) == 1 || $0 == unset {
      if (!found++) print prefix "y"
      next
    }
    { print }
    END {
      if (!found) print prefix "y"
    }
  ' "$defconfig" > "$tmp"; then
    rm -f "$tmp"
    exit 1
  fi

  chmod --reference="$defconfig" "$tmp"
  mv "$tmp" "$defconfig"
done
