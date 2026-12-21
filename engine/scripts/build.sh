#!/bin/bash
set -o pipefail
. "$(dirname "$0")/env.sh"
cd "$QEMU_BUILD" || exit 1
ninja qemu-system-aarch64 qemu-aarch64 2>&1 | grep -E 'error|FAILED|warning: .*macl|Linking target' -A4 | tail -40
exit ${PIPESTATUS[0]}
