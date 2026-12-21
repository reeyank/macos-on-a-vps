#!/usr/bin/env bash
# Boot arm64 macOS 27 on a generic x86-64 Linux VPS: no KVM, no GPU, no udmabuf, no special kernel.
# QEMU vmapple under multithreaded TCG + Ambrosia firmware + reims-vgpu on Mesa lavapipe (CPU Vulkan),
# headless; screenshots through QMP screendump.
#
#   ./macos27-vps.sh all      # clean Ubuntu 24.04 box -> macOS desktop screenshot + sw_vers, one command
#   ./macos27-vps.sh deps|build|snap-deps|skipbuild|ipsw|create|start|setupwait|skip|boot|desktop|shot
#   ./macos27-vps.sh pause|resume|save NAME [--kill]|restore NAME|list|kill|export NAME [DIR]|import FILE...
#     (the VM runs under DMTCP from `boot` on, so a running desktop can be saved and restored: snap/)
#
# Env: WORK (default ~/macos27), VM (mac), CPUS (4), MEM (8G), RES (1280x800),
#      IPSW_URL (default: Apple's current macOS IPSW from mesu.apple.com), KEEP_IPSW=1 (keep it after restore),
#      TAME=1 (demote first-login hogs in the guest; not needed since the UAU stamps), FROM=<stage> (resume `all` at that stage), OUT (where desktop.png, sw_vers.txt, timings.txt land; default \$WORK/out).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$HOME/macos27}
VM=${VM:-mac}; CPUS=${CPUS:-4}; MEM=${MEM:-8G}; RES=${RES:-1280x800}
REIMS_REV=$(awk '/^reims-vgpu /{print $2}' "$HERE/patches/UPSTREAM")
SRC=$WORK/reims-vgpu
OUT=${OUT:-$WORK/out}; mkdir -p "$OUT"
FS=/vmfs                         # XFS-on-loop with reflink: reims-restore's backup copy is free
. "$HERE/tools/qemu-flags.sh"     # QEMU_FLAGS: TCG speed-up knobs (engine series 0002-0007) + pmu=off
export REIMS_ALLOW_OLD_KERNEL=1  # our patch: skip the Linux 7.2 floor (only matters for real GPUs + udmabuf)
log(){ printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
QMP=$FS/vms/$VM/qmp.sock
SSH=(ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20)
stage() {  # run one stage and append its wall time to $OUT/timings.txt
  local t=$(date +%s); mkdir -p "$OUT"; log "stage $1"
  if [ -n "${FROM:-}" ]; then [ "$1" = "$FROM" ] || { log "skip $1 (FROM=$FROM)"; return 0; }; FROM=; fi
  "$@"
  printf '%-10s %6d s\n' "$1" $(( $(date +%s) - t )) | tee -a "$OUT/timings.txt"
}

deps() {
  # Ubuntu 24.04's lavapipe (Mesa 25.2.8, LLVM 20) wedged for 10+ min in one fragment shader at
  # WindowServer's first frames; reims-vgpu's CI runs lavapipe 26.2.4 / LLVM 23. kisak-mesa (fresh)
  # carries Mesa 26.3.x / LLVM 21 for noble.
  if [ ! -f /etc/apt/sources.list.d/kisak-mesa.list ]; then
    curl -s 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xEB8B81E14DA65431D7504EA8F63F0F2B90935439' \
      | sudo gpg --dearmor -o /usr/share/keyrings/kisak-mesa.gpg
    echo "deb [signed-by=/usr/share/keyrings/kisak-mesa.gpg] https://ppa.launchpadcontent.net/kisak/kisak-mesa/ubuntu $(. /etc/os-release; echo $VERSION_CODENAME) main" \
      | sudo tee /etc/apt/sources.list.d/kisak-mesa.list
  fi
  sudo apt-get update
  sudo apt-get install -y git curl mesa-vulkan-drivers vulkan-tools xfsprogs python3 python3-pil gdb
  vulkaninfo --summary | grep -E 'deviceName|driverInfo'
}

build() {
  mkdir -p "$WORK"
  [ -d "$SRC/.git" ] || git clone https://github.com/steelbrain/reims-vgpu "$SRC"
  git -C "$SRC" checkout -q "$REIMS_REV"
  git -C "$SRC" apply --check "$HERE/patches/reims-vgpu-allow-old-kernel.patch" 2>/dev/null \
    && git -C "$SRC" apply "$HERE/patches/reims-vgpu-allow-old-kernel.patch" || true
  # install-ctl.sh builds the reims-vgpu library + a QEMU at the pinned vendored commit.
  ( cd "$SRC" && git submodule update --init --depth 1 vendor/qemu 2>/dev/null || true )
  ( cd "$SRC" && REIMS_INSTALL_SKIP_HOST_CHECKS=1 scripts/install-ctl.sh --yes )
  # Substitute our QEMU as qemu/current: engine/patches/qemu (the MACL engine series, which also
  # carries the TCG speed-ups and the aes/rtc vmstate) git-am'ed on steelbrain/qemu-reims-vgpu
  # @ engine/patches/qemu/UPSTREAM, built with reims-ctl's flags and --enable-reims-vgpu.
  # The engine tier stays off unless QEMU_MACL=1 is set; without it this QEMU runs plain (patched) TCG.
  REIMS_SRC="$SRC" "$HERE/../engine/build-engine.sh" build
  # drop build outputs: the guest disk needs the space
  rm -rf "$SRC/target" "$HOME/.cache/reims-ctl/ctl-target" "$HOME"/.cache/reims-ctl/qemu-build-*
  # (engine-qemu-build is kept: seam resume rebuilds hw/display device code in place)
  reims-ctl doctor || true
}

snapdeps() (  # patched DMTCP (patches/dmtcp) + time-namespace helpers: lets a running VM be saved/restored
  sudo apt-get install -y build-essential zstd
  rev=$(awk '/^dmtcp-/{print $NF}' "$HERE/patches/dmtcp/UPSTREAM"); D=$WORK/dmtcp; I=$WORK/dmtcp-inst
  stamp="$rev $(cat "$HERE"/patches/dmtcp/dmtcp-*.patch | sha256sum | cut -c1-16)"
  if [ "$(cat "$I/.stamp" 2>/dev/null)" != "$stamp" ]; then
    rm -rf "$D" "$I"; git clone -q https://github.com/dmtcp/dmtcp "$D"; git -C "$D" checkout -q "$rev"
    git -C "$D" apply "$HERE"/patches/dmtcp/dmtcp-0001-*.patch   # memfd, fcntl64, NAT sockets
    git -C "$D" apply "$HERE"/patches/dmtcp/dmtcp-000[2-6]-*.patch   # lazy restore (userfaultfd), per-vCPU timer tids
    ( cd "$D" && ./configure -q --prefix="$I" >/dev/null && make -s -j"$(nproc)" >/dev/null && make -s install >/dev/null )
    rm -rf "$D"; echo "$stamp" > "$I/.stamp"
  fi
  # reims-vgpu finds its shader compile helper beside current_exe(), which is mtcp_restart after a restore
  c=$(find "$HOME/.local/share/reims-ctl" /usr/local -name reims-vgpu-compile -type f 2>/dev/null | head -1 || true)
  [ -n "$c" ] && ln -sfn "$c" "$I/bin/reims-vgpu-compile" || log "reims-vgpu-compile not found yet (run build); restores can't compile new shaders"
  mkdir -p "$WORK/snapbin"
  gcc -O2 -static "$HERE/snap/clk.c" -o "$WORK/snapbin/clk"
  gcc -O2 "$HERE/snap/timens-exec.c" -o "$WORK/snapbin/timens-exec"
  "$I/bin/dmtcp_launch" --version | head -1
)
snap() { WORK=$WORK VM=$VM "$HERE/snap/vmsnap.sh" "$@"; }
vmpid() { pgrep -f "qemu-system-aarch64 -name $VM " || pgrep -x "DMTCP:qemu-syst" || true; }

fs() {
  mountpoint -q $FS && return
  [ -f "$WORK/vmfs.img" ] || { truncate -s 120G "$WORK/vmfs.img"; mkfs.xfs -q -m reflink=1 "$WORK/vmfs.img"; }
  sudo mkdir -p $FS && sudo mount -o loop,discard "$WORK/vmfs.img" $FS && sudo chown "$USER" $FS
  mkdir -p $FS/restore $FS/vms; rm -rf "$HOME/.cache/reims-ctl/restore"; mkdir -p "$HOME/.cache/reims-ctl"
  ln -sfn $FS/restore "$HOME/.cache/reims-ctl/restore"
}
swap() {  # swap + map count for the 8 GiB guest on a 16 GiB host; made after the restore, which needs the disk
  [ -f /swapfile ] || { sudo fallocate -l 6G /swapfile; sudo chmod 600 /swapfile; sudo mkswap /swapfile; }
  sudo swapon /swapfile 2>/dev/null || true
  sudo sysctl -w vm.max_map_count=4194304
}

ipsw() {
  mkdir -p "$WORK/ipsw"
  url=${IPSW_URL:-$(curl -s https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml | grep -oE 'https://[^<]*\.ipsw' | sort -u | tail -1)}
  log "IPSW $url"
  curl -L -C - -o "$WORK/ipsw/$(basename "$url")" "$url"
  python3 -I "$HERE/tools/ipswtrim.py" "$WORK/ipsw/$(basename "$url")"   # holes over members no VM restore reads
}

create() {
  fs
  f=$(ls "$WORK"/ipsw/*.ipsw | tail -1)
  reims-ctl create "$VM" --dir $FS/vms/$VM --ipsw "$f" --cpus "$CPUS" --memory "$MEM" --disk-size 64G --resolution "$RES"
  reims-ctl set "$VM" --logs true --refresh-rate 15
  rm -f $FS/vms/$VM/disk.pre-eacs   # reflinked backup; frees nothing on XFS but keeps du honest
  log "restored; delete $f to get 26 GB back"
}

start() {
  fs
  swap
  # first start runs macOS's Data-volume boot (~7 min under TCG), resets, and restarts on its own
  reims-ctl start "$VM" --headless "${QEMU_FLAGS[@]}"
}

setupwait() {  # readiness for skip: the second boot has drawn Setup Assistant (Data volume made, boot settled)
  python3 -I "$HERE/tools/waitscreen.py" "$QMP" "$OUT/setup-assistant.png" "${SETUP_TIMEOUT:-3600}" 0.5 \
    || { log "Setup Assistant never drew; see $FS/vms/$VM/logs"; return 1; }
}

# Offline Setup Assistant skip: a throwaway x86 Linux (TCG) with linux-apfs-rw edits the Data volume.
APFSVM=$WORK/apfsvm
skipbuild() (
  [ -f "$APFSVM/bzImage" ] && [ -f "$APFSVM/linux-apfs-rw/apfs.ko" ] && exit 0
  sudo apt-get install -y build-essential flex bison libelf-dev bc libssl-dev busybox-static cpio
  mkdir -p "$APFSVM" && cd "$APFSVM"
  [ -d linux-6.12.60 ] || curl -sL https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.60.tar.xz | tar xJ
  [ -d linux-apfs-rw ] || git clone -q --depth 1 https://github.com/linux-apfs/linux-apfs-rw
  ( cd linux-6.12.60 && make -s x86_64_defconfig && make -s kvm_guest.config >/dev/null &&
    ./scripts/config -e MODULES -e VIRTIO_BLK -e VIRTIO_PCI -e EFI_PARTITION -e DEVTMPFS -e LIBCRC32C &&
    make -s olddefconfig && make -s -j"$(nproc)" bzImage modules )
  [ -f linux-apfs-rw/version.h ] || echo '#define GIT_COMMIT "pinned"' > linux-apfs-rw/version.h
  make -s -C linux-6.12.60 M="$APFSVM/linux-apfs-rw" modules
  cp linux-6.12.60/arch/x86/boot/bzImage "$APFSVM/bzImage" && rm -rf linux-6.12.60   # 2.3 GB of tree
)
apfsrun() (  # apfsrun probe|write
  cd "$APFSVM"; rm -rf ird; mkdir -p ird/bin ird/proc ird/sys ird/dev ird/mnt
  cp /usr/bin/busybox ird/bin/; cp "$HERE/skip-setup/init" ird/; cp linux-apfs-rw/apfs.ko ird/
  [ -d payload ] && cp -a payload ird/payload
  ( cd ird && find . | cpio -o -H newc 2>/dev/null | gzip > ../initrd.gz )
  ro=; [ "$1" = probe ] && ro=",readonly=on"
  timeout 300 "$HOME/.local/share/reims-ctl/qemu/current/bin/qemu-system-x86_64" -accel tcg -m 1024 -smp 4 \
    -kernel bzImage -initrd initrd.gz -append "console=ttyS0 apfsmode=$1 quiet panic=-1" \
    -drive file=$FS/vms/$VM/disk.img,format=raw,if=virtio$ro -display none -monitor none -serial stdio -no-reboot </dev/null | tr -d '\r' > "$1.log"
)
skip() {  # VM must be stopped; run after `start` has finished the Data-volume first boot
  reims-ctl stop "$VM" --timeout 60 || true; snap kill
  # writes go to disk.img itself: drop an overlay left by an earlier boot (boot makes a fresh one)
  rm -f $FS/vms/$VM/disk.qcow2 $FS/vms/$VM/base.id; chmod u+w $FS/vms/$VM/disk.img
  skipbuild
  cp --reflink=always $FS/vms/$VM/disk.img $FS/vms/$VM/disk.before-skip.img
  apfsrun probe
  ( cd "$APFSVM" && python3 -I - <<'PY'
import base64
L = open('probe.log').read().split('\n')
for i, l in enumerate(L):
    if l.startswith('B64 '): open('old-' + l.split('/')[-1], 'wb').write(base64.b64decode(L[i+1].strip()))
PY
  )
  [ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
  ( cd "$APFSVM" && rm -rf payload && OLD_DIR=. PUBKEY_FILE=~/.ssh/id_ed25519.pub \
      FREEZER_DIR=${FREEZER_DIR-$HERE/golden/freezer} \
      ROOTRUN_DIR=${ROOTRUN_DIR-$HERE/golden/rootrun} \
      python3 -I "$HERE/skip-setup/mkpayload.py" payload "${GUEST_USER:-mac}" "${GUEST_PASS:-mac}" )
  apfsrun write; grep -E 'MOUNTED|UMOUNT' "$APFSVM/write.log"
}
boot() {  # normal boot after skip, under DMTCP (so it can be saved) on a qcow2 overlay over the
  # now read-only golden disk.img; forwards SSH to 127.0.0.1:10022 and waits for sw_vers
  fs; swap; date +%s > "$WORK/boot.start"
  [ -f $FS/vms/$VM/disk.qcow2 ] || snap overlay
  snap launch
  t0=$(date +%s)
  until timeout 90 "${SSH[@]}" "${GUEST_USER:-mac}"@127.0.0.1 sw_vers 2>/dev/null | grep -q ProductVersion; do
    [ $(( $(date +%s) - t0 )) -lt "${BOOT_TIMEOUT:-3600}" ] || { log "no sw_vers after ${BOOT_TIMEOUT:-3600} s"; return 1; }
    sleep 15; done
  log "sw_vers answered $(( $(date +%s) - t0 )) s after start"
  "${SSH[@]}" "${GUEST_USER:-mac}"@127.0.0.1 'sw_vers; uname -a; id; sysctl hw.ncpu hw.memsize machdep.cpu.brand_string' | tee "$OUT/sw_vers.txt"
}
gsh() { timeout "${GSH_TIMEOUT:-90}" "${SSH[@]}" "${GUEST_USER:-mac}"@127.0.0.1 "$@"; }
tame() {  # demote the first-login hogs in the guest to background QoS until the desktop draws (tools/tame.sh)
  gsh 'cat > /tmp/tame.sh' < "$HERE/tools/tame.sh" &&
  gsh "rm -f /tmp/tame.release; echo '${GUEST_PASS:-mac}' | sudo -S -p '' sh -c 'nohup sh /tmp/tame.sh >/tmp/tame.log 2>&1 </dev/null &'" &&
  log "tame: first-login hogs demoted to background QoS"
}
dockup() { gsh 'pgrep -x Dock && pgrep -x Finder' >/dev/null 2>&1; }
reboot_guest() {  # shutdown(8) over SSH; reims-ctl stop's key/button path took 300 s + power-off at load ~400
  gsh "echo '${GUEST_PASS:-mac}' | sudo -S -p '' shutdown -h now" >/dev/null 2>&1 || true
  for _ in $(seq 1 24); do [ -n "$(vmpid)" ] || break; sleep 10; done
  snap kill
  boot
}
desktop_try() {  # one boot: wait for Dock + Finder, then for the wallpaper on the display
  t0=$(cat "$WORK/boot.start" 2>/dev/null || date +%s)
  # belt and braces for the payload's PowerManagement.plist: a slept reims display never wakes
  GSH_TIMEOUT=300 gsh "echo '${GUEST_PASS:-mac}' | sudo -S -p '' pmset -a displaysleep 0 sleep 0 disksleep 0" || true
  [ -z "${TAME:-}" ] || { GSH_TIMEOUT=300 tame && lever="$lever+tame"; } || log "tame failed to start"
  until dockup; do
    [ $(( $(date +%s) - t0 )) -lt "${DOCK_TIMEOUT:-1200}" ] || { log "no Dock $(( $(date +%s) - t0 )) s after start"; return 1; }
    sleep 15; done
  log "Finder + Dock running $(( $(date +%s) - t0 )) s after start"
  [ -z "${TAME:-}" ] || gsh "touch /tmp/tame.release" || true
  python3 -I "$HERE/tools/waitscreen.py" "$QMP" "$OUT/desktop.png" "${DRAW_TIMEOUT:-600}" 0.5 600 \
    || { log "Dock up but the display never drew the desktop (presents stalled)"; return 1; }
  log "desktop drawn $(( $(date +%s) - t0 )) s after start: $OUT/desktop.png"
}
desktop() {  # up to two boots: the first login's one-time work persists, so a second boot is lighter
  lever=payload
  desktop_try || { log "fallback: reboot once"; lever="$lever+reboot"; reboot_guest && desktop_try; } || return 1
  echo "levers: $lever; desktop $(( $(date +%s) - t0 )) s after the last power-on" | tee "$OUT/levers.txt"
}

shot() { python3 -I "$HERE/tools/qmp.py" $FS/vms/$VM/qmp.sock \
  "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"${1:-$PWD/screen.png}\",\"format\":\"png\",\"device\":\"gfx\",\"head\":0}}"; }

case "${1:-all}" in
  deps|build|ipsw|fs|create|start|setupwait|skip|skipbuild|boot|desktop|tame) "$1" ;;
  snap-deps|snapdeps) snapdeps ;;
  shot) shift; shot "$@" ;;
  pause|resume|restore|list|status|kill|export|import) cmd=$1; shift; fs; snap "$cmd" "$@" ;;
  save) shift; fs; name=${1:?save NAME [--kill]}; if [ "${2:-}" = --kill ]; then snap save "$name"; else snap save "$name" --keep; fi ;;
  all) [ -n "${FROM:-}" ] || rm -f "$OUT/timings.txt"; T0=$(date +%s)
       stage deps; stage build; stage snapdeps; stage ipsw; stage create
       [ -n "${KEEP_IPSW:-}" ] || [ -n "${FROM:-}" ] || rm -f "$WORK"/ipsw/*.ipsw   # 22 GB back; a 65 GB disk needs it
       stage skipbuild   # helper kernel for the offline skip, built after the restore's disk peak
       stage start       # first boot makes the Data volume, resets; reims-ctl restarts it
       stage setupwait   # until Setup Assistant is on screen
       stage skip        # stop, write user/.AppleSetupDone/sshd/autologin/keyboard type offline
       stage boot        # until sw_vers answers over SSH
       stage desktop     # until Finder + Dock + wallpaper are drawn
       printf '%-10s %6d s\n' total $(( $(date +%s) - T0 )) | tee -a "$OUT/timings.txt" ;;
  *) echo "usage: $0 all|deps|build|snap-deps|skipbuild|ipsw|create|start|setupwait|skip|boot|desktop|shot"
     echo "       $0 pause|resume|save NAME [--kill]|restore NAME|list|status|kill|export NAME [DIR]|import FILE..."; exit 2 ;;
esac
