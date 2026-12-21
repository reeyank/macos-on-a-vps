#!/usr/bin/env bash
# Append sig=<first 32 bytes> to every entry of an HLE table, read from the guest's dyld shared cache
# with ipsw (blacktop/ipsw dyld disass). The engine checks the signature on every hit and, with
# QEMU_MACL_HLE_SLIDE=auto, learns the shared cache slide from the first block that matches one.
#   tools/hle-sig.sh TABLE DSC > TABLE.sig      (IPSW=path/to/ipsw)
set -euo pipefail
T=${1:?table}; DSC=${2:?dyld_shared_cache_arm64e}; IPSW=${IPSW:-$HOME/macos27/ipswtool/dl/ipsw}
while IFS= read -r l; do
  case "$l" in ''|'#'*) echo "$l"; continue ;; esac
  a=${l%% *}; rest=${l#* }; name=${rest%% *}; note=${rest#"$name"}
  sig=$("$IPSW" dyld disass "$DSC" --vaddr "0x$a" --count 8 --quiet 2>/dev/null | grep -E '^0x' | head -8 |
        awk '{printf "%s%s%s%s", $2, $3, $4, $5}')
  [ ${#sig} -eq 64 ] || { echo "no signature for $a $name" >&2; exit 1; }
  printf '%s %s sig=%s%s\n' "$a" "$name" "$sig" "$note"
done < "$T"
