#!/usr/bin/env bash
set -euo pipefail

KERNEL_SRC=common
if [ "$#" -gt 0 ]; then
  KERNEL_SRC=$1
fi
BBG_C="$KERNEL_SRC/security/baseband-guard/blkdev_helper.c"
PUBLIC_HEADER="$KERNEL_SRC/include/linux/blkdev.h"
PRIVATE_HEADER="$KERNEL_SRC/block/blk.h"

if [ ! -f "$BBG_C" ]; then
  echo "BBG blkdev_helper.c not found at $BBG_C, skipped"
  exit 0
fi
if ! grep -q 'blkdev_get_no_open' "$BBG_C"; then
  echo "BBG blkdev_helper.c has no blkdev_get_no_open call, skipped"
  exit 0
fi

api_form() {
  awk '
    { sub(/\r$/, ""); text = text " " $0 }
    END {
      if (text ~ /blkdev_get_no_open[[:space:]]*\([[:space:]]*dev_t[[:space:]]+[[:alpha:]_][[:alnum:]_]*[[:space:]]*,[[:space:]]*bool[[:space:]]+[[:alpha:]_][[:alnum:]_]*[[:space:]]*\)/) {
        print "two"
      } else if (text ~ /blkdev_get_no_open[[:space:]]*\([[:space:]]*dev_t[[:space:]]+[[:alpha:]_][[:alnum:]_]*[[:space:]]*\)/) {
        print "one"
      }
    }
  ' "$1"
}

API_FORM=
PRIVATE_API=0
if [ -f "$PUBLIC_HEADER" ]; then
  API_FORM=$(api_form "$PUBLIC_HEADER")
fi
if [ -z "$API_FORM" ] && [ -f "$PRIVATE_HEADER" ]; then
  API_FORM=$(api_form "$PRIVATE_HEADER")
  if [ -n "$API_FORM" ]; then
    PRIVATE_API=1
  fi
fi
if [ -z "$API_FORM" ]; then
  echo "No supported blkdev_get_no_open declaration in kernel headers, skipped"
  exit 0
fi

if ! perl -0ne '
  while (/\bblkdev_get_no_open\s*\(([^()]*)\)/sg) {
    my $args = $1;
    $args =~ s/\s+/ /g;
    $args =~ s/^ | $//g;
    exit 1 unless $args eq "dev" || $args eq "dev, true";
  }
' "$BBG_C"; then
  echo "Unsupported blkdev_get_no_open call in $BBG_C" >&2
  exit 1
fi

NEEDS_CALL=0
if [ "$API_FORM" = two ] && grep -Pzoq 'blkdev_get_no_open\s*\(\s*dev\s*\)' "$BBG_C"; then
  NEEDS_CALL=1
elif [ "$API_FORM" = one ] && grep -Pzoq 'blkdev_get_no_open\s*\(\s*dev\s*,\s*true\s*\)' "$BBG_C"; then
  NEEDS_CALL=1
fi

NEEDS_INCLUDE=0
if [ "$PRIVATE_API" -eq 1 ] && ! grep -Eq '^[[:space:]]*#[[:space:]]*include[[:space:]]*"blk\.h"' "$BBG_C"; then
  if ! grep -Eq '^[[:space:]]*#[[:space:]]*include[[:space:]]*<linux/blkdev\.h>' "$BBG_C"; then
    echo 'Cannot add private API include because linux/blkdev.h is missing' >&2
    exit 1
  fi
  NEEDS_INCLUDE=1
fi

if [ "$NEEDS_CALL" -eq 0 ] && [ "$NEEDS_INCLUDE" -eq 0 ]; then
  echo "BBG blkdev helper already matches the kernel API"
  exit 0
fi

TMP=$(mktemp "$(dirname -- "$BBG_C")/.blkdev_helper.XXXXXX")
INCLUDE_TMP=
cleanup() {
  rm -f -- "$TMP"
  if [ -n "$INCLUDE_TMP" ]; then rm -f -- "$INCLUDE_TMP"; fi
}
trap cleanup EXIT
cp -- "$BBG_C" "$TMP"

if [ "$NEEDS_CALL" -eq 1 ]; then
  if [ "$API_FORM" = two ]; then
    perl -0pi -e 's/\bblkdev_get_no_open\s*\(\s*dev\s*\)/blkdev_get_no_open(dev, true)/g' "$TMP"
  else
    perl -0pi -e 's/\bblkdev_get_no_open\s*\(\s*dev\s*,\s*true\s*\)/blkdev_get_no_open(dev)/g' "$TMP"
  fi
fi

if [ "$NEEDS_INCLUDE" -eq 1 ]; then
  INCLUDE_TMP=$(mktemp "$(dirname -- "$BBG_C")/.blkdev_include.XXXXXX")
  awk '
    { print }
    !added && $0 ~ /^[[:space:]]*#[[:space:]]*include[[:space:]]*<linux\/blkdev\.h>/ {
      print "#include \"blk.h\""
      added = 1
    }
    END { if (!added) exit 1 }
  ' "$TMP" > "$INCLUDE_TMP"
  mv -- "$INCLUDE_TMP" "$TMP"
  INCLUDE_TMP=
fi

chmod --reference="$BBG_C" "$TMP"
mv -- "$TMP" "$BBG_C"
echo "BBG blkdev helper adapted to $API_FORM-argument API"
