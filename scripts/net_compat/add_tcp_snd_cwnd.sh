#!/usr/bin/env bash
set -euo pipefail

HEADER="include/net/tcp.h"
if [ ! -f "$HEADER" ]; then
  echo "$HEADER not found" >&2
  exit 1
fi

HAS_GET=0
HAS_SET=0
if grep -Eq '^[[:space:]]*((static|extern)[[:space:]]+)*(inline[[:space:]]+)?u32[[:space:]]+tcp_snd_cwnd[[:space:]]*\(' "$HEADER"; then
  HAS_GET=1
fi
if grep -Eq '^[[:space:]]*((static|extern)[[:space:]]+)*(inline[[:space:]]+)?void[[:space:]]+tcp_snd_cwnd_set[[:space:]]*\(' "$HEADER"; then
  HAS_SET=1
fi

if [ "$HAS_GET" -eq 1 ] && [ "$HAS_SET" -eq 1 ]; then
  echo "tcp_snd_cwnd helpers already present"
  exit 0
fi
if [ "$HAS_GET" -eq 1 ] || [ "$HAS_SET" -eq 1 ]; then
  echo "incomplete tcp_snd_cwnd API in $HEADER" >&2
  exit 1
fi
if ! grep -Eq '^[[:space:]]*static[[:space:]]+inline[[:space:]]+bool[[:space:]]+tcp_in_slow_start[[:space:]]*\(' "$HEADER"; then
  echo "anchor tcp_in_slow_start() not found in $HEADER" >&2
  exit 1
fi

TMP=$(mktemp "$(dirname -- "$HEADER")/.tcp_snd_cwnd.XXXXXX")
HELPERS=$(mktemp)
cleanup() {
  rm -f -- "$TMP" "$HELPERS"
}
trap cleanup EXIT

cat > "$HELPERS" <<'EOF'
static inline u32 tcp_snd_cwnd(const struct tcp_sock *tp)
{
    return tp->snd_cwnd;
}

static inline void tcp_snd_cwnd_set(struct tcp_sock *tp, u32 val)
{
    WARN_ON_ONCE((int)val <= 0);
    tp->snd_cwnd = val;
}

EOF
if grep -q $'\r' "$HEADER"; then
  sed -i 's/$/\r/' "$HELPERS"
fi

awk -v helper="$HELPERS" '
  !inserted && $0 ~ /^[[:space:]]*static[[:space:]]+inline[[:space:]]+bool[[:space:]]+tcp_in_slow_start[[:space:]]*\(/ {
    while ((getline line < helper) > 0) print line
    close(helper)
    inserted = 1
  }
  { print }
  END { if (!inserted) exit 1 }
' "$HEADER" > "$TMP"
chmod --reference="$HEADER" "$TMP"
mv -- "$TMP" "$HEADER"
echo "added tcp_snd_cwnd helpers"
