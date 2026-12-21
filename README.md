<div align="center">

# macOS on a VPS

**How far can Apple's arm64 macOS 27 get on a cheap x86 Linux VPS — 4 vCPUs, 16 GB, no KVM, no GPU, no Apple hardware?**

*A two-day research project. Further than we expected; not as far as a MacBook.*

![macOS 27.3 desktop running on a 4 vCPU / 16 GB x86-64 Linux VM with no KVM and no GPU](docs/assets/desktop.jpg)

<sub>macOS 27.3 (26C62), Apple's shipped arm64 build, kernel included, drawn by a CPU-only Vulkan driver on a rented-class x86 box. Reached from a fresh Ubuntu 24.04 machine with one command.</sub>

</div>

---

## The question

macOS 27 ships for Apple Silicon only. There is no x86 build, and the usual "Hackintosh in a VM" routes stop at macOS 26. So we asked a deliberately unreasonable question: **can the real, unmodified arm64 macOS 27 run on the cheapest kind of Linux server you can rent** — a generic x86-64 VPS with 4 vCPUs, 16 GB of RAM, no hardware virtualization, no GPU and no Apple hardware anywhere in the loop? And if it boots, **how close to "smooth" can we push it?**

We gave ourselves two rules:

- **Pure guest.** Apple's arm64 macOS 27 as shipped, arm64 XNU kernel included. No Intel kernel, no recompiled userland, no hybrid tricks.
- **Boring host.** Intel or AMD x86-64, the box you get from any VPS provider. Every number in this repo was measured on 4 vCPUs / 16 GB.

## What we got

- ✅ **It boots to a usable desktop.** One command takes a fresh Ubuntu 24.04 VM to a logged-in macOS 27.3 desktop in **47.9 minutes, unattended** (download, restore, setup skip, first boot included).
- ✅ **We built our own CPU translator for it.** *MACL* is an arm64 → x86-64 compiler tier that lives inside QEMU's system emulator, replaces TCG block by block, and boots Apple's XNU kernel and macOS userland **1.78× faster than stock-path TCG**.
- ✅ **A running desktop can be saved and brought back in seconds.** The whole QEMU process — guest RAM, devices *and* the software GPU — is checkpointed and lazily restored: **QEMU running in 2.7 s, a new frame on screen in 6.3 s**, portable to another host.
- ❌ **It is not MacBook-smooth.** Apps take tens of seconds to open and a dragged window moves at ~8 frames per second. We explain exactly where the time goes and why 60 fps is out of reach on a CPU-only box.

## Results

Medians on a 4 vCPU (AMD EPYC) / 16 GB x86-64 VM with no KVM and no GPU. "TCG" is QEMU's stock translator with our TCG speed-up patches; "engine" is the MACL tier.

| Metric | TCG (patched) | **MACL engine** | Speed-up | Typical Apple Silicon MacBook* |
|---|---|---|---|---|
| Cold boot to desktop | 413.0 s | **231.9 s** | 1.78× | ~20–25 s |
| Cold boot (second set, launch bench) | 312.0 s | **252.3 s** | 1.24× | |
| Calculator, cold launch | 52.1 s | **34.2 s** | 1.52× | ~1.5 s |
| Calculator, warm relaunch | 32.7 s | **24.3 s** | 1.35× | <1 s |
| Finder window drag | ~5–6 frames/s | **8.0 frames/s** | ~1.5× | 60 frames/s |
| Resume a saved desktop → QEMU running | | **2.73 s** | | |
| Resume a saved desktop → first new frame | | **6.28 s** | | (wake from sleep) |
| Resume a saved desktop → SSH answers | | **16.1 s** | | |
| Fresh box → desktop, one command | 47.9 min | | | |

<sub>* MacBook column is a reference point, not something we measured. Gap to a MacBook: roughly **10× on boot, 20× on app launch, 7× on drag frame rate**. Full methodology, run-by-run tables and caveats: [docs/benchmarks.md](docs/benchmarks.md).</sub>

![Calculator open on a desktop that was restored from a saved checkpoint](docs/assets/calculator-after-restore.jpg)

