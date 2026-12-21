#!/usr/bin/env bash
# Sandbox-style pause/resume and save/restore of a running macOS VM (QEMU vmapple + reims-vgpu
# on lavapipe). Save checkpoints the whole QEMU process with DMTCP (patched for memfd guest RAM):
# guest RAM, device state, and every GPU object lavapipe holds in host memory, at the same
# addresses, so the guest's GPU addresses stay valid. The process runs in a time namespace so
# that a restore (later, or on another host) continues its monotonic clock where the save left it.
#
#   vmsnap.sh overlay           once, VM stopped: freeze disk.img, guest writes go to disk.qcow2
#   vmsnap.sh launch            start the VM under DMTCP (instead of `reims-ctl start`)
#   vmsnap.sh pause | resume    in-process pause (QMP stop + host throttling) / continue
#   vmsnap.sh save NAME [--keep]  checkpoint to $SNAPS/NAME (QEMU killed unless --keep)
#   vmsnap.sh restore NAME      kill any running VM, restore NAME, continue the guest
#   vmsnap.sh pack NAME | unpack FILE   zstd tarball of a save (image + disk overlay) for another host
#   vmsnap.sh export NAME [DIR] | import FILE...   pack + the one-time base bundle (golden disk, QEMU)
#   vmsnap.sh list | status | shot PNG | kill
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$HOME/macos27}
VM=${VM:-mac}; VMDIR=${VMDIR:-/vmfs/vms/$VM}; SNAPS=${SNAPS:-/vmfs/snaps}; EXPORTS=${EXPORTS:-$WORK/exports}
DMTCP=${DMTCP:-$WORK/dmtcp-inst/bin}; PORT=${DMTCP_PORT:-7790}
BIN=${SNAPBIN:-$WORK/snapbin}
QMP=$VMDIR/qmp.sock
REIMS_SHARE=$HOME/.local/share/reims-ctl
QBIN=${QBIN:-$REIMS_SHARE/qemu/current/bin}
. "$HERE/../tools/qemu-flags.sh"
export REIMS_ALLOW_OLD_KERNEL=1
log(){ printf '==> %s\n' "$*" >&2; }
now(){ date +%s.%N; }
dt(){ awk -v a="$3" -v b="$1" 'BEGIN{printf "%.2f", b-a}'; }
qmp(){ python3 -I "$HERE/../tools/qmp.py" "$QMP" "$1"; }
tools() {
  mkdir -p "$BIN"
  [ -x "$BIN/clk" ] || gcc -O2 -static "$HERE/clk.c" -o "$BIN/clk"
  [ -x "$BIN/timens-exec" ] || gcc -O2 "$HERE/timens-exec.c" -o "$BIN/timens-exec"
  [ -x "$DMTCP/dmtcp_launch" ] || { log "build DMTCP first: ./macos27-vps.sh snap-deps"; exit 1; }
  # reims-vgpu looks for its shader compile helper beside current_exe() = mtcp_restart after a restore
  [ -e "$DMTCP/reims-vgpu-compile" ] || { c=$(find "$REIMS_SHARE" -name reims-vgpu-compile -type f 2>/dev/null | head -1 || true)
    [ -z "$c" ] || ln -sfn "$c" "$DMTCP/reims-vgpu-compile"; }
}
qemu_pid(){ { pgrep -f "^[^ ]*/qemu-system-aarch64 -name $VM " || pgrep -x "DMTCP:qemu-syst"; } | head -1 || true; }
coord(){ (cd "$VMDIR" && "$DMTCP/dmtcp_coordinator" --daemon --exit-on-last -p "$PORT" >/dev/null 2>&1) || true; }  # it drops restart scripts in its cwd
wait_qmp(){ for _ in $(seq 1 600); do [ -S "$QMP" ] && qmp '{"execute":"query-status"}' >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }

