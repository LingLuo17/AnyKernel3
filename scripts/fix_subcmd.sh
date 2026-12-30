#!/usr/bin/env bash
# Run in common/. Old resolve_btfids recipes lose the kernel's host flags
# when building libsubcmd, mixing glibc 2.38+ headers with an older sysroot.
set -euo pipefail

makefile=tools/bpf/resolve_btfids/Makefile
[[ -f $makefile ]] || exit 0
# Newer trees pass EXTRA_CFLAGS directly or through HOST_OVERRIDES.
grep -Fq '$(MAKE) -C $(SUBCMD_SRC) OUTPUT=$(abspath $(dir $@))/ $(abspath $@)' "$makefile" || exit 0
libc=$(getconf GNU_LIBC_VERSION 2>/dev/null) || exit 0
[[ $libc =~ ^glibc\ ([0-9]+)\.([0-9]+) ]] || exit 0
(( BASH_REMATCH[1] > 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] >= 38) )) || exit 0

flags='$(CFLAGS)'
# EXTRA_CFLAGS comes after libsubcmd's own -std=gnu99. Keep that dialect
# for older parse-options.c when the host flags specify -std=gnu89.
if grep -Fq 'for (int i = 0; subcommands[i]; i++)' tools/lib/subcmd/parse-options.c; then
  flags+=' -std=gnu99'
fi
sed -i 's/$(SUBCMD_SRC) OUTPUT=$(abspath/$(SUBCMD_SRC) EXTRA_CFLAGS="'"$flags"'" OUTPUT=$(abspath/' "$makefile"
