#!/bin/bash
# HLE seam user-mode verification (hle track).
# Builds hletest, runs it under qemu-aarch64 TCG, MACL and MACL+HLE for each CPU model,
# verifies the resolved routine entries are plain leaf symbols (nm/objdump), checks stdout
# byte-for-byte, and reports wall/hot-loop timings.
# usage: run-user.sh [cpu ...]   (default: "max cortex-a72")
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${HLE_WORK:-$HOME/macos27/eng/hle}/user
Q=${QEMU_BUILD:-$HOME/macos27/eng/qemu/build}/qemu-aarch64
CPUS=("$@"); [ ${#CPUS[@]} = 0 ] && CPUS=(max cortex-a72)
mkdir -p "$W"
aarch64-linux-gnu-gcc -O2 -static -fno-builtin -o "$W/hletest" "$HERE/hletest.c" || exit 1
[ -x "$Q" ] || { echo "FAIL: no qemu-aarch64 at $Q"; exit 1; }
aarch64-linux-gnu-nm -n -S "$W/hletest" > "$W/hletest.nm" || exit 1
fail=0

# Verify every resolved target is a plain leaf function symbol (type T/t, no bl/blr in its range).
check_leaf() {
  local name=$1 addr=$2 hex=${2#0x}
  hex=$(printf '%016x' "0x$hex")
  read -r symaddr symsize symtype symname < <(awk -v a="$hex" -v n="$name" '
      $1==a && $4==n && ($3=="T" || $3=="t") {print; found=1; exit}
      $1==a && ($3=="T" || $3=="t") && !t {t=$0}
      $1==a && !any {any=$0}
      END { if (!found) { if (t) print t; else if (any) print any } }' "$W/hletest.nm")
  if [ -z "${symtype:-}" ] || { [ "$symtype" != T ] && [ "$symtype" != t ]; }; then
    echo "FAIL leaf: $name @$addr has no T/t symbol in nm"; fail=1; return
  fi
  local start=$((16#$symaddr)) size=$((16#$symsize))
  [ "$size" -gt 0 ] || { echo "FAIL leaf: $name symbol $symname has zero size"; fail=1; return; }
  local calls
  calls=$(aarch64-linux-gnu-objdump -d --start-address=$start --stop-address=$((start + size)) "$W/hletest" \
          | grep -cE $'\t(bl|blr)[[:space:]]')
  if [ "$calls" != 0 ]; then
    echo "FAIL leaf: $name -> $symname @$addr has $calls call(s)"; fail=1; return
  fi
  echo "  leaf $name -> $symname @$addr (0x$symsize bytes, no calls)"
}

for cpu in "${CPUS[@]}"; do
  tag=$cpu
  echo "=== HLE user test: -cpu $cpu ==="
  env -u QEMU_MACL -u QEMU_MACL_HLE -u QEMU_MACL_STATS "$Q" -cpu "$cpu" "$W/hletest" \
      > "$W/tcg-$tag.out" 2> "$W/tcg-$tag.err" || { echo "FAIL $tag: TCG baseline rc"; fail=1; }
  grep -q "HLE-SELFTEST PASS" "$W/tcg-$tag.err" || { echo "FAIL $tag: TCG selftest"; cat "$W/tcg-$tag.out"; fail=1; }
  grep "TARGET " "$W/tcg-$tag.err" | awk '{print $3, $2}' > "$W/hle-$tag.txt"
  echo "  resolved entries:"
  while read -r addr name; do
    check_leaf "$name" "$addr"
  done < "$W/hle-$tag.txt"
  # an unknown routine name must be skipped and logged once
  echo "0xdeadbeef nosuchroutine" >> "$W/hle-$tag.txt"

  QEMU_MACL=1 QEMU_PAUTH_FAST=1 "$Q" -cpu "$cpu" "$W/hletest" \
      > "$W/macl-$tag.out" 2> "$W/macl-$tag.err" || { echo "FAIL $tag: MACL rc"; fail=1; }
  if diff -q "$W/tcg-$tag.out" "$W/macl-$tag.out" >/dev/null; then
    echo "  PASS MACL (no HLE) stdout identical"
  else
    echo "  FAIL MACL (no HLE) stdout differs"; diff "$W/tcg-$tag.out" "$W/macl-$tag.out" | head; fail=1
  fi

  /usr/bin/time -f "%e" -o "$W/time-hle-$tag" \
    env QEMU_MACL=1 QEMU_PAUTH_FAST=1 QEMU_MACL_HLE="$W/hle-$tag.txt" QEMU_MACL_STATS=1 \
    "$Q" -cpu "$cpu" "$W/hletest" > "$W/hle-$tag.out" 2> "$W/hle-$tag.err"
  rc=$?
  [ $rc = 0 ] || { echo "FAIL $tag: MACL+HLE rc=$rc"; fail=1; }
  if diff -q "$W/tcg-$tag.out" "$W/hle-$tag.out" >/dev/null; then
    echo "  PASS MACL+HLE stdout identical to TCG"
  else
    echo "  FAIL MACL+HLE stdout differs"; diff "$W/tcg-$tag.out" "$W/hle-$tag.out" | head; fail=1
  fi
  grep -q "HLE-SELFTEST PASS" "$W/hle-$tag.err" || { echo "FAIL $tag: HLE selftest"; fail=1; }
  grep -q "MACL HLE: 14 routine addresses" "$W/hle-$tag.err" || { echo "FAIL $tag: HLE table not loaded"; fail=1; }
  grep -q "MACL HLE: no implementation for 'nosuchroutine'" "$W/hle-$tag.err" || { echo "FAIL $tag: unknown name not logged"; fail=1; }

  # timings: longest hot loop (strlen 4095 x 100000) and total wall time
  tcg_s=$(awk '/TIME strlen/{print $4}' "$W/tcg-$tag.err")
  hle_s=$(awk '/TIME strlen/{print $4}' "$W/hle-$tag.err")
  tcg_m=$(awk '/TIME memcpy/{print $4}' "$W/tcg-$tag.err")
  hle_m=$(awk '/TIME memcpy/{print $4}' "$W/hle-$tag.err")
  tcg_ms=$(awk '/TIME memset/{print $4}' "$W/tcg-$tag.err")
  hle_ms=$(awk '/TIME memset/{print $4}' "$W/hle-$tag.err")
  cov=$(grep -a "guest insns" "$W/hle-$tag.err" | sed 's/.*\(coverage=[0-9.]*%\).*/\1/')
  echo "  stage          TCG          MACL+HLE"
  echo "  strlen4095  ${tcg_s}s   ${hle_s}s"
  echo "  memcpy256k  ${tcg_m}s   ${hle_m}s"
  echo "  memset256k  ${tcg_ms}s   ${hle_ms}s"
  echo "  wall        MACL+HLE $(cat "$W/time-hle-$tag")s, $cov"
  echo "  log         $(grep -a 'MACL HLE:' "$W/hle-$tag.err" | tr '\n' '; ')"
done
if [ $fail = 0 ]; then echo "HLE USER OK"; else echo "HLE USER FAILED"; exit 1; fi
