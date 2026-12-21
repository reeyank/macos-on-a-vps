# Project journal

Two days, in order. Times are UTC.

## Day 1 — 2026-12-20

- **Feasibility.** macOS 27 is Apple Silicon only; no x86 build, no x86 recovery. The viable route is steelbrain's QEMU `vmapple` + Ambrosia + reims-vgpu. Reports existed of TCG + a real GPU on x86, and a fork claiming a GPU-less lavapipe desktop on 8+ vCPUs. Nobody had done it on 4.
- **First desktop on 4 vCPUs, no KVM, no GPU.** TCG + lavapipe. Setup Assistant's language page hung for 30+ minutes, so we wrote an offline skip: a tiny Linux VM with an APFS driver writes the user, SSH and auto-login straight into the Data volume. Desktop reached.
- **Speed work on TCG.** PAC fast path, return/indirect-branch jump-cache probes, WFE sleep, `pmu=off`: ~1.3×. A root "freezer" for non-essential daemons cut Calculator cold launch 84 s → 16 s.
- **Root-cause profiling.** 181 G guest instructions per boot; translated code only ~30% of host time, softmmu + TB lookup ~45%; PAC and WFE tiny; translation 1–3%. Conclusion: only a different engine moves the CPU side.
- **Clean-room one-command run.** Three fresh machines. Found and fixed: disk full during restore, a helper VM stopped by SIGTTOU, UserAccountUpdater holding the Dock for 15–30 min (fixed with loginwindow version stamps), display sleep killing the display before first draw. Final run: **47.9 min, untouched**.
- **Save/restore.** QEMU migration refused (GPU objects). Switched to checkpointing the whole process with DMTCP; patched it for memfds, fcntl64 and NAT sockets. Restored a desktop on the same host and on a second host.
- **Decision: build our own engine.** A compiler tier inside TCG, own arm64 → x86-64 emitter, TCG as fallback and oracle. A route using Apple's Intel kernel was evaluated and ruled out to keep the guest pure.
- **M1 by evening:** arm64 Linux boots on the tier, 99.5% coverage, 1.35× TCG, differential tests green.
- **M3 at night:** macOS 27.3 boots to the desktop on the engine — at first slower than TCG.

## Day 2 — 2026-12-21

- **Overnight runtime surgery.** ASID-banked TLB, batched fills, TLBI without stop-the-world, shared kernel jump cache, BQL-free exceptions and interrupts, fewer vCPU wakeups, inline timer reads, PAC inline, SIMD/FP on a vector register cache, tier-2 traces, HLE.
- **M4 early morning:** boot to desktop **231.9 s vs 413.0 s (1.78×)**.
- **The launch detector was wrong.** Our first "app launched" rule fired on menu-bar repaints. Rebuilt it to look for Calculator's buttons; re-measured: cold 34.2 vs 52.1 s, warm 24.3 vs 32.7 s.
- **Lazy restore.** DMTCP patched for userfaultfd-backed lazy RAM, lazy image, per-vCPU timer tids, parallel fill: **2.7 s to running, 6.3 s to first frame**.
- **Graphics profile.** UI is CPU-bound ~3:1 guest vs rendering; no configuration knob helped.
- **Prior-art and strategy review.** What's novel, what isn't, and an honest ceiling: no 10× translator, no 60 fps on a CPU-only box; a thin guest + engine v2 + UI pipeline could reach smooth-feeling 2D.
- **Paused** and packaged into this repository.
