#!/usr/bin/env bash
# Publish the execution-weighted MACL decline list from the running macOS VM's qemu.log, with each
# sample word disassembled, to ~/macos27/out/decline-macos.txt (or $1).
set -uo pipefail
LOG=${QEMU_LOG:-/vmfs/vms/mac/logs/qemu.log}
OUT=${1:-$HOME/macos27/out/decline-macos.txt}; mkdir -p "$(dirname "$OUT")"
QID=$(readlink "$HOME/.local/share/reims-ctl/qemu/current")
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
python3 - "$LOG" "$TMP/stats.txt" <<'PY'
import re,sys
import re
txt=open(sys.argv[1],errors='replace').read()
# from the last "MACL stats: tbs" onward, keep only stats lines (qemu.log interleaves device log lines)
i=txt.rfind('MACL stats: tbs macl=')
if i<0:
    print('no MACL stats block found',file=sys.stderr); sys.exit(1)
lines=[l for l in txt[i:].split('\n') if l.startswith('MACL stats:') or re.match(r'^  [0-9a-f]{3} [0-9a-f]{8} tbs=',l)]
open(sys.argv[2],'w').write('\n'.join(lines)+'\n')
PY
{
  echo "# MACL decline list from macOS 27.3 (26C62) on vmapple, QEMU_MACL=1 QEMU_PAUTH_FAST=1"
  echo "# QEMU build: $QID"
  echo "# captured: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# source: $LOG (latest complete 30 s stats block)"
  echo
  cat "$TMP/stats.txt"
  echo
  echo "# top declined sample words disassembled (bucket insn>>21, word, TBs, executed insns in those TBs)"
} > "$OUT"
grep -aE '^  [0-9a-f]{3} [0-9a-f]{8} tbs=' "$TMP/stats.txt" | head -40 | while read -r bucket word rest; do
  printf '%s' "$word" | xxd -r -p > "$TMP/w.bin" 2>/dev/null || python3 -c "import struct,sys;open('$TMP/w.bin','wb').write(struct.pack('<I',int('$word',16)))"
  dis=$(aarch64-linux-gnu-objdump -D -b binary -m aarch64 "$TMP/w.bin" 2>/dev/null | awk 'NR>7{print;exit}' | sed 's/^[ \t]*//')
  printf '  %s %s %s   ; %s\n' "$bucket" "$word" "$rest" "$dis" >> "$OUT"
done
echo "wrote $OUT"
