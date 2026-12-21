# Save and restore a live macOS desktop

A MacBook doesn't cold-boot when you open the lid; it resumes. On a VPS, the equivalent is: boot once, let the desktop settle, save it, and from then on **restore instead of boot**.

| | Result (4 vCPU / 16 GB, cold page cache, medians of 3) |
|---|---|
| Restore → QEMU running | **2.73 s** |
| Restore → first new frame on screen | **6.28 s** |
| Restore → SSH answers | **16.1 s** |
| Save size / checkpoint time | **9.3 GB / 25 s** |
| Cold boot on the same box, for comparison | ~4 min |
| Guest clock across the save | continuous |
| Restore on a different host | works (same CPU features, Mesa build and paths); 22.9 s to running from a 5.3 GB `tar.zst` in an earlier, eager version |

![Calculator opened on a lazily restored desktop](assets/calculator-after-restore.jpg)

## Why QEMU's own snapshots don't work here

- `migrate` fails at setup: *"reims-vgpu: snapshot refused: the guest holds 261 GPU object(s) and registered IOSurface pages, and this build records none of them"*. The guest's GPU addresses are lavapipe host pointers, and nothing can recreate those objects at the same addresses.
- `savevm` fails even earlier: the writable pflash doesn't support snapshots.
- A save taken *before* WindowServer starts works (814 MB, 9 s restore) but only skips ~30 s of boot.

## The trick: checkpoint the process, not the VM

On a GPU-less host, "the GPU" is plain memory inside the QEMU process: Vulkan objects, LLVM-compiled shader code, shared-memory rings. So we checkpoint the entire process with [DMTCP](https://github.com/dmtcp/dmtcp), and everything comes back at the same virtual addresses — every GPU address the guest holds stays valid. Six patches to DMTCP made that work ([`scripts/patches/dmtcp/`](../scripts/patches/dmtcp/)):

| Patch | What and why |
|---|---|
| 0001 memfd + fcntl64 + NAT sockets | Guest RAM and GPU shared memory are memfds: save each once as a sparse file and map it back at every address (without it a restore needs >16 GB). Wrap `fcntl64`, or reims-vgpu's duplicated doorbell eventfds come back as separate eventfds and the guest's GPU rings freeze. Restore outside TCP connections as quiet sockets, or slirp spins on HUP and starves the vCPUs. |
| 0002 lazy memfd restore | Map memfds empty, register them with userfaultfd, and serve faults from the saved copy while a helper fills the rest in the background. The desktop is live before its ~6.8 GB of RAM is read. |
| 0003 lazy image | Large private anonymous areas of the process image are mapped from the image and fault in on touch. |
| 0004 timer thread ids | The engine creates one host timer per vCPU thread; DMTCP recorded real thread ids, so every restore asserted. |
| 0005, 0006 faster fill | Fill through the page cache; three parallel helpers and a 64 KiB fault window: 6.76 GB in 14–19 s. |

Plus a **time namespace** ([`scripts/snap/timens-exec.c`](../scripts/snap/timens-exec.c)) so QEMU's monotonic clocks continue from the save on any host, and a **qcow2 overlay** over a read-only golden disk so a save carries only the guest's changes.

## Using it

From the main script (wrappers around [`scripts/snap/vmsnap.sh`](../scripts/snap/vmsnap.sh)):

```bash
./scripts/macos27-vps.sh save work [--kill]
./scripts/macos27-vps.sh restore work
./scripts/macos27-vps.sh export work     # + base-<id>.tar.zst once per golden disk
./scripts/macos27-vps.sh import base-*.tar.zst work.tar.zst
```

The "resume instead of boot" flow, with timings, is [`scripts/snap/resume.sh`](../scripts/snap/resume.sh):

```bash
scripts/golden/mkgold.sh            # once: build a settled golden desktop disk at /vmfs/gold/desk.img
scripts/snap/resume.sh make desk    # boot the golden disk on the engine, settle, turn off the lock screen, save
scripts/snap/resume.sh up desk      # restore; falls back to a cold boot if there is no save
bench/resume.py TAG desk            # measure running / first frame / ssh / Calculator
```

`make` refuses to save a locked screen (a restored lock screen started the video wallpaper decoder at 150% CPU), and turns on the menu-bar seconds clock so a new frame is visible immediately after a restore.

## Limits and gotchas

- **Host-specific.** lavapipe's and the translator's generated code is host machine code: the target host needs the same CPU features, the same Mesa build, the same user and paths.
- **DMTCP lives inside the save.** A DMTCP fix only applies to saves made under the fixed build; re-run `resume.sh make` (~13 min).
- **Time-to-responsive is the weak spot.** The first new frame is at ~6 s, but opening Calculator right after a lazy restore took ~24–33 s (first launch) — that's guest CPU work, not restore cost.
- **Memory.** On a 16 GB host, restore needs swap and `vm.overcommit_memory=1` (an eager restore without them crashed a vCPU ~25 s later). `resume.sh` sets both; `vm.unprivileged_userfaultfd=1` enables the lazy path.
- More detail in [`scripts/snap/README.md`](../scripts/snap/README.md).
