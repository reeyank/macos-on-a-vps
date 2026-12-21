#!/bin/bash
# Builds the trivial arm64 Linux guest (Alpine virt kernel + our static /init) into $MACL_WORK/guest.
set -euo pipefail
. "$(dirname "$0")/../../scripts/env.sh"
G=$MACL_WORK/guest; mkdir -p "$G/root"
[ -s "$G/vmlinuz" ] || curl -sL -m 300 -o "$G/vmlinuz" https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/netboot/vmlinuz-virt
aarch64-linux-gnu-gcc -O2 -static -o "$G/root/init" "$(dirname "$0")/init.c"
(cd "$G/root" && find . | cpio -o -H newc 2>/dev/null | gzip > ../initrd.gz)
mkdir -p "$MACL_WORK/t"
aarch64-linux-gnu-gcc -O2 -static -o "$MACL_WORK/t/t1" "$(dirname "$0")/../user/t1.c"
