#!/bin/bash
# Differential test gate: random instruction sequences per class, run under qemu-aarch64 as TCG,
# QEMU_MACL=1 and QEMU_MACL=1 QEMU_MACL_PRECISE_FLAGS=1, compared field by field.
# usage: run-all.sh [--long] [--no-system] [--seed N] [--cases N] [class...]   (default: every class in templates/)
# User mode (qemu-aarch64) first, then the bare-metal system runner (qemu-system-aarch64 -M virt) with 4K and 16K granules.
# Prints "class: N cases, M mismatches" per class, reduces up to 3 failures per class to one
# instruction + input (reproducers in $MACL_WORK/difftest/out), exits non-zero on any mismatch.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
for e in "$HERE/../../scripts/env.sh"; do
  [ -f "$e" ] && { . "$e"; break; }
done
export MACL_WORK
cases=1000; len=24; seed=${MACL_DT_SEED:-1}; classes=(); syscases=300; system=1
while [ $# -gt 0 ]; do
  case $1 in
    --long) cases=20000; len=64; syscases=3000; shift ;;
    --no-system) system=0; shift ;;
    --seed) seed=$2; shift 2 ;;
    --cases) cases=$2; shift 2 ;;
    --len) len=$2; shift 2 ;;
    *) classes+=("$1"); shift ;;
  esac
done
if [ ${#classes[@]} = 0 ]; then
  for f in "$HERE"/templates/*.tmpl; do classes+=("$(basename "$f" .tmpl)"); done
  classes+=(mixed)      # pseudo-class: every template of every class (no templates/mixed.tmpl)
fi
fail=0
echo "macl difftest: qemu $(git -C "${QEMU_SRC:-$MACL_WORK/qemu}" rev-parse --short HEAD 2>/dev/null || echo '?'), seed $seed, $cases cases, len $len, $(hostname)"
for c in "${classes[@]}"; do
  python3 "$HERE/macldt.py" run "$c" --cases "$cases" --len "$len" --seed "$seed" || fail=1
done
if [ $system = 1 ]; then
  for smp in 1 2; do
    for g in 4k 16k; do
      for c in "${classes[@]}"; do
        sc=$syscases; [ "$c" = mixed ] && sc=$((syscases * 5 / 3))    # 500 at the default 300
        idle=0; case $c in sys-el0|mixed) idle=300 ;; esac              # self-checking timer idle phase
        stress=; [ "$c" = mixed ] && [ $smp -ge 2 ] && stress=--stress  # other vCPU: self-checking TLB remap/TLBI stress
        python3 "$HERE/macldt.py" run "$c" --system $g --smp $smp --cases "$sc" --len "$len" --seed "$seed" --idle $idle $stress --max-reduce 1 || fail=1
      done
    done
  done
fi
exit $fail
