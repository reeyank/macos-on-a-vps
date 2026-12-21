#!/bin/bash
# Code-buffer edge: run the system difftest with a 1 MB TB buffer so translations hit the region
# end often (an instruction that outgrows the per-instruction reserve writes into the guard page).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
Q=${QEMU_BUILD:-$HOME/macos27/eng/qemu/build}/qemu-system-aarch64
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
printf '#!/bin/bash\nexec %q -accel tcg,tb-size=1 "$@"\n' "$Q" > "$W/qsys"; chmod +x "$W/qsys"
fail=0
for g in 4k 16k; do
  MACL_QEMU_SYSTEM="$W/qsys" python3 "$HERE/macldt.py" run simd ldst mixed --system $g --smp 2 \
      --cases ${CASES:-1500} --len 48 --seed ${SEED:-41} --max-reduce 0 || fail=1
done
[ $fail = 0 ] && echo "SMALL-TB OK" || { echo "SMALL-TB FAILED"; exit 1; }
