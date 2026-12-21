# Getting started

> [!WARNING]
> Running macOS on non-Apple hardware is outside Apple's licence. Nothing Apple-owned is in this repo; the script downloads macOS from Apple at run time. Research use only.

## Host

| | Tested |
|---|---|
| OS | Ubuntu 24.04 x86-64, fresh |
| CPU | 4 vCPU with AVX2 (we used AMD EPYC Zen 4 with AVX-512) |
| RAM | 16 GB |
| Disk | 65 GB (peaks ~60 GB during the restore, settles ~45 GB) |
| Access | passwordless `sudo`, outbound HTTPS to Apple's CDN and TSS, GitHub, kernel.org and the Launchpad PPA |
| Not needed | `/dev/kvm`, a GPU, udmabuf, host kernel modules |

The script creates a loop-mounted XFS filesystem at `/vmfs` (reflink copies make disk clones free) and a 6 GB `/swapfile`.

## One command

```bash
git clone https://github.com/reeyank/macos-on-a-vps && cd macos-on-a-vps
./scripts/macos27-vps.sh all
```

It downloads the current macOS IPSW from Apple, installs it into a VM disk, skips Setup Assistant offline, boots and logs in, and ends with:

- `~/macos27/out/desktop.png` — the desktop
- `~/macos27/out/sw_vers.txt` — `sw_vers`, `uname`, CPU count and memory, read over SSH from the guest
- `~/macos27/out/timings.txt` — wall time per stage

Run it detached (`tmux`, `nohup`) on a remote box; it takes about an hour. If a stage fails, fix the cause and resume with `FROM=<stage> ./scripts/macos27-vps.sh all`.

### Stages

`./scripts/macos27-vps.sh <stage>` runs one stage on its own.

| Stage | What it does | Time in our clean run |
|---|---|---|
| `deps` | apt packages + Mesa 26.3 lavapipe from the kisak-mesa PPA (Ubuntu's Mesa 25.2.8 hung WindowServer's first shader) | 13–33 s |
| `build` | reims-vgpu at the pinned commit (+ a kernel-floor patch), reims-ctl, then our QEMU: the engine series git-am'ed onto qemu-reims-vgpu and installed as reims-ctl's `qemu/current` (`engine/build-engine.sh`) | ~13 min for the TCG-only build we timed; the published build compiles QEMU twice (untimed) |
| `snapdeps` | DMTCP at a pinned commit + our six patches, time-namespace helpers | ~1 min |
| `ipsw` | Apple's current UniversalMac IPSW (~26 GB), with holes punched over members no VM restore reads | ~1 min |
| `create` | XFS loop FS at `/vmfs`, restore into a VM disk (Apple TSS signing by reims-ctl); the IPSW is then deleted | ~3.5 min |
| `skipbuild` | a throwaway Linux 6.12 + linux-apfs-rw helper VM for the offline Setup Assistant skip | ~5.5 min |
| `start` | first boot creates the Data volume and resets | ~4 min |
| `setupwait` | waits until Setup Assistant is drawn | ~9 min |
| `skip` | stops the VM and writes, offline: a local admin user, `.AppleSetupDone`, sshd, auto-login, keyboard type, no display/system sleep, loginwindow version stamps, a static wallpaper path, and the "freezer" + root-runner LaunchDaemons (`scripts/golden/`) | <1 min |
| `boot` | freezes the disk as a read-only golden image with a qcow2 overlay, launches QEMU under DMTCP in its own time namespace, waits for `sw_vers` over SSH | ~3–7 min |
| `desktop` | `pmset` sleep off, waits for Dock + Finder + a drawn wallpaper, screenshots; reboots once if stalled | ~7–8 min |

![Setup Assistant on the first boot, before the offline skip](assets/setup-assistant.jpg)

### Environment knobs