launch() {
  tools
  [ -z "$(qemu_pid)" ] || { log "VM already running"; exit 1; }
  script=$VMDIR/launch-dmtcp.sh
  if command -v reims-ctl >/dev/null; then
    reims-ctl command "$VM" --headless "${QEMU_FLAGS[@]}" -o "$script.tmp"
  else  # no reims-ctl here: reuse the command a save carried (launch-dmtcp.sh)
    [ -f "$script" ] || { log "no reims-ctl and no $script"; exit 1; }
    sed "s|exec $DMTCP/dmtcp_launch -p $PORT --ckptdir $VMDIR/ckpt --no-gzip \"\$@\"|exec \"\$@\"|" "$script" | grep -v "reims-ctl __prepare-start" > "$script.tmp"
  fi
  # run QEMU under DMTCP: its last line is `exec "$@" >> qemu.log 2>&1`
  sed -i "s|^exec \"\$@\"|exec $DMTCP/dmtcp_launch -p $PORT --ckptdir $VMDIR/ckpt --no-gzip \"\$@\"|" "$script.tmp"
  grep -q dmtcp_launch "$script.tmp" || { log "could not wrap the QEMU command"; exit 1; }
  # The guest writes into a qcow2 overlay over the golden disk.img, which stays read-only, so a
  # save carries only the overlay and another host needs disk.img once (vmsnap.sh overlay).
  if [ -f "$VMDIR/disk.qcow2" ]; then
    sed -i -e "s|file=$VMDIR/disk.img,if=pflash,format=raw|file=$VMDIR/disk.img,if=pflash,format=raw,readonly=on|" \
           -e "s|file=$VMDIR/disk.img,if=none,id=root,format=raw|file=$VMDIR/disk.qcow2,if=none,id=root,format=qcow2|" "$script.tmp"
    grep -q "disk.qcow2" "$script.tmp" || { log "could not switch the root disk to the overlay"; exit 1; }
  fi
  mv "$script.tmp" "$script"; mkdir -p "$VMDIR/ckpt" "$VMDIR/logs"; rm -f "$QMP"
  coord
  sudo -E "$BIN/timens-exec" 0 0 "$(id -u)" "$(id -g)" -- setsid bash "$script" </dev/null >"$VMDIR/logs/launch.log" 2>&1 &
  wait_qmp; log "launched, QEMU pid $(qemu_pid)"
  qmp '{"execute":"human-monitor-command","arguments":{"command-line":"hostfwd_add net0 tcp:127.0.0.1:10022-:22"}}' >/dev/null || true
}

throttle() {  # $1 = on|off: while paused nothing but QMP needs the host's CPUs
  p=$(qemu_pid); [ -n "$p" ] || return 0
  if [ "$1" = on ]; then renice -n 19 -p $(ls /proc/$p/task) >/dev/null
  else sudo renice -n 0 -p $(ls /proc/$p/task) >/dev/null; fi
}
pause(){ t=$(now); qmp '{"execute":"stop"}' >/dev/null; throttle on; log "paused in $(dt $(now) - $t) s"; }
resume(){ t=$(now); throttle off; qmp '{"execute":"cont"}' >/dev/null; log "resumed in $(dt $(now) - $t) s"; }

need_space() {  # need_space KiB PATH...: refuse when a filesystem has less free space than KiB
  local need=$1 fs avail; shift
  for fs in "$@"; do avail=$(df -k --output=avail "$fs" | tail -1)
    [ "$avail" -ge "$need" ] || { log "refusing: $fs has $((avail / 1048576)) GiB free, this needs ~$((need / 1048576)) GiB (delete old saves in $SNAPS or exports in $EXPORTS)"; exit 1; }
  done
}
save_guard() {  # the save is about QEMU's resident + swapped memory (process image + memfd copies);
  # /vmfs is a sparse loop file on /, so its own free space is fake: check / too (save-restore track)
  local p=$1 kb; kb=$(awk '/^(VmRSS|VmSwap):/{s+=$2} END{print s}' /proc/$p/status)
  need_space $((kb + kb / 20 + ${SAVE_SLACK_KB:-524288})) / "$(dirname "$SNAPS")"   # zero pages are not saved: the save is below RSS (desktop: 9.1 GB at ~9.5 GB RSS)
}

