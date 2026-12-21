#!/usr/bin/env bash
# "Boot" macOS 27 from a saved desktop instead of power-on: the MacBook-from-sleep path.
#
#   snap/resume.sh make [NAME]   golden desktop disk -> boot under DMTCP on the engine -> desktop settled
#                                -> save NAME (default "desk") and kill. Once per golden disk/QEMU build.
#   snap/resume.sh up [NAME]     bring NAME back in a fresh QEMU process (lazy RAM: DMTCP 0002), print
#                                timings; with no such save, cold-boot the golden disk (the fallback,
#                                unchanged: bench/vmboot.sh)
#   snap/resume.sh cost [NAME]   disk use of a save
#   snap/resume.sh probe [OUT]   try QEMU's own migrate/savevm on the running VM and log why it fails
#                                (make runs it before the save with PROBE=1)
#
# Env: GOLD (/vmfs/gold/desk.img), AUXGOLD (/vmfs/gold/aux.img), SETTLE_MAX (900: s to wait for the guest
# to quiet down before the save), SETTLE_CORES (0.8: vCPU cores counted as quiet), ENGINE (1: QEMU_MACL=1),
# SECONDS_CLOCK (1: menu bar clock with seconds, so a new frame is visible at once after a restore).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); TOP=$(cd "$HERE/.." && pwd)
WORK=${WORK:-$HOME/macos27}; VM=${VM:-mac}; VMDIR=/vmfs/vms/$VM; QMP=$VMDIR/qmp.sock; SNAPS=${SNAPS:-/vmfs/snaps}
GOLD=${GOLD:-/vmfs/gold/desk.img}; AUXGOLD=${AUXGOLD:-/vmfs/gold/aux.img}
export DMTCP=${DMTCP:-$WORK/dmtcp-inst/bin}
if [ "${ENGINE:-1}" = 1 ]; then export QEMU_MACL=1; fi
export QEMU_PAUTH_FAST=1
SSH=(ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR)
log(){ printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
gsh(){ timeout "${GSH_TIMEOUT:-60}" "${SSH[@]}" mac@127.0.0.1 "$@"; }
qmp(){ python3 -I "$TOP/tools/qmp.py" "$QMP" "$1"; }
snap(){ "$HERE/vmsnap.sh" "$@"; }
fs_up(){  # /vmfs is a loop mount of $WORK/vmfs.img: a box sleep drops the mount, not the files
  if ! mountpoint -q /vmfs; then sudo mkdir -p /vmfs; sudo mount -o loop,discard "$WORK/vmfs.img" /vmfs && sudo chown "$USER" /vmfs; fi
  mkdir -p "$SNAPS" /vmfs/vms/$VM; sudo sysctl -qw vm.max_map_count=4194304 vm.unprivileged_userfaultfd=1
  # 16 GB host, 8 GiB guest: the save-restore track's swap + the canonical script's overcommit settings. Without them an
  # eager restore hit "__vm_enough_memory ... no enough memory" and a vCPU thread segfaulted ~25 s later.
  [ -f /swapfile ] || { sudo fallocate -l 6G /swapfile; sudo chmod 600 /swapfile; sudo mkswap -q /swapfile >/dev/null; }
  sudo swapon /swapfile 2>/dev/null || true
  sudo sysctl -qw vm.overcommit_memory=1
}
locked(){ gsh 'ioreg -n Root -d1 -a 2>/dev/null | tr -d " \t\n" | grep -q "<key>CGSSessionScreenIsLocked</key><true/>"' && echo yes || return 1; }
vcpu_s(){ local p; p=$(pgrep -x "DMTCP:qemu-syst" || pgrep -f "^[^ ]*/qemu-system-aarch64 -name $VM " | head -1)
  python3 -I -c "
import glob,os,sys
hz=os.sysconf('SC_CLK_TCK'); s=0
for t in glob.glob('/proc/$p/task/*'):
    try:
        c=open(t+'/comm').read()
        if 'TCG' in c or c.startswith('CPU '):
            st=open(t+'/stat').read().rsplit(')',1)[1].split(); s+=int(st[11])+int(st[12])
    except OSError: pass
print(s/hz)"; }

make() {
  local name=${1:-desk}
  fs_up
  [ -f "$GOLD" ] || { log "no golden disk $GOLD (golden/mkgold.sh)"; exit 1; }
  snap kill >/dev/null 2>&1 || true; reims-ctl stop "$VM" --timeout 30 >/dev/null 2>&1 || true
  chmod u+w "$VMDIR/disk.img" 2>/dev/null || true
  cp --reflink=always "$GOLD" "$VMDIR/disk.img"; cp --reflink=always "$AUXGOLD" "$VMDIR/aux.img"
  rm -f "$VMDIR/disk.qcow2" "$VMDIR/base.id"
  snap overlay
  local t0; t0=$(date +%s)
  snap launch
  until gsh sw_vers 2>/dev/null | grep -q ProductVersion; do
    [ $(( $(date +%s) - t0 )) -lt 2400 ] || { log "no ssh"; exit 1; }; sleep 5; done
  log "ssh after $(( $(date +%s) - t0 )) s"
  until gsh 'pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null'; do
    [ $(( $(date +%s) - t0 )) -lt 2400 ] || { log "no Dock+Finder"; exit 1; }; sleep 10; done
  log "Dock + Finder after $(( $(date +%s) - t0 )) s"
  # no lock screen, no idle screen saver: the restored desktop must stay the desktop (the first save,
  # left 15 min, locked itself 5 min after a trial restore and the lock screen started the Aerials
  # decoder at 150% CPU)
  gsh "echo mac | sudo -S -p '' sysadminctl -screenLock off -password mac >/dev/null 2>&1; defaults -currentHost write com.apple.screensaver idleTime -int 0; sysadminctl -screenLock status 2>&1 | tail -1" || true   # (the sysadminctl message goes to stderr, outside gsh's stdout)
  if [ "${SECONDS_CLOCK:-1}" = 1 ]; then
    gsh 'defaults write com.apple.menuextra.clock ShowSeconds -bool true; defaults write com.apple.menuextra.clock IsAnalog -bool false; (killall ControlCenter SystemUIServer >/dev/null 2>&1 &); exit 0' || log 'clock defaults (ignored)'
  fi
  # settle: the first minutes after login are the guest's own churn; a save taken then replays it at every resume
  local ts prev cur rate=9; ts=$(date +%s); prev=$(vcpu_s)
  while [ $(( $(date +%s) - ts )) -lt "${SETTLE_MAX:-900}" ]; do
    sleep 20; cur=$(vcpu_s); rate=$(awk -v a="$prev" -v b="$cur" 'BEGIN{printf "%.2f", (b-a)/20}'); prev=$cur
    log "settle: vCPU $rate cores"
    awk -v r="$rate" -v m="${SETTLE_CORES:-0.8}" 'BEGIN{exit !(r < m)}' && break
  done
  gsh 'uptime' || true
  [ -z "${PROBE:-}" ] || probe
  if locked; then log "REFUSING to save: the guest screen is locked (a restore would come back to the lock screen)"; exit 1; fi
  snap shot "$WORK/out/resume-$name-saved.png" || true
  snap save "$name"
  log "saved $name: $(du -sh "$SNAPS/$name" | cut -f1) on disk ($(du -sh --apparent-size "$SNAPS/$name" | cut -f1) apparent)"
}

up() {
  local name=${1:-desk}
  fs_up
  if [ ! -f "$SNAPS/$name/qemu.dmtcp" ]; then
    log "no save $name: cold boot (bench/vmboot.sh)"; exec "$TOP/../bench/vmboot.sh" "cold-$(date +%H%M%S)"
  fi
  local t0; t0=$(date +%s.%N)
  snap restore "$name"
  local t1; t1=$(date +%s.%N)
  log "running $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}') s after the command (guest RAM fills in the background; ssh -p 10022 mac@127.0.0.1)"
}

probe() {  # QEMU's own migration of the running desktop: where and why it fails (step 1 of the seam)
  local out=${1:-$WORK/out/migrate-probe.txt} f=/vmfs/mig-probe.bin off
  off=$(stat -c %s "$VMDIR/logs/qemu.log")
  { echo "# $(date -u +%FT%TZ) QEMU $(readlink "$HOME/.local/share/reims-ctl/qemu/current") QEMU_MACL=${QEMU_MACL:-}"
    echo "## migrate to file"
    qmp "{\"execute\":\"migrate\",\"arguments\":{\"uri\":\"file:$f\"}}"
    for _ in $(seq 1 120); do r=$(qmp '{"execute":"query-migrate"}'); case "$r" in *'"failed"'*|*'"completed"'*|*'"cancelled"'*) break ;; esac; sleep 0.5; done
    echo "$r"
    ls -la "$f" 2>/dev/null || true
    echo "## HMP savevm (internal snapshot)"
    qmp '{"execute":"human-monitor-command","arguments":{"command-line":"savevm probe"}}'
    echo "## device lines"
    tail -c +"$off" "$VMDIR/logs/qemu.log" | grep -iE 'snapshot|migrat|refus|quiesc|vmstate' | cut -c1-400 | head -20
    echo "## status"; qmp '{"execute":"query-status"}'
  } > "$out" 2>&1
  case "$(qmp '{"execute":"query-status"}')" in *running*) ;; *) qmp '{"execute":"cont"}' >/dev/null ;; esac
  rm -f "$f"; cat "$out" >&2
}

cost() { local d=$SNAPS/${1:-desk}; du -sh "$d"/* | sort -h; echo "total $(du -sh "$d" | cut -f1)"; }

case "${1:-}" in
  make) shift; make "$@" ;;
  up) shift; up "$@" ;;
  cost) shift; cost "$@" ;;
  probe) shift; probe "$@" ;;
  *) sed -n '2,13p' "$0"; exit 2 ;;
esac
