#!/bin/bash
# HLE seam system-mode verification (hle track).
# Bare-metal EL1 harness on -M virt with MMU on and non-identity VA aliases; runs under TCG,
# MACL and MACL+HLE, compares output (normalizing only the faulting ELR, which is the routine
# entry under HLE by contract), and checks the HLE unwind ELR equals the listed entry pc.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${HLE_WORK:-$HOME/macos27/eng/hle}/sys
Q=${QEMU_BUILD:-$HOME/macos27/eng/qemu/build}/qemu-system-aarch64
mkdir -p "$W"
CC=(aarch64-linux-gnu-gcc -O2 -ffreestanding -nostdlib -mgeneral-regs-only -fno-stack-protector
    -fno-builtin -fno-tree-loop-distribute-patterns -static -Wl,--build-id=none
    -Wl,--no-warn-rwx-segments -T "$HERE/sys/link.ld" "$HERE/sys/start.S" "$HERE/sys/sys.c")
"${CC[@]}" -o "$W/sys.elf" || exit 1
[ -x "$Q" ] || { echo "FAIL: no qemu-system-aarch64 at $Q"; exit 1; }
aarch64-linux-gnu-nm -n -S "$W/sys.elf" > "$W/sys.nm" || exit 1
fail=0
NAMES="memcpy memset strlen memcmp strcmp"
: > "$W/hle.txt"
for n in $NAMES; do
  read -r a sz t sym < <(awk -v s="$n" '$4==s {print $1, $2, $3, $4; exit}' "$W/sys.nm")
  if [ -z "${sym:-}" ] || [ "$t" != T ]; then echo "FAIL leaf: no global symbol $n"; fail=1; continue; fi
  calls=$(aarch64-linux-gnu-objdump -d --start-address=$((16#$a)) --stop-address=$((16#$a + 16#$sz)) "$W/sys.elf" \
          | grep -cE $'\t(bl|blr)[[:space:]]')
  if [ "$calls" != 0 ]; then echo "FAIL leaf: $n has $calls calls"; fail=1; fi
  echo "0x$a $n" >> "$W/hle.txt"
  echo "  leaf $n @0x$a ($(printf '%d' 0x$sz) bytes, no calls)"
done
run() { # out env...
  local out=$1; shift
  timeout 20 env "$@" "$Q" -M virt,gic-version=3 -cpu max -smp 1 -m 256M \
      -display none -monitor none -serial stdio -no-reboot -kernel "$W/sys.elf" < /dev/null > "$out" 2> "$out.err"
  echo $?
}
cd "$W"
rc=$(run "$W/tcg.out" -u QEMU_MACL -u QEMU_MACL_HLE)
[ "$rc" = 0 ] || { echo "FAIL sys TCG rc=$rc"; cat "$W/tcg.out"; fail=1; }
grep -q "failures=0" "$W/tcg.out" || { echo "FAIL sys TCG self-check"; cat "$W/tcg.out"; fail=1; }
grep -q "!@sys-hle: checks-done failures=0" "$W/tcg.out" || { echo "FAIL sys TCG mmio marker"; cat "$W/tcg.out"; fail=1; }
grep -q "sys-hle: FAULT .*far=0x0000000080200000" "$W/tcg.out" || { echo "FAIL sys TCG fault"; cat "$W/tcg.out"; fail=1; }
! grep -q "NO-FAULT" "$W/tcg.out" || { echo "FAIL sys TCG unexpected no-fault"; fail=1; }

rc=$(run "$W/macl.out" QEMU_MACL=1 QEMU_PAUTH_FAST=1)
[ "$rc" = 0 ] || { echo "FAIL sys MACL rc=$rc"; cat "$W/macl.out"; fail=1; }
if diff -q "$W/tcg.out" "$W/macl.out" >/dev/null; then echo "  PASS MACL (no HLE) stdout identical"; else
  echo "  FAIL sys MACL stdout differs"; diff "$W/tcg.out" "$W/macl.out" | head; fail=1; fi

rc=$(run "$W/hle.out" QEMU_MACL=1 QEMU_PAUTH_FAST=1 QEMU_MACL_HLE="$W/hle.txt" QEMU_MACL_STATS=1)
[ "$rc" = 0 ] || { echo "FAIL sys MACL+HLE rc=$rc"; cat "$W/hle.out"; cat "$W/hle.out.err"; fail=1; }
grep -q "failures=0" "$W/hle.out" || { echo "FAIL sys HLE self-check"; cat "$W/hle.out"; fail=1; }
grep -q "!@sys-hle: checks-done failures=0" "$W/hle.out" || { echo "FAIL sys HLE mmio marker"; cat "$W/hle.out"; fail=1; }
! grep -q "NO-FAULT" "$W/hle.out" || { echo "FAIL sys HLE unexpected no-fault"; fail=1; }
grep -q "MACL HLE: 5 routine addresses" "$W/hle.out.err" || { echo "FAIL sys HLE table not loaded"; cat "$W/hle.out.err"; fail=1; }
norm() { sed -E 's/(elr=)0x[0-9a-f]+/\1X/' "$1"; }
if diff <(norm "$W/tcg.out") <(norm "$W/hle.out") >/dev/null; then
  echo "  PASS MACL+HLE stdout matches TCG (fault ELR normalized)"
else
  echo "  FAIL sys MACL+HLE stdout differs"; diff <(norm "$W/tcg.out") <(norm "$W/hle.out"); fail=1
fi
# slide test: table addresses shifted by -0x100000 with QEMU_MACL_HLE_SLIDE=100000
python3 - "$W/hle.txt" "$W/hle-slide.txt" <<'PY'
import sys
out = open(sys.argv[2], "w")
for l in open(sys.argv[1]):
    a, n = l.split()
    out.write("0x%x %s\n" % (int(a, 16) - 0x100000, n))
PY
rc=$(run "$W/slide.out" QEMU_MACL=1 QEMU_PAUTH_FAST=1 QEMU_MACL_HLE="$W/hle-slide.txt" QEMU_MACL_HLE_SLIDE=100000)
[ "$rc" = 0 ] || { echo "FAIL sys slide rc=$rc"; cat "$W/slide.out"; fail=1; }
grep -q "MACL HLE: 5 routine addresses.*slide 0x100000" "$W/slide.out.err" || { echo "FAIL sys slide not applied"; cat "$W/slide.out.err"; fail=1; }
if diff <(norm "$W/tcg.out") <(norm "$W/slide.out") >/dev/null; then
  echo "  PASS MACL+HLE slide 0x100000 output matches TCG"
else
  echo "  FAIL sys slide output differs"; diff <(norm "$W/tcg.out") <(norm "$W/slide.out"); fail=1
fi
memcpy_addr=$(awk '$4=="memcpy" {print $1; exit}' "$W/sys.nm")
want=$(printf 'elr=0x%016x' $((16#$memcpy_addr)))
if grep -q "$want" "$W/hle.out"; then
  echo "  PASS fault unwind: HLE ELR=$want = listed memcpy entry"
else
  echo "  FAIL fault unwind: expected $want in:"; grep FAULT "$W/hle.out"; fail=1
fi
echo "  HLE sys output:"; sed 's/^/    /' "$W/hle.out"
if [ $fail = 0 ]; then echo "HLE SYS OK"; else echo "HLE SYS FAILED"; exit 1; fi