| Variable | Default | Meaning |
|---|---|---|
| `WORK` | `~/macos27` | working directory (sources, builds, outputs) |
| `VM` | `mac` | VM name under `/vmfs/vms/` |
| `CPUS` / `MEM` / `RES` | `4` / `8G` / `1280x800` | guest vCPUs, memory, display |
| `IPSW_URL` | Apple's current macOS IPSW | pin a specific IPSW |
| `KEEP_IPSW=1` | off | keep the IPSW after the restore |
| `GUEST_USER` / `GUEST_PASS` | `mac` / `mac` | guest account |
| `FREEZER_DIR`, `ROOTRUN_DIR` | `scripts/golden/freezer`, `scripts/golden/rootrun` | payload extras; set to empty to leave them out |
| `TAME=1` | off | old first-login tamer; not needed since the loginwindow stamps |
| `FAST_IND=0` | on | turn off one TCG speed-up |
| `QEMU_EXTRA` | – | extra raw QEMU args |
| `QEMU_MACL=1` | off | run the CPU on the MACL engine (see below) |
| `QEMU_ENV_EXTRA` | – | more `K=V` env for QEMU, e.g. `QEMU_MACL_T2=1` |
| `FROM=<stage>` | – | resume `all` at a stage |
| `OUT` | `$WORK/out` | where screenshots and timings go |

QEMU flags for every boot live in [`scripts/tools/qemu-flags.sh`](../scripts/tools/qemu-flags.sh).

## Using the Mac

```bash
ssh -p 10022 mac@127.0.0.1            # your ~/.ssh/id_ed25519 is already authorized
./scripts/macos27-vps.sh shot ~/now.png
./scripts/tools/shotloop.sh            # repeated screenshots, a poor man's live view
```

The display is headless; QMP `screendump` is the window into it. Input can be sent over QMP (the bench harness does this for window drags).

## Running on the MACL engine

The `build` stage installs a QEMU that contains the engine, but the engine is **off unless `QEMU_MACL=1`** is in the environment; without it you get TCG with our TCG speed-up patches. To boot on the engine:

```bash
./scripts/macos27-vps.sh kill
QEMU_MACL=1 ./scripts/macos27-vps.sh boot
QEMU_MACL=1 ./scripts/macos27-vps.sh desktop
```

Useful extras (passed through `QEMU_ENV_EXTRA`, or exported for `bench/`): `QEMU_MACL_STATS=30` prints tier coverage and the most-executed declined instructions every 30 s into the VM's `qemu.log`; `QEMU_MACL_T2=1` turns on the tier-2 loop recompiler. See [engine.md](engine.md).

## Save, restore, move

```bash
./scripts/macos27-vps.sh pause | resume     # freeze in place, 0 host CPU while paused
./scripts/macos27-vps.sh save work          # checkpoint to /vmfs/snaps/work (keeps running; --kill to stop)
./scripts/macos27-vps.sh kill
./scripts/macos27-vps.sh restore work       # fresh QEMU process, same desktop, same open apps
./scripts/macos27-vps.sh list
./scripts/macos27-vps.sh export work        # ~/macos27/exports/work.tar.zst + a one-time base-<id>.tar.zst
# on another box (same CPU features, same user/home path):
./scripts/macos27-vps.sh deps && ./scripts/macos27-vps.sh snap-deps
./scripts/macos27-vps.sh import base-*.tar.zst work.tar.zst && ./scripts/macos27-vps.sh restore work
```

A save is ~9–10 GB. `save` refuses to start without room on `/`. For the "boot from a saved, settled desktop" flow with timings (`scripts/snap/resume.sh make|up`) and the golden-disk builder it uses, see [save-restore.md](save-restore.md).

## What has been verified

We want to be precise about this, because the scripts moved while we worked.

| Path | Status |
|---|---|
| `all` on a fresh Ubuntu 24.04 box, TCG build, before save/restore | **Verified clean-room**: 47.9 min to a drawn desktop, nobody touching it (third fresh machine; two earlier runs found and fixed bugs). |
| `all` with save/restore integrated (DMTCP boot, overlay) | **Verified clean-room** to the desktop: 53.2 min. |
| `save`/`restore`/`export`/`import` commands of the script | Underlying `snap/vmsnap.sh` verified by hand on two hosts (restore to live input in 23.6 s / 29.9 s). The script wrappers themselves were **not** exercised end to end. |
| Engine build inside `build`, lazy-restore DMTCP patches, `resume.sh`, golden disk, bench harness | Used for all engine and resume measurements on our bench machines; **the full `all` has not been re-run from scratch with them**. |
| Changes made for publication | Paths reorganised into `scripts/`, `engine/`, `bench/`; default guest user renamed to `mac`; internal notes scrubbed from comments. Checked with `bash -n`, `py_compile`, and by applying every patch series to its pinned upstream; **not re-run on a VM**. |
| macOS builds other than 27.3 (26C62) | Untested. |

If something breaks, `FROM=<stage>` resumes, each stage logs under `~/macos27`, and the VM's own logs are in `/vmfs/vms/mac/logs/`.