<sub>A desktop restored lazily from a 9.3 GB checkpoint, then Calculator opened.</sub>

## How it works

```mermaid
flowchart TB
    subgraph Guest["Guest: Apple macOS 27.3 (arm64, unmodified)"]
        apps["Apps · WindowServer · launchd"]
        xnu["XNU arm64 kernel + Ambrosia firmware"]
        apps --> xnu
    end
    subgraph QEMU["QEMU (steelbrain/qemu-reims-vgpu) — one Linux process"]
        direction TB
        vmapple["vmapple machine model + devices"]
        cpu["CPU: MACL tier (arm64 → x86-64)<br/>falls back to TCG per block"]
        gpu["reims-vgpu paravirtual GPU<br/>Metal → metal2vulkan → Vulkan"]
    end
    lvp["Mesa lavapipe<br/>(Vulkan on the CPU)"]
    dmtcp["Patched DMTCP<br/>checkpoint / lazy restore of the whole process"]
    host["Generic x86-64 Linux VPS<br/>4 vCPU · 16 GB · no KVM · no GPU"]
    xnu --> vmapple
    xnu --> cpu
    apps --> gpu
    gpu --> lvp
    QEMU -.-> dmtcp
    lvp --> host
    cpu --> host
```

Read more: [architecture](docs/architecture.md) · [the engine](docs/engine.md) · [save & restore](docs/save-restore.md) · [graphics](docs/graphics.md)

## What's new here, and what isn't

We checked prior art carefully before claiming anything ([docs/prior-art.md](docs/prior-art.md)).

**Genuinely new, as far as we can find:**

1. **A custom arm64 → x86-64 direct translation tier inside QEMU *system* mode** that replaces TCG per translation block, keeps TCG as a fallback *and* as a differential-testing oracle, and boots Apple's shipped arm64 XNU + macOS 27. The idea of a third engine in QEMU has been proposed (2025) and whole-system arm64 macOS translation was shown on bare metal (Stela), but we found no published QEMU system-mode tier doing this.
2. **Lazy checkpoint/restore of a live macOS desktop including its GPU state**, portable across hosts. Because the GPU is a CPU-side Vulkan driver, it is just process memory — so we checkpoint the entire QEMU process with patched DMTCP and fault guest RAM back in on demand.

**Not first, and we don't claim it:** running macOS 27 on x86 in general (merckhung/macos_gg_qemu, Snapintosh, Stela, GoldenGate-VM and others got there before us), one-command installs, quiet "trimmed" guest profiles, or snapshot resume in general. What is ours is the **4 vCPU / 16 GB GPU-less envelope** and the engine/restore work above. The graphics stack (reims-vgpu, Ambrosia, metal2vulkan) is steelbrain's, not ours.

## Quick start

> [!WARNING]
> Running macOS on non-Apple hardware is outside Apple's software licence. This repository ships **no Apple software**; the script downloads macOS from Apple at run time. Treat this as research tooling. See [Legal](#legal).

You need a fresh **Ubuntu 24.04 x86-64** machine with **4 vCPU (AVX2), 16 GB RAM, 65 GB disk**, passwordless `sudo` and outbound HTTPS. No `/dev/kvm`, GPU or kernel modules.

```bash
git clone https://github.com/reeyank/macos-on-a-vps && cd macos-on-a-vps
./scripts/macos27-vps.sh all          # ~50-60 min, unattended
```

It ends with `~/macos27/out/desktop.png`, `sw_vers.txt` and `timings.txt`. Then:

```bash
ssh -p 10022 mac@127.0.0.1                        # guest user mac / password mac
./scripts/macos27-vps.sh shot ~/now.png           # screenshot
QEMU_MACL=1 ./scripts/macos27-vps.sh boot         # boot on the MACL engine instead of TCG
./scripts/macos27-vps.sh save work                # checkpoint the running Mac
./scripts/macos27-vps.sh restore work             # bring it back in a fresh process
```

Step-by-step guide, every stage and every knob, plus what we have and haven't re-verified: **[docs/getting-started.md](docs/getting-started.md)**.

## Repository map

