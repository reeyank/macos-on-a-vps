#!/usr/bin/env bash
# Headless SSH workload baseline (root-cause bench/ab-run.sh + guest-bench.sh): boot with no graphics device,
# time sshd answering sw_vers, then run the stock-binary guest workloads (exec20, plutil10, find, awk, md5_64m,
# osascript, sysctl).  ENGINE=1 adds the engine env to QEMU. The QEMU build is qemu/current.
#   bench/run-headless.sh NAME [ENV=VAL ...]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME=${1:?name}; shift
VM=/vmfs/vms/mac; GOLD=/vmfs/gold/desk.img; AUX=/vmfs/gold/aux.img
[ -z "$(pgrep -f '^[^ ]*/qemu-system-aarch64 -name mac ' || true)" ] || { echo "VM running"; exit 1; }
cp --reflink=always "$GOLD" "$VM/disk.img"; cp --reflink=always "$AUX" "$VM/aux.img"
# reims-ctl's QEMU attaches aux.img.trimmed = aux.img minus Virtualization.framework's 16 KiB header
# (reims-ctl runtime.rs trim_aux); the untrimmed image there fails Ambrosia with "no valid NURAM bank"
[ -f /vmfs/gold/aux-trim.img ] || tail -c +16385 "$AUX" > /vmfs/gold/aux-trim.img
cp --reflink=always /vmfs/gold/aux-trim.img "$VM/aux.img.trimmed"
ENVS=(QEMU_PAUTH_FAST=1 QEMU_WFE_EXCL_NS=50000 QEMU_FAST_RET=1 QEMU_FAST_IND=1)
if [ "${ENGINE:-0}" = 1 ]; then ENVS+=(QEMU_MACL=1 "QEMU_MACL_STATS=${QEMU_MACL_STATS:-30}"); fi
exec "$HERE/ab-run-check.sh" "$NAME" "${QEMU_BIN:-$HOME/.local/share/reims-ctl/qemu/current/bin/qemu-system-aarch64}" "${ENVS[@]}" "$@"
