#!/usr/bin/env bash
# Boot the bench golden disk directly under reims-ctl start (no DMTCP, no overlay) on whatever QEMU
# qemu/current points at, with the env in QEMU_FLAGS (tools/qemu-flags.sh) plus caller env (QEMU_MACL,
# QEMU_MACL_STATS, ...). Waits for SSH sw_vers and Dock+Finder, takes a screenshot, leaves the VM running.
#   bench/vmboot.sh NAME [--gold IMG] [--aux IMG] [--hold SECS] [--no-graphics]
# Prints: ssh_s, dock_s (after start), and the host CPU seconds of the QEMU process threads.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); TOP=$(cd "$HERE/../scripts" && pwd)
NAME=${1:?name}; shift || true
WORK=${WORK:-$HOME/macos27}; VM=${VM:-mac}; VMDIR=/vmfs/vms/$VM; QMP=$VMDIR/qmp.sock
GOLD=/vmfs/gold/desk.img; AUXGOLD=/vmfs/gold/aux.img; HOLD=0; HEADLESS_GFX=0
while [ $# -gt 0 ]; do case "$1" in
  --gold) GOLD=$2; shift 2 ;; --aux) AUXGOLD=$2; shift 2 ;; --hold) HOLD=$2; shift 2 ;;
  --no-graphics) HEADLESS_GFX=1; shift ;; *) echo "unknown $1"; exit 2 ;; esac; done
OUT=${OUT:-$WORK/out}/$NAME; mkdir -p "$OUT"
. "$TOP/tools/qemu-flags.sh"; export REIMS_ALLOW_OLD_KERNEL=1
GUEST_USER=${GUEST_USER:-mac}
SSH=(ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20)
log(){ printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$OUT/times.txt"; }
vmpid(){ pgrep -f "^[^ ]*/qemu-system-aarch64 -name $VM " || true; }
qmp(){ python3 -I "$TOP/tools/qmp.py" "$QMP" "$1"; }
qid=$(readlink "$HOME/.local/share/reims-ctl/qemu/current")
log "start NAME=$NAME qemu=$qid QEMU_MACL=${QEMU_MACL:-} QEMU_MACL_STATS=${QEMU_MACL_STATS:-} QEMU_MACL_DEBUG=${QEMU_MACL_DEBUG:-}"
[ -z "$(vmpid)" ] || { echo "VM already running"; exit 1; }
"$TOP/macos27-vps.sh" kill >/dev/null 2>&1 || true; reims-ctl stop "$VM" --timeout 60 >/dev/null 2>&1 || true
for _ in $(seq 1 30); do [ -z "$(vmpid)" ] && break; sleep 2; done
cp --reflink=always "$GOLD" "$VMDIR/disk.img"; cp --reflink=always "$AUXGOLD" "$VMDIR/aux.img"; rm -f "$VMDIR/disk.qcow2" "$VMDIR/base.id"
mkdir -p "$VMDIR/logs"; : > "$VMDIR/logs/qemu.log" 2>/dev/null || true
setsid env REIMS_ALLOW_OLD_KERNEL=1 reims-ctl start "$VM" --headless "${QEMU_FLAGS[@]}" ${HEADLESS_GFX:+} > "$OUT/start.log" 2>&1 < /dev/null &
t0=$(date +%s); echo "$t0" > "$OUT/start.epoch"
for _ in $(seq 1 300); do qmp '{"execute":"query-status"}' >/dev/null 2>&1 && break; sleep 0.5; done
qmp '{"execute":"human-monitor-command","arguments":{"command-line":"hostfwd_add net0 tcp:127.0.0.1:10022-:22"}}' >/dev/null || true
until timeout 30 "${SSH[@]}" "$GUEST_USER@127.0.0.1" sw_vers 2>/dev/null | grep -q ProductVersion; do
  [ $(( $(date +%s) - t0 )) -lt "${BOOT_TIMEOUT:-3600}" ] || { log "no ssh"; exit 1; }; sleep 5; done
log "ssh_s $(( $(date +%s) - t0 ))"
until timeout 30 "${SSH[@]}" "$GUEST_USER@127.0.0.1" 'pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null' 2>/dev/null; do
  [ $(( $(date +%s) - t0 )) -lt "${DOCK_TIMEOUT:-2400}" ] || { log "no Dock+Finder"; exit 1; }; sleep 10; done
log "dock_s $(( $(date +%s) - t0 ))"
sleep 5
python3 -I "$TOP/tools/qmp.py" "$QMP" "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$OUT/screen.png\",\"format\":\"png\",\"device\":\"gfx\",\"head\":0}}" >/dev/null 2>&1 || true
[ -s "$OUT/screen.png" ] && log "screen.png $(stat -c %s "$OUT/screen.png") bytes"
[ "$HOLD" = 0 ] || { log "holding $HOLD s"; sleep "$HOLD"; }
log "running pid $(vmpid)"