save() {
  name=$1; keep=${2:-}; tools; d=$SNAPS/$name; p=$(qemu_pid)
  [ -n "$p" ] || { log "no VM running"; exit 1; }
  [ -d "$d" ] && { rm -rf "$d"; log "replacing the old save $name"; }
  save_guard "$p"
  mkdir -p "$d"; t0=$(now)
  qmp '{"execute":"stop"}' >/dev/null           # also drains and flushes the disks
  sudo nsenter -T -t "$p" "$BIN/clk" > "$d/clocks"  # the clocks the guest's QEMU sees
  rm -rf "$VMDIR"/ckpt/*
  "$DMTCP/dmtcp_command" -p "$PORT" --bcheckpoint
  t1=$(now)
  mv "$VMDIR"/ckpt/ckpt_*.dmtcp "$d/qemu.dmtcp"
  mv "$VMDIR"/ckpt/ckpt_*_files "$d/"   # holds one sparse copy of each memfd (guest RAM, GPU memory)
  for f in $(disks); do cp --reflink=auto --sparse=always "$VMDIR/$f" "$d/$f"; done
  cp "$VMDIR/launch-dmtcp.sh" "$d/"; cp "$VMDIR/base.id" "$d/" 2>/dev/null || true
  # small files QEMU holds open (logs, reims' rt state, the pid file): another host needs them
  # at the same paths to reopen them; the disks travel on their own above
  for f in /proc/$p/fd/*; do l=$(readlink "$f" || true); [ -f "$l" ] || continue
    case "$l" in /tmp/dmtcp-*|*/disk.img|*/disk.qcow2|*/aux.img.trimmed) continue ;; esac
    [ "$(stat -c %s "$l")" -lt 67108864 ] && echo "$l"; done | sort -u > "$d/host-files.txt"
  tar -cPf "$d/host-files.tar" -T "$d/host-files.txt" 2>/dev/null || true
  t2=$(now)
  echo "save: checkpoint $(dt $t1 - $t0) s, disk reflinks $(dt $t2 - $t1) s, process image $(du -h "$d/qemu.dmtcp" | cut -f1), memfd copies $(du -sh "$d"/ckpt_*_files | cut -f1), disk overlay $(du -h "$d/disk.qcow2" 2>/dev/null | cut -f1)" | tee "$d/save.log" >&2
  if [ "$keep" = --keep ]; then qmp '{"execute":"cont"}' >/dev/null; else kill_vm; fi
}

disks(){ if [ -f "$VMDIR/disk.qcow2" ]; then echo disk.qcow2 aux.img.trimmed; else echo disk.img aux.img.trimmed; fi; }

overlay() {  # VM stopped: freeze disk.img as the golden base, guest writes go to disk.qcow2
  [ -z "$(qemu_pid)" ] || { log "stop the VM first"; exit 1; }
  "$QBIN/qemu-img" create -q -f qcow2 -o cluster_size=65536 -b "$VMDIR/disk.img" -F raw "$VMDIR/disk.qcow2"
  chmod a-w "$VMDIR/disk.img"
  [ -f "$VMDIR/base.id" ] || cat /proc/sys/kernel/random/uuid | cut -c1-8 > "$VMDIR/base.id"
  log "overlay $VMDIR/disk.qcow2 over read-only disk.img (base $(cat "$VMDIR/base.id"))"
}

kill_vm() {
  "$DMTCP/dmtcp_command" -p "$PORT" --kill >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do [ -z "$(qemu_pid)" ] && break; sleep 0.1; done
  p=$(qemu_pid); [ -z "$p" ] || kill -9 "$p" || true
  pkill -f "dmtcp_coordinator.*-p $PORT" || true
}

