# Sandbox-style pause/resume and save/restore of a running macOS 27 VM

`vmsnap.sh` saves a running QEMU vmapple + reims-vgpu + lavapipe VM to files, kills it, and
brings it back in a fresh process on this host or on another x86 host, to the same desktop with
the same apps open.

## Why a process checkpoint, not QEMU migration
QEMU's own `migrate` saves guest RAM and device state, but reims-vgpu refuses it once WindowServer
runs: the guest holds hundreds of GPU objects (buffers, textures, pipelines, IOSurfaces) whose GPU
addresses are lavapipe host pointers, and reims-vgpu cannot remake them at those addresses
(upstream removed its record/replay log in 52bdbb059 for that reason). On lavapipe, though, the
"GPU" is plain process memory. So the whole QEMU process is checkpointed: guest RAM, devices,
reims-vgpu, metal2vulkan's runtime, lavapipe's objects and LLVM's JIT code all come back at the
same addresses, and every GPU address the guest holds stays valid.

- **DMTCP** (userspace, no kernel support needed): CRIU is out on hosts with
  `CONFIG_CHECKPOINT_RESTORE=n` (no kcmp), which is what the cloud VMs we used run.
  `patches/dmtcp/dmtcp-0001-*.patch` adds memfd support: memfd fds are tracked
  (`memfd_create` wrapper), each memfd (guest RAM, reims' and lavapipe's shared memory) is saved
  once as a sparse file beside the image, and is recreated and mapped back at every address on
  restart. Without it DMTCP keeps one copy per mapping and a desktop restore needs >16 GB.
