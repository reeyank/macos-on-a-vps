#!/usr/bin/env bash
# Make the bench golden disk: boot the now-skipped disk read-write (Data volume with the offline payload:
# user, sshd, loginwindow stamps, no display sleep, the speed-wall track's freezer), let the first login reach the
# desktop, set a static wallpaper, let it settle, shut down cleanly, and save disk.img + aux.img under
# /vmfs/gold.  Run after `macos27-vps.sh skip` with the VM stopped.
#
#   golden/mkgold.sh            # GOLD=/vmfs/gold/desk.img AUXGOLD=/vmfs/gold/aux.img SETTLE=900
#   HOLD=1 golden/mkgold.sh     # stop once SSH answers (touch $OUT/gold.ready, continue on $OUT/gold.release)
# Uses QEMU_FLAGS from tools/qemu-flags.sh on the current qemu/current build, so QEMU_MACL=1 or not is
# whatever the environment says.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); TOP=$(cd "$HERE/.." && pwd)
WORK=${WORK:-$HOME/macos27}; VM=${VM:-mac}; FS=/vmfs; VMDIR=$FS/vms/$VM; QMP=$VMDIR/qmp.sock
OUT=${OUT:-$WORK/out}; mkdir -p "$OUT"
GOLD=${GOLD:-$FS/gold/desk.img}; AUXGOLD=${AUXGOLD:-$FS/gold/aux.img}
SETTLE=${SETTLE:-900}
. "$TOP/tools/qemu-flags.sh"; export REIMS_ALLOW_OLD_KERNEL=1
SSH=(ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20)
GUEST_USER=${GUEST_USER:-mac}; GUEST_PASS=${GUEST_PASS:-mac}
log(){ printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
qmp(){ python3 -I "$TOP/tools/qmp.py" "$QMP" "$1"; }
vmpid(){ pgrep -f "qemu-system-aarch64 -name $VM " || pgrep -x "DMTCP:qemu-syst" || true; }
gsh(){ timeout "${GSH_TIMEOUT:-90}" "${SSH[@]}" "$GUEST_USER@127.0.0.1" "$@"; }

[ "$(readlink -f "$VMDIR/disk.img")" != "$(readlink -f "$GOLD")" ]

# stop whatever runs, drop any qcow2 overlay left from a DMTCP boot (writes go to disk.img itself)
log "stopping any VM"
"$TOP/macos27-vps.sh" kill >/dev/null 2>&1 || true; reims-ctl stop "$VM" --timeout 60 >/dev/null 2>&1 || true
for _ in $(seq 1 60); do [ -z "$(vmpid)" ] && break; sleep 2; done
rm -f "$VMDIR/disk.qcow2" "$VMDIR/base.id"; chmod u+w "$VMDIR/disk.img"

# host swap and map count for the 8 GiB guest on a 16 GiB host
[ -f /swapfile ] || { sudo fallocate -l 6G /swapfile; sudo chmod 600 /swapfile; sudo mkswap /swapfile; }
sudo swapon /swapfile 2>/dev/null || true; sudo sysctl -qw vm.max_map_count=4194304

log "starting QEMU ($(readlink ~/.local/share/reims-ctl/qemu/current)) QEMU_MACL=${QEMU_MACL:-}"
setsid env REIMS_ALLOW_OLD_KERNEL=1 reims-ctl start "$VM" --headless "${QEMU_FLAGS[@]}" > "$OUT/gold-start.log" 2>&1 < /dev/null &
for _ in $(seq 1 300); do qmp '{"execute":"query-status"}' >/dev/null 2>&1 && break; sleep 1; done
qmp '{"execute":"human-monitor-command","arguments":{"command-line":"hostfwd_add net0 tcp:127.0.0.1:10022-:22"}}' >/dev/null || true
t0=$(date +%s)
until "${SSH[@]}" "$GUEST_USER@127.0.0.1" sw_vers 2>/dev/null | grep -q ProductVersion; do
  [ $(( $(date +%s) - t0 )) -lt "${BOOT_TIMEOUT:-3600}" ] || { log "no sw_vers"; exit 1; }; sleep 15; done
log "ssh answered $(( $(date +%s) - t0 )) s after start"
if [ -n "${HOLD:-}" ]; then
  touch "$OUT/gold.ready"; log "HOLD: waiting for $OUT/gold.release"
  until [ -f "$OUT/gold.release" ]; do sleep 2; done; rm -f "$OUT/gold.release"
fi
until gsh 'pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null'; do
  [ $(( $(date +%s) - t0 )) -lt "${DOCK_TIMEOUT:-1800}" ] || { log "no Dock+Finder"; exit 1; }; sleep 15; done
log "Dock + Finder running $(( $(date +%s) - t0 )) s after start"
"$TOP/tools/groot.sh" "pmset -a displaysleep 0 sleep 0 disksleep 0" || true   # rootrun: sudo stalls under the freezer

# static wallpaper (not Aerials: its VTDecoderXPCService cost 180% CPU, speed-wall); WALLPAPER_IMAGE names a file
# inside the guest, the host writes the store Index.plist and restarts WallpaperAgent.  Empty WALLPAPER_IMAGE
# prefers the top-level Mac Blue.heic, else the first top-level .heic; never the .thumbnails/ store (Big Sur
# Aerial.heic there is a thumbnail that made WallpaperLegacyExtension spin at 80% CPU under the engine).
if [ -z "${NO_WALLPAPER:-}" ] && [ -z "${WALLPAPER_IMAGE:-}" ]; then
  WALLPAPER_IMAGE=$(gsh 'd="/System/Library/Desktop Pictures"; if [ -f "$d/Mac Blue.heic" ]; then f="$d/Mac Blue.heic"; else f=$(find "$d" -maxdepth 1 -type f -name "*.heic" 2>/dev/null | sort | head -1); fi; echo "${f:-$d/Mac Blue.heic}"' 2>/dev/null | tr -d "\r" | tail -1)
  log "auto wallpaper image: $WALLPAPER_IMAGE"
fi
if [ -z "${NO_WALLPAPER:-}" ] && [ -n "${WALLPAPER_IMAGE:-}" ]; then
  log "static wallpaper $WALLPAPER_IMAGE"
  TMPD=$WORK/wall-$$; mkdir -p "$TMPD/Store"
  python3 -I "$HERE/wallpaper_index.py" "$WALLPAPER_IMAGE" > "$TMPD/Store/Index.plist"; chmod 600 "$TMPD/Store/Index.plist"
  gsh 'mkdir -p "$HOME/Library/Application Support/com.apple.wallpaper/Store" && cat > "$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist.tmp"' < "$TMPD/Store/Index.plist"
  # the store only keeps an image choice when WallpaperAgent is not running while it is written; then the
  # agent launchd restarts reads it and paints the image (with Aerials off, no wallpaper extension runs)
  gsh 'D="$HOME/Library/Application Support/com.apple.wallpaper/Store"; pkill -9 -x WallpaperAgent; pkill -9 -f WallpaperAerialsExtension; sleep 2; mv "$D/Index.plist.tmp" "$D/Index.plist"; chmod 700 "$D"; chmod 600 "$D/Index.plist"; echo "store provider: $(plutil -p "$D/Index.plist" | grep -m1 Provider)"'
  rm -rf "$TMPD"; sleep 45
fi

if [ -z "${NO_SETTLE:-}" ]; then
  log "settling ${SETTLE} s"
  sleep "$SETTLE"
  gsh 'uptime; ps -Ao pid,pcpu,time,comm -r | head -12' | tee "$OUT/gold-top.txt" 2>/dev/null || true
fi
log "clean shutdown"
GROOT_TIMEOUT=60 "$TOP/tools/groot.sh" "shutdown -h now" >/dev/null 2>&1 || true
for _ in $(seq 1 90); do [ -z "$(vmpid)" ] && break; sleep 5; done
if [ -n "$(vmpid)" ]; then log "still running after shutdown; killing (disk may need journal replay)"; "$TOP/macos27-vps.sh" kill >/dev/null 2>&1 || true; sleep 5; fi
mkdir -p "$(dirname "$GOLD")" "$(dirname "$AUXGOLD")"
cp --reflink=always "$VMDIR/disk.img" "$GOLD"; cp --reflink=always "$VMDIR/aux.img" "$AUXGOLD"
log "golden saved: $GOLD ($(du -h "$GOLD" | cut -f1)), $AUXGOLD"
