#!/bin/bash
# Boots the trivial guest. Env: QEMU_MACL=1 selects the engine, SMP (1), T timeout s (120). Extra args go to QEMU.
. "$(dirname "$0")/../../scripts/env.sh"
G=$MACL_WORK/guest
export QEMU_PAUTH_FAST=1
exec timeout ${T:-120} "$QEMU_BUILD/qemu-system-aarch64" -M virt -cpu max,pmu=off -smp ${SMP:-1} -m 1024 \
  -accel tcg,thread=multi -display none -serial stdio -monitor none -kernel "$G/vmlinuz" -initrd "$G/initrd.gz" \
  -append "console=ttyAMA0 quiet panic=-1" -no-reboot "$@" </dev/null
