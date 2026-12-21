#!/usr/bin/env bash
# Build the MACL engine QEMU from the patch series in engine/patches/qemu/ (git am in order on
# steelbrain/qemu-reims-vgpu @ the commit in engine/patches/qemu/UPSTREAM) and install it as a new
# reims-ctl QEMU build (qemu/current points at it). scripts/macos27-vps.sh's build stage calls this.
# Requires that `scripts/install-ctl.sh` in $REIMS_SRC has already built the reims-vgpu dist
# (used for --enable-reims-vgpu) and installed reims-ctl.
# usage: engine/build-engine.sh [build|use <id>|list]
set -euo pipefail; shopt -s nullglob
HERE=$(cd "$(dirname "$0")" && pwd); TOP=$(cd "$HERE/.." && pwd)
REIMS_SRC=${REIMS_SRC:-$HOME/macos27/reims-vgpu}
QEMU_SRC=${QEMU_SRC:-$REIMS_SRC/vendor/qemu}
PATCHES=${PATCHES_DIR:-$HERE/patches/qemu}
BUILD=${ENGINE_BUILD:-$HOME/macos27/engine-qemu-build}
DATA=$HOME/.local/share/reims-ctl/qemu
log(){ printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

reims_dist() {
  for d in "${REIMS_DIST:-}" "$HOME/macos27/reims-dist" "$REIMS_SRC/target/dist-vulkan" "$HOME/.cache/reims-ctl/ctl-target/dist-vulkan"; do
    [ -n "$d" ] && [ -f "$d/lib/pkgconfig/reims-vgpu.pc" ] && { echo "$d"; return 0; }
  done
  return 1
}

build() {
  local dist; dist=$(reims_dist) || { log "no reims-vgpu dist (run scripts/install-ctl.sh first)"; exit 1; }
  local up; up=$(awk '{print $2}' "$PATCHES/UPSTREAM")
  local pstamp="$up $(cat "$PATCHES"/*.patch | sha256sum | cut -c1-16)"
  mkdir -p "$BUILD"
  if [ "$(cat "$BUILD/patches.stamp" 2>/dev/null)" != "$pstamp" ]; then
    log "applying engine series ($(ls "$PATCHES"/*.patch | wc -l) patches on $up) in $QEMU_SRC"
    git -C "$QEMU_SRC" checkout -q -f -B macl "$up"
    git -C "$QEMU_SRC" clean -q -fd
    for p in "$PATCHES"/*.patch; do
      git -C "$QEMU_SRC" am -q "$p" || { log "git am failed: $p"; exit 1; }
    done
    printf '%s' "$pstamp" > "$BUILD/patches.stamp"
    rm -f "$BUILD/source.stamp"
  fi
  local sha; sha=$(git -C "$QEMU_SRC" rev-parse --short=10 HEAD)
  local id="macl-$sha-$(date +%Y%m%d-%H%M%S)"
  local st="$BUILD/source.stamp" stamp="$sha $(stat -c %Y-%s "$dist/lib/libreims_vgpu.a")"
  if [ ! -f "$BUILD/build.ninja" ] || [ "$(cat "$st" 2>/dev/null)" != "$stamp" ]; then
    log "configuring engine QEMU $sha"
    ( cd "$BUILD" && PKG_CONFIG_PATH="$dist/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" \
      "$QEMU_SRC/configure" --prefix=/reims-ctl-qemu \
        --target-list="x86_64-softmmu,aarch64-softmmu" --enable-kvm --disable-sdl --enable-gtk \
        --enable-slirp --enable-libusb --enable-spice --enable-gnutls --enable-zstd --disable-vnc-jpeg \
        --enable-reims-vgpu --disable-docs --disable-tests --disable-werror \
        --disable-containers --container-command=no >configure.log 2>&1 ) || { tail -30 "$BUILD/configure.log"; exit 1; }
    printf '%s' "$stamp" > "$st"
  fi
  log "building engine QEMU $sha"
  ninja -C "$BUILD" >"$BUILD/build.log" 2>&1 || { tail -30 "$BUILD/build.log"; exit 1; }
  local stage="$BUILD/stage"; rm -rf "$stage"
  DESTDIR="$stage" ninja -C "$BUILD" install >/dev/null
  [ -x "$dist/bin/reims-vgpu-compile" ] && cp "$dist/bin/reims-vgpu-compile" "$stage/reims-ctl-qemu/bin/"
  local b="$stage/reims-ctl-qemu/bin/qemu-system-aarch64"
  [ -x "$b" ] && "$b" -device help 2>/dev/null | grep -q '"reims-graphics-pci"' || { log "engine QEMU lacks reims-graphics-pci"; exit 1; }
  "$b" --version | head -1
  log "engine QEMU ok: $id ($(git -C "$QEMU_SRC" log -1 --format='%h %s' | cut -c1-120))"
  mkdir -p "$DATA"; mv "$stage/reims-ctl-qemu" "$DATA/$id"; rm -rf "$stage"
  echo "$id" > "$DATA/.last-engine-id"
  use "$id"
}

use() {
  local id=$1; [ -d "$DATA/$id" ] || { log "no QEMU build $id; have: $(ls "$DATA" | tr '\n' ' ')"; exit 1; }
  ln -sfn "$id" "$DATA/current"; log "qemu/current -> $(readlink "$DATA/current")"
}
list() { for d in "$DATA"/*/; do printf '%-40s %s\n' "$(basename "$d")" "$([ "$(readlink "$DATA/current")" = "$(basename "$d")" ] && echo '<- current')"; done; }
case "${1:-build}" in
  build) build ;;
  use) shift; use "$@" ;;
  list) list ;;
  *) echo "usage: $0 [build|use <id>|list]"; exit 2 ;;
esac
