#!/usr/bin/env bash
# Put the speed-wall track's tools/qemu-wrap.sh in front of a reims-ctl QEMU build's qemu-system-aarch64 (the real binary
# becomes qemu-system-aarch64.real). With no QW_* env the wrapper execs the real binary unchanged.
#   tools/install-wrap.sh [BUILD_ID]   (default: qemu/current)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
D=$HOME/.local/share/reims-ctl/qemu/${1:-current}/bin
[ -f "$D/qemu-system-aarch64.real" ] || mv "$D/qemu-system-aarch64" "$D/qemu-system-aarch64.real"
cp "$HERE/qemu-wrap.sh" "$D/qemu-system-aarch64"; chmod +x "$D/qemu-system-aarch64"
echo "wrapped: $D/qemu-system-aarch64 -> .real"
