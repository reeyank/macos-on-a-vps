#!/bin/bash
# One-time setup on a fresh machine: deps, QEMU checkout + the engine series (git am), build, test guest.
set -euo pipefail
. "$(dirname "$0")/env.sh"
sudo apt-get update -qq >/dev/null 2>&1 || true
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libglib2.0-dev libpixman-1-dev libslirp-dev \
  meson ninja-build python3-venv flex bison gcc-aarch64-linux-gnu libc6-dev-arm64-cross zlib1g-dev \
  libfdt-dev device-tree-compiler bc cpio >/dev/null
mkdir -p "$MACL_WORK"
if [ ! -d "$QEMU_SRC/.git" ]; then
  git clone -q "$QEMU_UPSTREAM" "$QEMU_SRC"
fi
cd "$QEMU_SRC"
if git rev-parse -q --verify macl >/dev/null; then
  echo "branch 'macl' exists; leaving it as is"
else
  git checkout -q -b macl "$QEMU_BASE"
  git am -q "$PATCHES"/*.patch
fi
mkdir -p build && cd build
[ -f build.ninja ] || ../configure --target-list=aarch64-softmmu,aarch64-linux-user --disable-docs \
  --disable-werror --enable-slirp --disable-gtk --disable-sdl --disable-vnc --disable-opengl \
  --disable-virglrenderer >/dev/null
ninja qemu-system-aarch64 qemu-aarch64 | tail -1
"$(dirname "$0")/../tests/guest/build.sh"
echo "setup done: $QEMU_SRC on branch macl at $(git -C "$QEMU_SRC" rev-parse --short HEAD)"
