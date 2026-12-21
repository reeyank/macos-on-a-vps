# MACL engine: architecture (locked 2026-12-20, lead engine)

Goal: macOS 27 (arm64) on a 4 vCPU / 16 GB x86-64 Linux box with no KVM and no GPU, "smooth as butter".
Metrics against TCG: boot-to-desktop 431 s, app launch 16.9 s, ui-fps 1.0.

## Decisions

| Question | Decision | Evidence |
|---|---|---|
| Dynarmic, own JIT, or TCG frontend + new backend | **Own direct arm64 → x86-64 compiler.** | Dynarmic's A64 decoder leaves 231 of 874 forms unimplemented, including all of PAC (PACIA/AUTIA/BRAA/BLRAA/RETAB), all LSE atomics (CAS/LDADD/SWP), LDAPR, ERET and SYS, which is exactly what arm64e macOS executes. Its per-block register allocation defers guest register writes, so a data abort in the middle of a block has no precise state; system emulation takes such faults constantly (demand paging, COW). TCG's frontend lowers NZCV into four explicit variables, so a new backend behind it cannot recover native flags or pinned registers. x86sim (Dynarmic + AOT for the iOS simulator) and ARMeilleure are user-mode only and share the same gaps. |
| Accelerator shape | **A compiler tier inside QEMU's TCG runtime, not a separate accel.** The tier emits ordinary TranslationBlocks, enabled with QEMU_MACL=1. | Reuses, unchanged: CPUARMState, the sysreg tables, arm_cpu_do_interrupt, the page walker, TB invalidation on code writes, exception unwinding, MTTCG, every device model, vmapple, Ambrosia, reims-vgpu. A separate accel would have to re-implement all of target/arm/tcg. |
| Fallback | **Per-TB fallback to TCG.** A seam returns false for an instruction it does not handle; the block ends there and TCG translates from that pc. CPU regimes the tier does not model (single-step, MTE, SME, big-endian, BTYPE != 0, plugins, icount) decline the whole TB. | The engine boots everything TCG boots from day one, and coverage grows by measurement. TCG is also the differential oracle: same state layout, same helpers. |
| IR | **None in tier 1.** Seams emit x86-64 directly through a small encoder, a guest-register cache and an NZCV tracker. An IR-based optimising tier 2 for hot traces is a later seam. | Each TB runs ~22,000 times (root-cause track) and translation is 1–3% of time, but getting to full coverage fast matters more than peak code quality first. |
| PC model | **Absolute guest PCs** (CF_PCREL off under the engine). | Constants for ADRP/BL/literals, immediate compares in inline caches. Translation cost of non-shared TBs is noise at 1–3%. |
| Memory | **Software TLB, not host-MMU.** Inline probe with out-of-line slow stubs; 16K-granule native; ASID-tagged banks swapped in O(1); user and kernel halves split; TLBI that is neither stop-the-world nor a full flush. | host-mmu: the inline check costs 5–10%; the real softmmu cost is flush storms (every 16K TLBI = full flush, every ASID switch = full flush + jump cache flush). A SIGSEGV window refills in 3–5 µs against 0.3–1 µs, and per-ASID windows do not fit a 47-bit host VA. |
| Indirect branches | Inline jump-cache probe, per-site inline cache, return-stack predictor, cross-page direct chaining where the mapping is stable. Caches are tagged by address space, never flushed on a context switch. | TB lookup is 20–22% of host time (root-cause track). |
| PAC | Identity, same semantics as QEMU_PAUTH_FAST=1 (tcg-speed patch 0002), which the engine requires. | PAC is 3.4% of executed instructions; both tiers must agree on pointer representation. |
| Memory ordering | x86-TSO host: plain loads and stores for acquire/release; LSE atomics map to lock-prefixed instructions; LL/SC through QEMU's cmpxchg scheme. | tcg-speed. |
| Threading | MTTCG as is: one host thread per vCPU. | Works today; contention fixes are a seam. |
| FP | SSE/AVX with results bit-exact against QEMU softfloat (including NaN propagation and default NaN); slow path to the softfloat helper when an operand or result is special. | Differential testing needs exactness; JavaScriptCore and CoreGraphics depend on NaN behaviour. |
| Host baseline | x86-64-v3: AVX2, BMI1/2, FMA, LZCNT, MOVBE. AES-NI/PCLMUL/SHA-NI behind CPUID checks. | the clean-room track's tested minimum host already needs AVX2. |

