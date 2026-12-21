#!/bin/bash
# Installed in place of reims-ctl's qemu-system-aarch64. Knobs (all optional, from reims-ctl start --env):
#   QW_CPU="max,pmu=off"  extra -cpu       QW_ARGS="..." extra QEMU args
#   QW_BIOS=/path/fw.bin  replace reims-ctl's -bios (e.g. the SIP-off Ambrosia build)
#   QW_CONFIG=/path.cpio  replace the Ambrosia config cpio in -device loader,file=... (e.g. the SIP-off kernel patch)
#   QW_TB=2048            TCG code buffer size in MiB (appended to -accel tcg,...)
#   QW_TASKSET="0-2"      pin QEMU         QW_NICE=n     nice level
REAL="$(dirname "$0")/qemu-system-aarch64.real"
in=("$@"); out=()
for ((i = 0; i < ${#in[@]}; i++)); do
  if [ -n "$QW_BIOS" ] && [ "${in[i]}" = "-bios" ]; then out+=(-bios "$QW_BIOS"); i=$((i + 1)); elif [ -n "$QW_TB" ] && [ "${in[i]}" = "-accel" ] && [[ "${in[i+1]}" == tcg* ]]; then out+=(-accel "${in[i+1]},tb-size=$QW_TB"); i=$((i + 1)); elif [ -n "$QW_CONFIG" ] && [[ "${in[i]}" == loader,file=*Config-*.cpio,* ]]; then out+=("loader,file=$QW_CONFIG,${in[i]#*.cpio,}"); else out+=("${in[i]}"); fi
done
[ -n "$QW_CPU" ] && out+=(-cpu "$QW_CPU")
[ -n "$QW_ARGS" ] && out+=($QW_ARGS)
pre=()
[ -n "$QW_TASKSET" ] && pre+=(taskset -c "$QW_TASKSET")
[ -n "$QW_NICE" ] && pre+=(nice -n "$QW_NICE")
# keep argv[0] = .../qemu-system-aarch64 so pgrep patterns ("qemu-system-aarch64 -name mac") still match
if [ ${#pre[@]} -eq 0 ]; then exec -a "$0" "$REAL" "${out[@]}"; fi
exec "${pre[@]}" "$REAL" "${out[@]}"
