# The MACL engine

*MACL* is an arm64 → x86-64 compiler tier that lives inside QEMU's TCG runtime. It is the main piece of original engineering in this project: **225 patches** on top of [steelbrain/qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu) @ `6770eb3`, about 30,000 added lines, most of them under `target/arm/tcg/macl/`.

## Design

| Decision | Choice | Why |
|---|---|---|
| Shape | A compiler tier inside TCG, not a separate accelerator | One hook in `tb_gen_code`, the exported epilogue address and insn-start unwind data were enough to emit real TBs. Everything else in QEMU keeps working. |
| Fallback | Per-TB fallback to TCG | Any block containing an instruction the tier declines is compiled by TCG. The engine boots whatever TCG boots from day one. |
| Oracle | TCG as differential oracle | Random instruction sequences run three ways (TCG, MACL, MACL with precise flags) and must agree on every register, flag, memory hash and fault. |
| IR | None in tier 1 | Direct decode → x86 emission. Tier 2 (opt-in) records x86 for hot loops and re-allocates registers across a trace. |
| Registers | A few guest GPRs pinned in host registers across linked blocks; NZCV kept live in EFLAGS lazily | arm64 has 31 GPRs, x86-64 has 15 usable — the hard direction. |
| SIMD/FP | 128-bit AdvSIMD on SSE/AVX with a V-register cache; AES-NI/SHA-NI where available | x86-64-v3 baseline; AVX-512 paths are optional behind CPUID. |
| Memory | Inline software-TLB probe with out-of-line slow stubs; 16K-native, ASID-banked TLB; TLBI without stopping the world | macOS context-switches constantly; flushing the TLB on each switch was a major cost. |
| Dispatch | Inline jump-cache probes and per-site inline caches for `br`/`blr`/`ret`; direct-linked indirect sites | TB lookup was ~8–12% of host time. |
| Runtime | vCPU-owned timers, BQL-free interrupt delivery and parking, fewer futex wakeups | The main loop spent ~10% of UI samples waking vCPUs. |

The full design contract is in [engine/spec/](../engine/spec/): [00-architecture.md](../engine/spec/00-architecture.md), [01-core-abi.md](../engine/spec/01-core-abi.md) (register and flag conventions every emitter follows), [05-tier2.md](../engine/spec/05-tier2.md) and [hle.md](../engine/spec/hle.md).

## Milestones

| Milestone | Result |
|---|---|
| M1: arm64 Linux on `-M virt` | 99.5% of executed guest instructions on the tier in system mode, 100% in user mode; workload 0.61 s vs TCG 0.83 s (1.35×); differential gate green |
| M3: macOS 27.3 desktop | Booted to Dock + Finder with `QEMU_MACL=1`, 88.9% of executed instructions on the tier at that point; initially *slower* than TCG |
| M4: beat TCG on macOS | Boot to desktop **231.9 s vs 413.0 s (1.78×)**; Calculator cold launch 34.2 vs 52.1 s; Finder drag 8.0 vs 6.2 presents/s |

## Source map (after applying the series)

| File | Role |
|---|---|
| `macl-core.c`, `macl.h` | tier entry, block translation loop, register cache, flags model |
| `macl-x86.h` | x86-64 encoder (named instruction helpers) |
| `macl-mem.c` | inline TLB probes, slow stubs |
| `macl-dispatch.c` | block exits, chaining, jump caches, inline caches |
| `a64-int.c`, `a64-ldst.c`, `a64-branch.c`, `a64-sys.c`, `a64-pac.c` | integer, load/store, branches, system instructions, pointer authentication |
| `a64-fp.c`, `a64-simd.c`, `a64-simd-fp.c` | scalar FP, AdvSIMD integer, AdvSIMD FP + crypto |
| `macl-rec.c`, `macl-trace.c`, `macl-t2-alloc.c` | tier 2: recorded x86, traces, register allocation |
| `a64-hle.c` | high-level emulation of hot shared-cache routines (opt-in) |
| `accel/tcg/cputlb.c` and friends | TLB banks, fills, invalidation, stats |

## Build

Two ways:

