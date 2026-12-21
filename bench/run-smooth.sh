#!/usr/bin/env bash
# Smoothness bench (speed-wall tools/bench.py, unmodified logic): boot-to-desktop, Calculator cold launch, ui-fps
# on the bench golden disk. ENGINE=1 adds QEMU_MACL=1 (+ QEMU_MACL_STATS) to the start env; the QEMU build is
# whatever ~/.local/share/reims-ctl/qemu/current points at (engine/build-engine-qemu.sh use <id>).
#   bench/run-smooth.sh NAME [--runs 3] [--ui-runs 1] [--max 1500]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME=${1:?name}; shift
ENVS=(--env REIMS_ALLOW_OLD_KERNEL=1 --env QEMU_PAUTH_FAST=1 --env QEMU_WFE_EXCL_NS=50000 --env QEMU_FAST_RET=1 --env QEMU_FAST_IND=1)
if [ "${ENGINE:-0}" = 1 ]; then ENVS+=(--env QEMU_MACL=1 --env "QEMU_MACL_STATS=${QEMU_MACL_STATS:-30}"); fi
echo "qemu build: $(readlink "$HOME/.local/share/reims-ctl/qemu/current")  ENGINE=${ENGINE:-0}"
exec python3 -u "$HERE/bench.py" "$NAME" --gold /vmfs/gold/desk.img --aux /vmfs/gold/aux.img \
  --extra "-cpu max,pmu=off" "${ENVS[@]}" "$@"
