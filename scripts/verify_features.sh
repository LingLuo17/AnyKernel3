#!/usr/bin/env bash
# Check the config extracted from the Image that will be packaged, after Kconfig.
set -euo pipefail

config=$1
status=0
require() {
  if ! grep -Fxq "CONFIG_$1=${2:-y}" "$config"; then
    echo "::error::Image 缺少 CONFIG_$1=${2:-y}"
    status=1
  fi
}

if [[ ${ENABLE_DROIDSPACES:-false} == true ]]; then
  for key in PID_NS USER_NS DEVTMPFS BINFMT_MISC OVERLAY_FS MACVLAN; do
    require "$key"
  done
  if [[ ${DROIDSPACES_IPC:-false} == true ]]; then
    for key in SYSVIPC POSIX_MQUEUE IPC_NS; do require "$key"; done
  fi
  if [[ ${NTSYNC_ENABLED:-false} == true ]]; then require NTSYNC; fi
fi

if [[ ${ENABLE_BBG:-false} == true ]]; then
  require BBG
  if ! grep -Eq '^CONFIG_LSM="([^,"]+,)*baseband_guard(,[^,"]+)*"$' "$config"; then
    echo "::error::Image 的 CONFIG_LSM 未包含 baseband_guard"
    status=1
  fi
fi

if [[ ${ENABLE_NETWORK:-false} == true ]]; then
  for key in IP_SET NET_SCH_FQ NET_SCH_FQ_CODEL NET_SCH_CAKE WIREGUARD CIFS TCP_CONG_BBR; do
    require "$key"
  done
  require IP_SET_MAX 65534
  require DEFAULT_TCP_CONG "\"${EXPECTED_TCP_CONG:?}\""
  if [[ $EXPECTED_TCP_CONG == bbr3 ]]; then require TCP_CONG_BBR3; fi
fi

exit "$status"