- **Time namespace** (`timens-exec.c`): QEMU runs in its own time namespace; a restore sets
  CLOCK_MONOTONIC/BOOTTIME offsets so its clocks continue from the save, whatever the new host's
  uptime is. (QEMU's virtual clock is frozen by `stop` anyway; this keeps realtime timers, reims'
  and lavapipe's waits sane.)
- **Disk**: the guest writes into `disk.qcow2`, a qcow2 overlay over the read-only golden
  `disk.img`. A save takes a reflink of the overlay; another host needs `disk.img` once.
- **aes/rtc vmstate** (`engine/patches/qemu/0008-*`): also added, for plain QEMU migration/savevm.

## Use
    snap/vmsnap.sh overlay            # once, VM stopped: golden disk.img + disk.qcow2 overlay
    snap/vmsnap.sh launch             # boot the VM under DMTCP in a time namespace
    snap/vmsnap.sh pause / resume     # in-process: QMP stop/cont + renice (0 host CPU while paused)
    snap/vmsnap.sh save NAME [--keep] # checkpoint to /vmfs/snaps/NAME, kill QEMU unless --keep
    snap/vmsnap.sh restore NAME       # fresh process from the save, guest continues
    snap/vmsnap.sh pack NAME          # one .tar.zst for another host (sparse-aware)
    snap/vmsnap.sh unpack FILE        # on the other host, then `restore NAME`

Another host needs: the same paths (`/vmfs/vms/mac/disk.img` golden disk, `config.cpio`,
`~/.local/share/reims-ctl` QEMU/firmware, `~/macos27/dmtcp-inst`, `~/macos27/snapbin`),
the same Mesa (kisak 26.3.2) and an x86-64 CPU with the same features (LLVM's JIT code and TCG's
generated code are host code; AVX-512 here).

Build DMTCP: clone https://github.com/dmtcp/dmtcp at the commit in patches/dmtcp/UPSTREAM, apply
the patches in order (0001-0006), `./configure --prefix=$HOME/macos27/dmtcp-inst && make -j && make install`.

## DMTCP fixes this needed (patches/dmtcp/dmtcp-0001-*.patch)
- **memfd**: tracked, saved once each as a sparse file, recreated and mapped back at every
  address; on restart four forked loaders read the copy's data extents with O_DIRECT, side by side.
- **fcntl64**: glibc >= 2.28 code calls `fcntl64`, which DMTCP did not wrap, so reims-vgpu's
  `fcntl(F_DUPFD_CLOEXEC)` copies of its rings' doorbell eventfds came back from a restart as
  eventfds of their own. The guest's doorbell writes then reached no reader: WindowServer sat in
  `-[RgfxCmdBuffer commitAndWaitUntilSubmitted]` forever and the screen froze ~0-60 s after a
  restore while SSH still answered. `tests/eventfd-dup-fcntl64.c` shows it (stock DMTCP: the copy
  no longer aliases after restart; patched: it does).
- **NAT sockets**: a TCP connection to the outside (slirp's) comes back as a quiet socketpair end
  instead of a dead one: QEMU's slirp spun on the dead one's HUP and starved the vCPUs.

## Gotchas
- Save from a VM launched with the patched DMTCP: an image taken under the old one carries the
  split doorbells, which no restore can mend (`tools/kick-eventfds.py` nudges such a VM along).
- `reims-vgpu-compile` must sit beside `mtcp_restart` (a symlink in dmtcp-inst/bin): reims finds
  its compile helper beside `current_exe()`, which is mtcp_restart after a restore.
- Without reims-ctl (it lived in /usr/local/cargo), `launch` reuses the saved launch-dmtcp.sh.
- A cold host needs QEMU's runtime libraries only for `launch`, not for `restore`
  (libspice-server1 libslirp0 libfdt1 libpipewire-0.3-0t64).

## Fast "boot" from a saved desktop (resume, `resume.sh`)
A MacBook resumes from sleep; the equivalent here is a save of a booted, settled desktop brought back in a
fresh QEMU process. `snap/resume.sh`:
- `make [NAME]` boots the golden disk (`GOLD`, default `/vmfs/gold/desk.img`) under DMTCP on the engine
  (`ENGINE=1` -> `QEMU_MACL=1`), waits for SSH and Dock+Finder, turns the lock screen off
  (`sysadminctl -screenLock off`, `idleTime 0`; a locked guest is refused at save time), turns on the menu
  bar's seconds clock (a new frame is visible at once after a restore), lets the guest settle
  (`SETTLE_MAX`, `SETTLE_CORES`; vCPU cores counted from the live QEMU threads), `PROBE=1` runs QEMU's own
  `migrate`/`savevm` first and logs the refusal, then `save NAME`.
- `up [NAME]` restores it (`restore` timings; lazy RAM), or cold-boots (`bench/vmboot.sh`) when there is no save.
- `cost [NAME]` prints the save's parts; `probe [OUT]` is the QEMU migrate/savevm refusal probe.

Measured (4 vCPU EPYC / 16 GB, engine QEMU at an earlier (210-patch) state of the engine series, golden disk built on the engine,
medians of 3, cold page cache each run, `bench/resume.py TAG desk`):
| | lazy (DMTCP 0002-0006) | eager (save-restore loader) |
|---|---|---|
| QEMU running (`restore` returned) | 3.43 s | 12.67 s |
| first new frame (menu bar clock) | 6.69 s | 13.90 s |
| ssh answers | 19.06 s | 15.56 s |
| guest RAM copy filled (6.76 GB) | 14-19 s, 3 helpers | 10-12 s before running |
A save is 9.8 GB on disk (13 GB apparent): 2.7 GB process image + 6.4 GB sparse memfd copies (guest RAM
and the GPU's shared memory) + 155 MB qcow2 overlay + 32 MB aux; `make`'s checkpoint takes ~50 s.
Calculator after a lazy restore (manual check, 1 run): window on screen ~24 s after `open`.

### What blocks QEMU's own migration at the desktop (probe on the running desktop)
- `migrate` to file fails at migration setup: `reims-vgpu: snapshot refused: the guest holds 261 GPU
  object(s) and registered IOSurface pages, and this build records none of them, so no load could make
  them again` (`rvg_graphics_device_snapshot_check`). reims-vgpu's snapshot codec can save pool pieces,
  Private blocks and device state, but object record/replay was removed upstream (52bdbb059, metal2vulkan
  98329295da: no card reports `bufferDeviceAddressCaptureReplay`), and object GPU addresses are lavapipe
  host pointers.
- HMP `savevm` fails earlier: `Device 'pflash0' is writable but does not support snapshots`.
A native save needs address replay in metal2vulkan/lavapipe (imported memory at fixed host addresses) and
library recreation from keys; DMTCP sidesteps device migration because on lavapipe the GPU is process memory.

### DMTCP patches for the engine (`patches/dmtcp` 0002-0006, on top of 0001; base as in `UPSTREAM`)
- 0002 lazy memfd restore: new memfds mapped empty, registered with userfaultfd (missing, shmem); a raw-fork
  helper serves faults from the copy and fills the rest in the background, then closes the uffd. A file
  `eager` beside the copies, or no userfaultfd (sysctl `vm.unprivileged_userfaultfd=1`), uses 0001's eager loaders.
- 0003 large private anonymous areas of the process image are mapped `MAP_PRIVATE` from the image and fault
  in on touch (DMTCP's own `--enable-fast-restart` crashes: it maps zero-page headers and desyncs the image).
- 0004 SIGEV_THREAD_ID timers recorded with the virtual tid and translated at restart. The engine creates a
  host timer per vCPU (`system/cpus.c`), which made every restore assert in DMTCP's timer plugin.
- 0005 the fill reads through the page cache (O_DIRECT single stream was ~130 MB/s).
- 0006 three parallel helpers and a 64 KiB fault window: 6.76 GB in 14-19 s (one O_DIRECT helper: 51 s cold).
**DMTCP's own code is checkpointed in the save's process image**: a DMTCP change only affects restores of
saves made (launched) under that build — re-save with `resume.sh make` (~13 min) to pick one up.
Gotchas: the engine's vCPU segfaulted ~25 s after an eager restore when an allocation hit
`__vm_enough_memory` (no swap, overcommit heuristic); `resume.sh` now makes the 6 GB swapfile and sets
`vm.overcommit_memory=1`. A box sleep drops the `/vmfs` loop mount (files intact): `resume.sh` remounts it.
