# What we learned

## 1. It's not one wall, it's three

Where the time goes depends on how far up the stack the guest is:

- **Up to the login screen, it's pure CPU emulation.** The GPU uses ~2 CPU-seconds in a whole boot.
- **After login, macOS itself is the wall.** ~390 processes start; on first login the load average sat at 300–700 on 4 vCPUs for ~14 minutes, and 15 minutes after the desktop appeared 2.7 of 4 vCPUs were still busy. 97% of a cold `osascript`'s time was *other* daemons.
- **While anything animates, the box is CPU-saturated**, roughly 3:1 guest emulation vs. software rendering.

## 2. Where host CPU goes under emulation

Profile of a real macOS boot and workloads (perf, bucketed):

| Bucket | Share |
|---|---|
| translated guest code | ~25–30% |
| softmmu: TLB fills, page walks, probes | ~23–27% |
| TB lookup / dispatch | large part of the remaining QEMU share |
| host kernel (futex, wakeups) | 11–17% |
| translation itself | 1–3% |

Each translated instruction ran ~22,000 times on average (8.1 M translated for 181 G executed in a first boot), so **persistent translation caches and ahead-of-time translation buy almost nothing**. PAC is 3.4% of executed instructions, WFE 0.01% — rewriting them out of the guest is worth ≤3%.

## 3. Our engine wins on runtime, not on code — and that's fine, but it caps the upside

On macOS the engine's profile is: generated x86 code 28–38%, QEMU runtime 45–48%, host kernel 11–17%. Normalised per workload iteration, our tier-1 code costs **~1.4–1.9× more host CPU than TCG's generated code**. The 1.78× boot win comes from TLB, dispatch, sysreg-exit and wakeup surgery — the runtime share fell from ~74% to ~59%.

Amdahl on our own profile: **an infinitely fast JIT would buy only 1.60×** (1.39× on UI). The runtime is the other half of the engine.

## 4. There is no hidden 10× translator trick

- Best published DBT-over-QEMU gains are **1.4–2.4×** (QEMU control-transfer + softmmu rework: 1.40× for AArch64→x86-64; HQEMU trace+LLVM: 2.4× ARM→x86-64; static AOT ≈1.8×).
- Good arm64→x86-64 translators land at **40–72% of native**.
- Rosetta 2 reaches ~70–80% of native because it goes *x86 → arm64*: the target has twice the registers and Apple added hardware help (flag modes, TSO). **We are in the hard direction**: 31 guest GPRs into 15 host GPRs, 32 vector registers into 16 without AVX-512.
- So pure engine work is worth **~2–3× over today's engine** realistically, ~4–5× in an idealised custom runtime. Not 10×.

## 5. The self-amplifying diagnostics loop

Slow emulation makes macOS think it is hung. Hang detection triggers `spindump`, `tailspind`, symbolication and crash reporting — which are expensive, which makes the system slower, which triggers more diagnostics. One cold `osascript` came with **32 CPU-seconds of spindump/symbolication**. Under emulation, macOS's own watchdogs are an amplifier; they need to be off or have their thresholds stretched.

Related guest-side findings:

- **UserAccountUpdater held the first Dock for 15–30 minutes** on 4 emulated vCPUs. Pre-seeding the loginwindow version stamps for the installed build skips it entirely.
- **Display sleep (10 min default) fired before an emulated first login drew**, and the paravirtual display never woke. Looks exactly like a GPU hang; it isn't.
- **SIGSTOPping daemons blindly deadlocks login** — UserAccountUpdater calls remindd, mobileassetd and ScreenTime synchronously. Freezing only after Dock + Finder are up is safe and cut Calculator cold launch **84 s → 16 s (5.2×)** under TCG.
- **SIP makes offline trims useless**: macOS 27 ignores offline `disabled.plist` edits and `launchctl disable` doesn't survive a reboot. Real trimming needs SIP off (a kernel `_csr_check` patch through Ambrosia — built, not boot-tested).
- **The animated wallpaper costs ~180% CPU at idle.** A static wallpaper is the single cheapest win.
- Setup Assistant's Language → Continue "30-minute spinner" is a guest stall, not slowness — which is why we skip Setup Assistant offline.

## 6. Why 60 fps isn't reachable on a CPU-only VPS

- WindowServer's frame path is fixed per-frame CPU work regardless of resolution (lowering resolution doesn't help).
- Today a drag frame costs ~62 ms of guest production + ~40 ms of software rendering, serialized. Even with rendering free, the guest produces ~16 frames/s.
- 60 fps would need the guest cost to fall 10–15× *and* rendering to fall to a few ms per frame, on the same 4 cores. Given §4, that isn't in reach with an emulated CPU in 2026.
- What *is* plausibly reachable: **20–35 fps 2D UI with an out-of-band cursor and low input latency** — which feels smooth for most desktop work. Perceptually, latency matters more than frame rate above ~45 fps.

## 7. Smaller lessons

- Emitting real TranslationBlocks from a second compiler is the cheap way into QEMU: one hook, the epilogue address and unwind data.
- Differential testing against TCG catches bugs no boot ever would (alignment faults, stale syndromes, flag liveness across exits).
- `git apply --check … || true` in a build script silently turns an env-gated patch into a no-op. Fail instead.
- A checkpoint contains the checkpointer: DMTCP's own code is restored from the image, so DMTCP fixes need a new save.
- Resolution scaling, lavapipe thread counts, a 15 Hz cap and Reduce Transparency did nothing measurable.