| Path | What's in it |
|---|---|
| [`scripts/`](scripts/) | The toolkit: `macos27-vps.sh` (build → install → skip setup → boot → desktop, plus save/restore/export/import), the offline Setup Assistant skip, DMTCP snapshot tooling (`snap/`), golden-disk builder, helper tools, and the DMTCP / reims-vgpu patches. |
| [`engine/`](engine/) | The MACL engine: a 225-patch series on [steelbrain/qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu), its design spec, the differential test harness and smoke gate. |
| [`bench/`](bench/) | The benchmark harness: boot-to-desktop, app launch, UI frame rate, headless workloads, resume timing, profiling. |
| [`docs/`](docs/) | The write-up: architecture, engine, save/restore, graphics, benchmarks, findings, prior art, roadmap, FAQ, project journal. |

## Honest limits

- **Speed.** Boot ~4 min, app launch 25–35 s, ~8 fps window drag. Usable for scripted or occasional interactive work, not for daily use.
- **Not re-verified end to end.** The one-command path was verified clean-room on fresh machines (47.9 min; 53.2 min once save/restore was integrated). The published script additionally builds the engine QEMU and the lazy-restore DMTCP patches; those pieces were run on our bench machines but the full `all` has not been re-run from scratch since. See [getting-started](docs/getting-started.md#what-has-been-verified).
- **Restores are host-specific.** A save restores only on an x86-64 CPU with the same features, the same Mesa build and the same paths.
- **Tied to one macOS build.** Developed against 27.3 (26C62). Newer IPSWs will probably work but are untested.
- **The engine is a research artifact.** It passes its differential tests and boots macOS repeatably, but tier 2 and HLE are opt-in and the per-instruction code quality is still behind TCG's (see [findings](docs/findings.md)).

## Where we'd go next

Short version (details in [docs/roadmap.md](docs/roadmap.md)): make macOS do far less emulated work (**thin guest**), make tier 2 the default, take QEMU's runtime out of the hot path (**de-QEMU the runtime**), and rebuild the **UI present pipeline** (out-of-band cursor, present-latest, a SIMD compositor fast path). Realistic destination on cheap hardware: smooth-feeling 2D UI at 20–35 fps, 2–5 s app launches and 2–4 s resume — **not** 60 fps parity.

## Credits

This stands on other people's work:

- **[steelbrain](https://github.com/steelbrain)** — [reims-vgpu](https://github.com/steelbrain/reims-vgpu), [qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu), [Ambrosia](https://github.com/steelbrain/ambrosia) and metal2vulkan: the `vmapple` + paravirtual-GPU stack that makes arm64 macOS bootable in QEMU at all.
- **[QEMU](https://www.qemu.org/)** — the system emulator, `vmapple`, and TCG (our fallback and oracle).
- **[DMTCP](https://github.com/dmtcp/dmtcp)** — transparent process checkpointing, which we patched for memfds and lazy restore.
- **[Mesa](https://mesa3d.org/) lavapipe** (via the kisak-mesa PPA) — Vulkan on the CPU.
- Prior macOS-27-on-x86 work we learned from: merckhung/macos_gg_qemu, Snapintosh, Stela, GoldenGate-VM, Anathema, Liberator. See [prior art](docs/prior-art.md).

## Legal

- **Apple's licence.** The macOS 27 software licence permits virtualization only on Apple-branded hardware. Running it on a Linux VPS is outside those terms. This repo contains **no Apple code, firmware, kernelcaches, IPSWs or disk images**; the scripts fetch macOS from Apple's public servers at run time. The screenshots show macOS UI for documentation. We publish this as research into emulation and checkpointing; you are responsible for how you use it.
- **Our code** (scripts, tools, harness, docs) is [MIT](LICENSE).
- **Patches to GPL projects** are licensed under those projects' terms: the QEMU series in `engine/patches/qemu/` is **GPL-2.0-or-later** (as QEMU), the DMTCP patches in `scripts/patches/dmtcp/` are **LGPL-3.0** (as DMTCP), and the reims-vgpu patch follows reims-vgpu's licence. See [NOTICE.md](NOTICE.md).
- Not affiliated with or endorsed by Apple. macOS is a trademark of Apple Inc.
