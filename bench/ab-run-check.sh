#!/usr/bin/env bash
# One headless CPU-path run of the macOS 27 VM on a given QEMU, no graphics device (no lavapipe noise):
# boot -> time to sshd answering sw_vers -> settle -> fixed guest workloads -> x-query-jit -> poweroff.
# usage: ab-run.sh NAME QEMU_BIN [ENV=VAL ...]       (env VM_DIR, CONFIG_CPIO, SETTLE, EXTRA)
set -u
NAME=$1; QEMU=$2; shift 2
VM=${VM_DIR:-/vmfs/vms/mac}
CFG=${CONFIG_CPIO:-$(ls ~/.local/share/reims-ctl/prebuilt/Config-*.cpio | head -1)}
OUT=$HOME/macos27/ab/$NAME; mkdir -p "$OUT"
HERE=$(cd "$(dirname "$0")" && pwd)
SSH="ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 mac@127.0.0.1"
env "$@" "$QEMU" -accel tcg,thread=multi,tb-size=${TBSIZE:-1024} -machine vmapple,uuid=0x4979f420d1ea3b99,memory-backend=ram \
  -m 8192M -object memory-backend-memfd,id=ram,size=8192M,share=on -smp 4 \
  -bios ~/.local/share/reims-ctl/ambrosia/ambrosia-0.1.3.bin \
  -drive file=$VM/aux.img.trimmed,if=pflash,format=raw -drive file=$VM/disk.img,if=pflash,format=raw \
  -drive file=$VM/aux.img.trimmed,if=none,id=aux,format=raw -drive file=$VM/disk.img,if=none,id=root,format=raw \
  -device vmapple-virtio-blk-pci,variant=aux,drive=aux -device vmapple-virtio-blk-pci,variant=root,drive=root \
  -netdev user,id=net0,ipv6=off,hostfwd=tcp:127.0.0.1:10022-:22 -device virtio-net-pci,netdev=net0,id=net0,mac=52:54:00:09:70:05,romfile= \
  -device loader,file=$CFG,addr=0x120000000,force-raw=on -display none -serial file:$OUT/serial.log \
  -qmp unix:$OUT/qmp.sock,server=on,wait=off -no-reboot -cpu max,pmu=off ${EXTRA:-} > $OUT/qemu.log 2>&1 &
QPID=$!; T0=$(date +%s)
echo "$NAME pid $QPID env $*" | tee $OUT/info
until $SSH sw_vers 2>/dev/null | grep -q ProductVersion; do
  sleep 10; kill -0 $QPID 2>/dev/null || { echo "qemu died"; exit 1; }
  [ $(( $(date +%s) - T0 )) -gt ${MAXBOOT:-2400} ] && { echo "boot timeout"; kill $QPID; exit 1; }
done
T1=$(date +%s); echo "ssh_s $((T1 - T0))" | tee -a $OUT/info
sleep ${SETTLE:-120}
$SSH 'uptime; ps -Ao pid,pcpu,time,comm -r | head -25' > $OUT/ps-before.txt 2>&1
python3 -I $HERE/../scripts/tools/jitstat.py $OUT/qmp.sock 0.1 > $OUT/jit-before.txt 2>&1
$SSH 'sh -s' < $HERE/guest-bench.sh | tee $OUT/bench.txt
python3 -I $HERE/../scripts/tools/jitstat.py $OUT/qmp.sock 0.1 > $OUT/jit-after.txt 2>&1
$SSH 'ps -Ao pid,pcpu,time,comm -r | head -40' > $OUT/ps-after.txt 2>&1
$SSH 'sh -s' < $HERE/guest-hlecheck.sh > $OUT/checks.txt 2>&1 || true
${HOLD:+sleep $HOLD}
# the guest's sudo hangs under the speed-wall track's freezer (a root process waits on a frozen daemon), so no clean
# shutdown: the disk is a throwaway reflink copy, kill QEMU (bench track)
kill $QPID 2>/dev/null; for i in $(seq 1 30); do kill -0 $QPID 2>/dev/null || break; sleep 1; done; kill -9 $QPID 2>/dev/null; wait $QPID 2>/dev/null
echo done
