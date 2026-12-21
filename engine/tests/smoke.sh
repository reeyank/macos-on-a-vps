#!/bin/bash
# The shared verify gate. Every seam must keep this green before submitting.
#  1. user mode: TCG and MACL (normal and precise-flags) print identical results
#  2. system mode: arm64 Linux boots on virt under MACL with 1 and 4 vCPUs, workload results match TCG
#  3. prints tier coverage (share of executed guest instructions on the MACL tier)
set -uo pipefail
. "$(dirname "$0")/../scripts/env.sh"
Q=$QEMU_BUILD/qemu-aarch64; T1=$MACL_WORK/t/t1; fail=0
ref=$($Q $T1 30)
for mode in "QEMU_MACL=1" "QEMU_MACL=1 QEMU_MACL_PRECISE_FLAGS=1"; do
  out=$(env $mode $Q $T1 30)
  [ "$out" = "$ref" ] && echo "PASS user [$mode]" || { echo "FAIL user [$mode]"; fail=1; }
done
want=$("$(dirname "$0")/guest/run.sh" 2>/dev/null | grep -a 'MACL-GUEST fib')
[ -n "$want" ] || { echo "FAIL tcg baseline boot"; fail=1; }
for smp in 1 4; do
  got=$(SMP=$smp QEMU_MACL=1 "$(dirname "$0")/guest/run.sh" 2>/dev/null | grep -a 'MACL-GUEST')
  if echo "$got" | grep -qaF "$want" && echo "$got" | grep -qa 'syscalls ok'; then echo "PASS linux boot smp=$smp"; else echo "FAIL linux boot smp=$smp"; fail=1; fi
done
QEMU_MACL=1 QEMU_MACL_STATS=1 "$(dirname "$0")/guest/run.sh" 2>&1 | grep -a 'coverage' | sed 's/^/system: /'
QEMU_MACL=1 QEMU_MACL_STATS=1 $Q $T1 30 2>&1 | grep -a 'coverage' | sed 's/^/user:   /'
# Differential gate. KNOWN_BAD lists classes with an open, reported mismatch: they run and print, but
# do not fail the gate until the owning seam fixes them. Keep this list empty whenever possible.
KNOWN_BAD=""
DT="$(dirname "$0")/macl/run-all.sh"
if [ -x "$DT" ]; then
  gate=$(ls "$(dirname "$0")/macl/templates" | sed 's/\.tmpl$//' | grep -v -x -F -e "${KNOWN_BAD:-none}" | tr '\n' ' ')
  out=$("$DT" $gate 2>&1); rc=$?
  echo "$out" | grep -a -E 'cases,' || true
  [ $rc = 0 ] || { echo "$out" | tail -40; fail=1; }
  for k in $KNOWN_BAD; do "$DT" $k 2>/dev/null | grep -a -E 'cases,' | sed 's/^/known-bad: /' || true; done
fi
[ $fail = 0 ] && echo "SMOKE OK" || { echo "SMOKE FAILED"; exit 1; }
