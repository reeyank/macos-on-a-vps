# Roadmap: what we'd do next

The project is paused. If we picked it up again, these are the moves, ranked, with what our measurements say each is worth.

| # | Move | Likely gain | Effort | Risk |
|---|---|---|---|---|
| 1 | **Thin guest** — make macOS do far less emulated work | launch 4–8×, UI 1.3–2×, boot 1.3–1.5× | 1–2 weeks | low |
| 2 | **Tier 2 by default** — make the optimising tier a clear win and turn it on | closes the 1.4–1.9× per-instruction code gap | 2–4 weeks | medium |
| 3 | **De-QEMU the runtime** — take QEMU's dispatch and TLB machinery out of the hot path | with #2: ~2–3× over today's engine | 2–4 months | medium-high |
| 4 | **UI pipeline** — cursor, presenting, compositing | 1.5–3× perceived smoothness, 1.5–2× presents/s | days–weeks | medium |
| 5 | Right-size the host (8 dedicated Zen 5 cores, AVX-512) | 1.2–1.7× wall | a day | low |
| 6 | Direct-call HLE of hot library routines, host video decode | 1.03–1.15×, video only | 2–6 weeks | medium |

## 1. Thin guest

Ambrosia can inject unsigned kexts and patch the kernel in memory with SIP on, which gives a channel to:
- patch `_csr_check` so SIP-off trims finally stick, then disable everything a headless VM doesn't need (Spotlight, Siri, Time Machine, analytics, media daemons);
- turn off the diagnostics loop (`spindump`, `tailspind`, `ReportCrash`, symbolication) and stretch hang-watchdog thresholds;
- pre-warm the golden disk (launch services, dyld closures, first launches) so first-use work is paid once, before any save;
- keep the static wallpaper, Reduce Motion, 1× scale.

## 2 + 3. Engine v2

- Tier 2 everywhere: trace-wide register allocation, flags kept in host EFLAGS across traces, compare+branch fusion, memory-operand folding, call/return prediction.
- Kill `tb_lookup`/hash lookups with direct-linked traces and inline caches (~8–12% of profile).
- Replace the softmmu fill/flush path (~20–25%) with a RAM-window fast path and, where the host exposes 57-bit addressing, per-ASID host-MMU windows.
- A BQL-free vCPU path with adaptive spinning (the main loop spent ~10% of UI samples waking vCPUs).
- Optional AVX-512VL paths for NEON (more vector registers, byte permutes for TBL).

## 4. UI pipeline

- Verify/force an **out-of-band hardware cursor** — a software cursor forces full-screen recomposites.
- **Present latest, never queue**; measure input→pixel latency, not just fps.
- A **SIMD compositor fast path** for WindowServer's copy/blend passes instead of lavapipe's rasteriser.
- Persistent pipeline/shader caches; import textures in place instead of copying (GBs per boot today).

## Realistic destination

With 1–5 together on an 8-core Zen 5 box: resume to frame **2–4 s**, cold boot **60–100 s**, app launch **2–5 s**, drag **20–35 fps** with decoupled cursor latency. That feels smooth for 2D desktop work. **60 fps parity on a CPU-only VPS is not on the table** ([findings §6](findings.md#6-why-60-fps-isnt-reachable-on-a-cpu-only-vps)), and cold-boot time stops mattering once resume is the default.

## What we would not do

- Chase a 10× translator (doesn't exist in this direction), a greenfield emulator replacing QEMU, or whole-OS ahead-of-time translation (translation is 1–3% of time).
- Replace WindowServer, or build a custom dyld shared cache (sealed system volume).
- Wait for exotic CPU extensions (APX, AVX10, AMX) — not rentable, and small.
