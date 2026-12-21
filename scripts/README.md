# scripts/

The operational toolkit. Start with [docs/getting-started.md](../docs/getting-started.md).

| Path | What |
|---|---|
| `macos27-vps.sh` | One command from a fresh Ubuntu 24.04 box to a macOS 27 desktop (`all`), each stage on its own, and `pause`/`resume`/`save`/`restore`/`list`/`status`/`kill`/`export`/`import`/`shot`. With no argument it runs `all`; an unknown argument prints usage. |
| `skip-setup/` | Offline Setup Assistant skip: `mkpayload.py` builds the payload (user, `.AppleSetupDone`, sshd, auto-login, keyboard type, power settings, loginwindow version stamps), `init` is the helper VM's init that writes it into the APFS Data volume. |
| `snap/` | `vmsnap.sh` (DMTCP launch / save / restore / pack / unpack), `resume.sh` (boot-from-saved-desktop flow), time-namespace helpers and toy tests for each DMTCP fix. [README](snap/README.md). |
| `golden/` | `mkgold.sh` builds a settled golden desktop disk (static wallpaper, freezer, root-runner, wallpaper kick) for benches and resume. |
| `golden/freezer/` | Root LaunchDaemon that SIGSTOPs non-essential daemons — a small early set from boot, the rest once Dock and Finder run. |
| `hle/` | HLE tables for macOS 27.3 (addresses only; generate signatures from your guest with `tools/hle-sig.sh`). |
| `tools/` | `qemu-flags.sh` (QEMU env and flags for every boot), `qmp.py`, `waitscreen.py`, `shotloop.sh`, `ipswtrim.py`, `tame.sh`, `kc-patch.py`/`kcxref.py` (Ambrosia kernel patches: SIP off, fixed shared-cache slide), `qemu-wrap.sh`, `groot.sh`, `kick-eventfds.py`, `sshwait.sh`. |
| `patches/` | `UPSTREAM` (pinned reims-vgpu and qemu-reims-vgpu commits), the reims-vgpu kernel-floor patch, and `dmtcp/` (six DMTCP patches + their pinned base). The QEMU series lives in [`../engine/patches/qemu/`](../engine/patches/qemu/). |

Paths assume `WORK=~/macos27`, the VM at `/vmfs/vms/mac`, golden disks under `/vmfs/gold`, saves under `/vmfs/snaps`.
