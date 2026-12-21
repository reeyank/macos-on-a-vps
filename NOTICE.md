# Notices and licences

| Path | Licence | Why |
|---|---|---|
| `scripts/`, `bench/`, `engine/tests/`, `engine/scripts/`, `engine/build-engine.sh`, `docs/` | MIT ([LICENSE](LICENSE)) | Original work of this project. |
| `engine/patches/qemu/*.patch` | GPL-2.0-or-later | Modifications to QEMU (via steelbrain/qemu-reims-vgpu). Applying them produces a derivative of QEMU, which is GPL-2.0. |
| `scripts/patches/dmtcp/*.patch` | LGPL-3.0 (DMTCP's licence) | Modifications to DMTCP. |
| `scripts/patches/reims-vgpu-allow-old-kernel.patch` | reims-vgpu's licence | A one-line change to steelbrain/reims-vgpu. |
| `docs/assets/*.jpg` | Screenshots | Screenshots of macOS UI, included for documentation. macOS is © Apple Inc. |

## No Apple software

This repository contains no Apple software: no IPSW, firmware, kernelcache, dyld shared cache, disk image or Apple binary. `scripts/macos27-vps.sh` downloads macOS from Apple's public update servers at run time, and the Apple TSS signing step of the restore is performed by reims-ctl against Apple's servers.

`scripts/hle/*.hle` lists the addresses of a few C library routines in macOS 27.3's dyld shared cache (offsets, not code). The byte signatures the engine can check are not included; generate them from your own guest with `scripts/tools/hle-sig.sh`.

## Upstream projects (not vendored)

- QEMU — https://www.qemu.org (GPL-2.0)
- steelbrain/qemu-reims-vgpu, reims-vgpu, Ambrosia, metal2vulkan — https://github.com/steelbrain
- DMTCP — https://github.com/dmtcp/dmtcp
- Mesa (lavapipe) — https://mesa3d.org, via the kisak-mesa PPA

macOS, Metal and Apple Silicon are trademarks of Apple Inc. This project is not affiliated with or endorsed by Apple.
