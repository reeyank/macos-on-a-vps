# Benchmarks

All numbers: a 4 vCPU (AMD EPYC, Zen 4, AVX-512) / 16 GB x86-64 Linux VM, no KVM, no GPU; guest macOS 27.3 (26C62) with 4 vCPUs / 8 GB at 1280×800. "TCG" means QEMU's translator with our TCG speed-up patches (PAC fast path, return/indirect jump-cache probes, WFE sleep, `pmu=off`), which are themselves ~1.3× faster than stock TCG. Run-to-run noise on this class of box is ±10–20%, so we report medians and alternate TCG/engine runs within one session.

## Headline

| Metric | TCG | MACL engine | Ratio | Set |
|---|---|---|---|---|
| Boot to desktop | 413.0 s | **231.9 s** | 1.78× | M4 set, 3+3 runs |
| SSH answers | 420.7 s | **272.7 s** | 1.54× | M4 set |
| Boot to desktop | 312.0 s | **252.3 s** | 1.24× | launch set, 3+3 runs |
| Calculator cold launch (window on screen) | 52.1 s | **34.2 s** | 1.52× | launch set |
| Calculator warm relaunch | 32.7 s | **24.3 s** | 1.35× | launch set, 6 relaunches each |
| Finder drag, presents/s | 6.2 | **8.0** | 1.29× | M4 set |
| Finder drag, presents/s | 5.05 (under churn) | **7.5–7.8** (settled) | ~1.5× | graphics probe |
| Scroll, presents/s | 1.8 / 3.0 | 1.7 / 6.5 | – | M4 set / graphics probe |
| Settled idle vCPU load | – | ~1.3 cores | – | static-wallpaper golden disk |

"Boot to desktop" ends when Dock and Finder run (checked over SSH) and the screen holds still on a non-black frame. Engine builds: M4 set on an engine head with `QEMU_TLB_LEAF_EVICT=0` (now the default); launch set on a slightly later head. Both are ancestors of the published series.

Idle load needs care: on the older golden disk with the animated "Aerials" wallpaper both tiers idled at 3.1–3.5 cores; with a static wallpaper and settled guest the engine idled at ~1.3 cores. TCG's post-login churn takes far longer to clear, so its "settled" UI numbers are hard to get on this box.

## Run by run

**M4 set** (alternating, all drag/scroll runs valid):

| Run | boot s | ssh s | drag /s | scroll /s |
|---|---|---|---|---|
| TCG 1 | 446.0 | 464.5 | 6.1 | 1.8 |
| engine 1 | 240.3 | 272.7 | 8.0 | 1.6 |
| TCG 2 | 413.0 | 420.7 | 6.2 | 1.8 |
| engine 2 | 230.1 | 255.1 | 5.8 | 1.7 |
| TCG 3 | 371.1 | 380.3 | 7.4 | 1.4 |
| engine 3 | 231.9 | 286.7 | 8.1 | 3.1 |

The launch columns of this set were discarded (see "the detector lesson" below).

**Launch set** (launch = `open -a Calculator` until the window's orange operator buttons are detected and two frames are identical; settle before each launch; warm relaunch = quit via AppleScript, verify the window is gone, relaunch):

| Run | boot s | cold launch s | warm launches s |
|---|---|---|---|
| TCG 1 | 418.8 | 89.7* | 35.3, 29.5 |
| engine 1 | 271.0 | 40.6 | 29.7, 21.5 |
| TCG 2 | 231.8 | 52.1 | 36.4, 30.1 |
| engine 2 | 252.3 | 32.0 | 20.3, 25.6 |
| TCG 3 | 312.0 | 45.9 | 28.3, 36.7 |
| engine 3 | 237.6 | 34.2 | 25.9, 23.0 |

\* an SSH timeout re-issued the `open`; timed from the first.

**Inside a launch:** ~15–19 CPU-seconds of single-threaded guest work in Calculator itself, WindowServer at 25–94%; on cold launches the video decoder service adds ~9 s; on warm relaunches code-signing and XProtect helpers run. The launch is guest work on both tiers — the translator only changes how fast it runs.

## Resume

DMTCP lazy restore of a settled engine desktop, cold page cache, medians of 3:

| | lazy | eager (earlier loader) |
|---|---|---|
| QEMU running | 2.73 s (3.43 s on an earlier build) | 12.7 s |
| first new frame | 6.28 s (6.69 s) | 13.9 s |
| SSH answers | 16.1 s (19.1 s) | 15.6 s |

Save: 9.3 GB on disk, 25 s checkpoint. Cold boot on the same box: 118–247 s to SSH.

## One command, fresh box

| Stage | First clean run (TCG) | With save/restore integrated |
|---|---|---|
| deps | 13 s | 33 s |
| build | 758 s | 795 s |
| snapdeps | – | 54 s |
| ipsw | 61 s | 68 s |
| create | 206 s | 205 s |
| skipbuild | 317 s | 332 s |
| start | 245 s | 269 s |
| setupwait | 552 s | 556 s |
| skip | 39 s | 49 s |
| boot | 195 s | 413 s |
| desktop | 485 s | 415 s |
| **total** | **2873 s (47.9 min)** | **3190 s (53.2 min)** |

## Headless guest workloads

Fixed workloads over SSH (`bench/guest-bench.sh`: 20× exec, 10× plutil, find, awk, 64 MB md5, osascript, sysctl). The engine is at **parity** with TCG here (ratios 0.87–1.24 across workloads on one box; up to 1.4–1.6× *slower* on exec/plutil on a second box at one head). That is the clearest sign that the engine's boot and UI wins come from runtime overhead, not code quality — see [findings.md](findings.md).

## Gap to a MacBook

Not measured by us; typical Apple Silicon reference points: boot ~20–25 s, Calculator <2 s, 60 fps UI. Roughly **10× on boot, 20× on launch, 7× on drag frame rate**.

## Lessons about measuring

- **The detector lesson.** Our first launch detector ("≥800 screen cells changed") fired on the menu bar and a wallpaper repaint before the window existed: 14 of 20 saved "launched" frames had no window. Those numbers were thrown away. Detect the thing itself (the app's distinctive pixels) and require it to hold still.
- **Measure after the post-login churn.** The first UI interaction after boot carries a 20 s p99 and a 2–3× spread.
- **`perf -g` halves the frame rate** on this engine; use it for shares only.
- **The guest's `top` lies under emulation**: it charges time the host vCPU never got. Use host schedstat per thread.

## Reproduce

The harness is in [`bench/`](../bench/): `bench/run-smooth.sh` (boot / launch / UI fps), `bench/run-headless.sh` (workloads), `bench/resume.py` (resume), `bench/profile-macos.sh` (perf buckets). It expects a golden desktop disk at `/vmfs/gold/desk.img` (`scripts/golden/mkgold.sh`).