- **For macOS:** `scripts/macos27-vps.sh build` calls [`engine/build-engine.sh`](../engine/build-engine.sh), which git-ams the series onto the reims-vgpu QEMU checkout, configures it like reims-ctl does (plus `--enable-reims-vgpu`) and installs it as reims-ctl's `qemu/current`. `engine/build-engine.sh list` / `use <id>` switch between QEMU builds.
- **For engine development (no macOS):** `engine/scripts/setup.sh` installs build deps, clones qemu-reims-vgpu, applies the series on a `macl` branch, builds `qemu-system-aarch64` and `qemu-aarch64`, and builds a tiny arm64 Linux test guest. Then:

```bash
engine/tests/smoke.sh                 # user-mode equality, Linux boot smp 1/4, coverage, differential gate
engine/tests/macl/run-all.sh          # differential tests, all classes, user + system 4K/16K (~2.5 min)
engine/tests/macl/run-all.sh --long   # 20x more cases
```

The series alone: `git am engine/patches/qemu/*.patch` on `steelbrain/qemu-reims-vgpu` at the commit in `engine/patches/qemu/UPSTREAM`. The patches are GPL-2.0-or-later like QEMU.

## Runtime knobs

All are environment variables read by QEMU; unset means off/default.

| Variable | Effect |
|---|---|
| `QEMU_MACL=1` | enable the tier |
| `QEMU_MACL_STATS=N` | every N s: share of executed instructions on the tier + execution-weighted decline list |
| `QEMU_MACL_DEBUG=1` | log translated blocks and declines |
| `QEMU_MACL_PRECISE_FLAGS=1` | disable lazy NZCV (differential testing) |
| `QEMU_MACL_T2=1` | tier-2 trace recompiler for predicted hot loops |
| `QEMU_MACL_HLE=/path/table.hle`, `QEMU_MACL_HLE_SLIDE=auto|0x…` | replace listed shared-cache routines (memmove, memset, strlen, …) with native code; see `scripts/hle/` and [hle.md](../engine/spec/hle.md). Signatures must be generated from your own guest with `scripts/tools/hle-sig.sh`. |
| `QEMU_PAUTH_FAST`, `QEMU_FAST_RET`, `QEMU_FAST_IND`, `QEMU_WFE_EXCL_NS` | TCG-side speed-ups (also useful without the tier); set by `scripts/tools/qemu-flags.sh` |
| `QEMU_TLBSTAT`, `QEMU_WAKESTAT`, `QEMU_MACL_DSTATS` | TLB, wakeup and dispatch statistics |

Many more tuning and A/B knobs exist (jump-cache geometry, TLB variants); `grep -ho 'getenv("[A-Z0-9_]*")' engine/patches/qemu/*.patch | sort -u` lists them all.

## Testing

- **Differential tests** ([engine/tests/macl/](../engine/tests/macl/)): templates for every A64 decode pattern class (int, ldst, branch, fp, simd, simd-fp, sys-el0, plus a mixed class) generate random sequences; each runs under TCG, MACL and MACL-precise, in user mode and on a bare-metal system harness with 4K and 16K granules, 1 and 2 vCPUs, random ASIDs, remaps with TLBI, and a timer interrupt every ~48 µs. Mismatches are reduced automatically to the first diverging instruction. The release gate was 40/40 configurations clean.
- **Smoke gate** ([engine/tests/smoke.sh](../engine/tests/smoke.sh)): user-mode result equality, Linux boots at smp 1 and 4, coverage print, differential gate.
- **HLE tests** ([engine/tests/hle/](../engine/tests/hle/)): native replacements vs the guest routines, user and system mode.
- **Regression found by tests:** a large LD4/ST4 near a code-buffer end wrote into the guard page; caught by `tests/macl/small-tb.sh` (1 MB TB buffer) and fixed in the last patch.

## Status, honestly

- The engine wins on macOS by **cutting runtime overhead** (TLB, dispatch, sysreg exits, wakeups), not by generating better code. Per workload iteration its tier-1 code costs ~1.4–1.9× the host CPU of TCG's generated code; headless guest workloads are at parity with TCG. See [findings.md](findings.md).
- Tier 2 (pass 1 + a virtual-register allocator) cuts host instructions to 0.76–0.83× of tier 1 on loop microkernels, but is loops-only and opt-in.
- HLE is correct (byte-identical workload output) but measured neutral-to-slower, because the call-out costs ~90–130 cycles per hit; it stays off by default.