## Where the time goes and what each seam removes (root-cause buckets)

| Bucket | Share under TCG | Seam | Target |
|---|---|---|---|
| translated code | ~30% | int, ldst, fp, simd (native flags, cached registers, direct emission) | 2–3x less |
| softmmu (fills, walks, flushes) | ~23% | mem, tlb | < 5% |
| TB lookup | ~20–22% | dispatch | < 3% |
| host kernel (futex/BQL) | ~10% | smp (wave 2b) | < 5% |
| exceptions, sysregs, helpers | rest | sys | inline hot paths |

Engine-only ceiling is roughly 3–5x on CPU-bound guest work. The rest of the gap to the targets is work the guest should not be doing or should not do in emulation at all, which is wave 3.

## Three design inputs (2026-12-20) and their place

1. **HLE of hot shared-cache functions**: adopted as wave 3 seam "hle". The engine recognises entry PCs in the dyld shared cache (keyed by cache UUID) and substitutes native x86 routines with identical register and memory effects: memcpy/memmove/memset/bzero, strlen/strcmp/memcmp, later corecrypto, zlib/lzfse and vImage. It hooks in at TB translation (a TB at a known entry PC becomes a call to the native routine followed by RET), so it needs the tier's exits and memory interface first. Measurement comes first: per-function executed-instruction shares from a macOS run.
2. **Media offload** (VideoToolbox bitstreams to host FFmpeg): wave 3 seam "media". Stopgap now: static wallpaper in the golden payload (bench seam).
3. **Compositor fast path** in metal2vulkan (recognise WindowServer's passes, run SIMD blits instead of lavapipe): wave 3 seam "compositor". Independent of the CPU engine, can start once the bench seam has a macOS desktop to measure.

Other prior art checked: arXiv 2512.00487 (partial cross-compilation, 3.03x geomean) is a user-mode technique that statically recompiles guest functions with a host compiler. In system mode the same idea is seam "hle" plus a possible AOT of the shared cache; nothing in it changes the spine.

## Alternative considered: native x86-64 XNU + user-mode arm64 JIT (2026-12-20)

The idea: run an x86-64 XNU natively (built from source or taken from macOS 26, hosted the xnulinux way as a
Linux kernel module, or in a VM) and translate only macOS 27's arm64 userspace with a user-mode JIT
("Rosetta in reverse"), as AFK-surf/xnulinux (arm64 only) and NullMoth Liberator suggest.

Decision: **not adopted, and closed by the project rule below.** The comparison is kept for the record.

| | Full-system tier (this spec) | x86 XNU + user-mode JIT |
|---|---|---|
| What is emulated | kernel and userspace | userspace only; kernel and kexts run native |
| Memory access | software TLB (5–10% on the hit path once flushes are fixed) | host MMU through XNU's own pmap |
| Speed ceiling vs today's TCG | ~3–5x from the compiler, TLB and dispatch; more with HLE | the same compiler gain on user code, plus kernel time shrinking ~10–20x. With the kernel at ~50–60% of executed instructions (root-cause: 107 of 181 G at boot), that is up to ~2x beyond the full-system tier, not 10x |
| What must exist before anything boots | nothing: it boots today and coverage grows by measurement | (1) an x86-64 XNU that macOS 27's userspace accepts: 27's sources must still build for x86_64, or macOS 26's x86 kernel must serve 27's syscalls, Mach traps and IOKit user clients; (2) x86 builds or replacements of the closed kexts 27's userspace talks to (APFS with cryptexes and the sealed volume, Sandbox, AMFI, corecrypto, IOSurface and the GPU user clients); (3) a way to run that kernel without KVM: an x86 port of xnulinux's Linux-hosted machine layer, because x86-on-x86 TCG would put the softmmu straight back; (4) an arm64 process personality on an x86 kernel: 16K pages on a 4K kernel, arm64 commpage, TPIDR, thread state, signals and Mach exceptions in arm64 format, PAC, exec of arm64 Mach-Os, the JIT runtime mapped into every process; (5) the metal2vulkan bridge kexts for x86 |
| Risk | incremental, always bootable, TCG as oracle | five research-grade unknowns in series; nothing to measure until most are solved |
| Hosts | any x86-64-v3 Intel or AMD CPU, unprivileged | needs to load kernel modules on the host |

Why this is not a fork in the road: the alternative's core component is an arm64 → x86-64 compiler with
exact integer, FP, SIMD, atomics and PAC semantics and fast indirect branches. That is what seams int,
ldst, fp, simd, simd-fp, sys and dispatch build, and the tier already runs in QEMU's user mode (qemu-aarch64,
host MMU, no TLB), where the differential tests run. Only seams mem and tlb are specific to full-system
mode. If the gates below open, the same compiler moves into a per-process runtime.