restore() {
  name=$1; tools; d=$SNAPS/$name; [ -f "$d/qemu.dmtcp" ] || { log "no save $d"; exit 1; }
  if [ -f "$d/base.id" ] && [ "$(cat "$d/base.id")" != "$(cat "$VMDIR/base.id" 2>/dev/null)" ]; then
    log "save $name needs golden disk base $(cat "$d/base.id"), $VMDIR has $(cat "$VMDIR/base.id" 2>/dev/null || echo none): import base-$(cat "$d/base.id").tar.zst first"; exit 1; fi
  # userfaultfd for the lazy memfd restore (patches/dmtcp/dmtcp-0002); without it DMTCP loads eagerly
  sudo sysctl -qw vm.max_map_count=4194304 vm.unprivileged_userfaultfd=1
  kill_vm; t0=$(now)
  for f in disk.qcow2 disk.img aux.img.trimmed; do [ -f "$d/$f" ] && cp --reflink=auto "$d/$f" "$VMDIR/$f"; done
  # the memfd copies are only read at restart: link them where the image looks for them
  mkdir -p "$VMDIR/ckpt" "$VMDIR/logs"; rm -rf "$VMDIR"/ckpt/*
  for f in "$d"/ckpt_*_files; do ln -s "$f" "$VMDIR/ckpt/$(basename "$f")"; done
  [ -f "$d/host-files.tar" ] && tar -xPf "$d/host-files.tar" --skip-old-files 2>/dev/null || true
  rm -f "$QMP"; t1=$(now)
  read -r smono sboot < "$d/clocks"; read -r hmono hboot < <("$BIN/clk")
  coord
  sudo -E "$BIN/timens-exec" $((smono - hmono)) $((sboot - hboot)) "$(id -u)" "$(id -g)" -- \
    setsid "$DMTCP/dmtcp_restart" -p "$PORT" --ckptdir "$VMDIR/ckpt" "$d/qemu.dmtcp" </dev/null >"$VMDIR/logs/restore.log" 2>&1 &
  wait_qmp; t2=$(now)
  qmp '{"execute":"cont"}' >/dev/null; t3=$(now)
  echo "restore: disk $(dt $t1 - $t0) s, process image $(dt $t2 - $t1) s, total to running $(dt $t3 - $t0) s" | tee "$d/restore.log" >&2
  qmp '{"execute":"human-monitor-command","arguments":{"command-line":"hostfwd_add net0 tcp:127.0.0.1:10022-:22"}}' >/dev/null 2>&1 || true
}

unstick() {  # a save made before the silent-socket DMTCP patch: NAT sockets came back dead and
  # slirp spins on their HUP, starving the vCPUs; give each such fd a quiet socket in place
  p=$(qemu_pid); [ -n "$p" ] || return 0
  fds=$(sudo timeout 1 strace -p "$p" -e trace=recvfrom 2>&1 | grep -oE '^recvfrom\(([0-9]+), "", [0-9]+, 0, NULL, NULL\) = 0' | grep -oE '^recvfrom\([0-9]+' | grep -oE "[0-9]+" | sort -u || true)
  [ -n "$fds" ] || { log "no dead NAT sockets"; return 0; }
  args=(-ex 'set $m = (int*)malloc(64)'); i=0
  for f in $fds; do args+=(-ex "call (int)socketpair(1,1,0,\$m+$i)" -ex "call (int)dup2(\$m[$i],$f)"); i=$((i+2)); done
  sudo timeout 60 gdb -p "$p" -batch "${args[@]}" >/dev/null 2>&1
  log "unstuck NAT sockets: $(echo $fds)"
}

pack() {  # pack NAME [OUT]
  local out=${2:-$SNAPS/$1.tar.zst}; [ -f "$SNAPS/$1/qemu.dmtcp" ] || { log "no save $1"; exit 1; }
  need_space $(( $(du -sk "$SNAPS/$1" | cut -f1) / 2 + 1048576 )) / "$(dirname "$out")"
  tar -C "$SNAPS" -cS "$1" | nice -n 10 zstd -T0 -3 -q -o "$out" -f; ls -la "$out"; }
unpack() { mkdir -p "$SNAPS"; zstd -dc -T0 "$1" | tar -C "$SNAPS" -xS; }

# export: one .tar.zst per save, plus base-<id>.tar.zst once per golden disk: disk.img, the VM's
# config/firmware files and reims-ctl's QEMU install (restore maps them back at the same paths).
export_() {  # export NAME [DIR]
  local name=$1 dir=${2:-$EXPORTS} t0; t0=$(now); mkdir -p "$dir"
  [ -f "$SNAPS/$name/qemu.dmtcp" ] || { log "no save $name (./macos27-vps.sh save $name first)"; exit 1; }
  local id; id=$(cat "$SNAPS/$name/base.id" 2>/dev/null || cat "$VMDIR/base.id")
  if [ ! -f "$dir/base-$id.tar.zst" ]; then
    need_space $(( $(du -sk "$VMDIR/disk.img" | cut -f1) / 2 + 1048576 )) / "$dir"
    ( cd / && find "${VMDIR#/}" -maxdepth 1 -type f ! -name 'disk.qcow2' ! -name '*.sock' ! -name '*.pid' ! -name 'disk.before-skip.img' ! -name 'launch-dmtcp.sh*';
      echo "${REIMS_SHARE#/}" ) \
      | tar -C / -cS -T - | nice -n 10 zstd -T0 -3 -q -o "$dir/base-$id.tar.zst" -f
    log "base bundle $dir/base-$id.tar.zst ($(du -h "$dir/base-$id.tar.zst" | cut -f1), copy it once per host)"
  fi
  pack "$name" "$dir/$name.tar.zst" >/dev/null
  log "export: $dir/$name.tar.zst ($(du -h "$dir/$name.tar.zst" | cut -f1)) in $(dt $(now) - $t0) s"
}
import_() {  # import FILE...: base-*.tar.zst unpacks to its absolute paths, a save to $SNAPS
  local f t0; t0=$(now)
  for f in "$@"; do case "$(basename "$f")" in
    base-*.tar.zst) mkdir -p "$VMDIR"; chmod u+w "$VMDIR/disk.img" 2>/dev/null || true
                    zstd -dc -T0 "$f" | tar -C / -xS; chmod a-w "$VMDIR/disk.img"; log "base $(cat "$VMDIR/base.id") in $VMDIR" ;;
    *.tar.zst) unpack "$f"; log "save $(basename "$f" .tar.zst) in $SNAPS" ;;
    *) log "not a .tar.zst: $f"; exit 1 ;;
  esac; done
  log "import took $(dt $(now) - $t0) s"
}
list() { for d in "$SNAPS"/*/; do [ -f "$d/qemu.dmtcp" ] || continue
  printf '%-20s %6s  %s\n' "$(basename "$d")" "$(du -sh "$d" | cut -f1)" "$(stat -c %y "$d/qemu.dmtcp" | cut -c1-19)"; done; }
shot() { d='{"execute":"screendump","arguments":{"filename":"'"$1"'","format":"png","device":"gfx","head":0}}'; qmp "$d" >/dev/null; sleep ${SHOT_WAIT:-3}; qmp "$d" >/dev/null; }
status() { qmp '{"execute":"query-status"}'; }

cmd=${1:-}; shift || true
case "$cmd" in
  launch|overlay|pause|resume|save|restore|pack|unpack|shot|status|unstick|list) "$cmd" "$@" ;;
  export|import) "${cmd}_" "$@" ;;
  kill) kill_vm ;;
  *) sed -n '2,16p' "$0"; exit 2 ;;
esac