Gates for revisiting (the lead re-decides when both are known):
1. the alternatives track's findings show how Liberator pairs an x86 kernel with arm64 userspace (which kernel, which
   kexts, how the personality works), or a spike shows xnulinux's machine layer building for x86-64.
2. After M3, the measured share of host time spent in emulated EL1 with the tier at full coverage. If the
   kernel still dominates after the TLB and dispatch seams land, the native-kernel route is worth its risk.

### Ruling 16:08 UTC: closed

alternatives found that the route is partly proven elsewhere (Anathema boots Apple's Intel 27.3 kernel with
ahead-of-time recompiled arm64e userland; xnulinux hosts XNU as a Linux kernel module). The project rule
rules it out: the guest must be "pure". The target is Apple's arm64
macOS 27 as shipped, arm64 kernel and arm64 userland, run by this engine. No Intel kernel, no Anathema or
xnulinux-x86, no recompiled userland. The full-system tier is the only plan; the gates above are void.

Host CPUs: Intel and AMD x86-64 only (project rule). The baseline is x86-64-v3; nothing vendor-specific is
required, and AVX-512, SHA-NI and similar are optional paths behind CPUID checks with a generic fallback.

## Milestones

- **M0 (done)**: spine. Tier builds, boots arm64 Linux on virt with 1 and 4 vCPUs at 25% tier coverage, differential-equal to TCG on the smoke test.
- **M1**: arm64 Linux boots with ≥ 95% of executed guest instructions on the tier.
- **M2**: differential suite green for every instruction class; Linux userland benchmark ≥ 3x TCG.
- **M3**: macOS 27 on vmapple boots to the desktop with QEMU_MACL=1.
- **M4**: the smoothness bench beats TCG on boot-to-desktop, app-launch and ui-fps; recorded with goal.record.

## Tree

All engine code lives in the QEMU fork (steelbrain/qemu-reims-vgpu @ 6770eb3 + tcg-speed patches), branch macl:

    target/arm/tcg/macl/
      macl.h macl-x86.h macl-core.c macl-rt.c     core (lead)
      a64-int.c                                   seam int
      a64-ldst.c                                  seam ldst
      macl-mem.c                                  seam mem
      a64-branch.c macl-dispatch.c                seam dispatch
      a64-sys.c a64-pac.c                         seam sys
      a64-fp.c                                    seam fp
      a64-simd.c a64-simd-*.c                     seam simd
    accel/tcg/cputlb.c, target/arm/tcg/tlb*.c     seam tlb
    engine/tests/macl/                            seam difftest

See 01-core-abi.md for the contract. (The internal workflow and seam-assignment notes are not part of this publication.)
