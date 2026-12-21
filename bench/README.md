# bench/ — measurement harness

Results and methodology: [docs/benchmarks.md](../docs/benchmarks.md). All scripts expect the toolkit layout (`../scripts`), a QEMU installed by `scripts/macos27-vps.sh build` (`~/.local/share/reims-ctl/qemu/current`), and a settled golden desktop disk at `/vmfs/gold/desk.img` + `aux.img` built by `scripts/golden/mkgold.sh`. Engine runs: `ENGINE=1` or `QEMU_MACL=1` in the environment.

| Script | Measures |
|---|---|
| `vmboot.sh NAME` | Boot the golden disk with the caller's env; prints `ssh_s`, `dock_s`, a screenshot. Leaves the VM running. |
| `run-smooth.sh NAME [--runs N] [--ui-runs N]` → `bench.py` | Boot to desktop, Calculator cold/warm launch (window detector), Finder drag/scroll presents/s. `python3 bench/bench.py --help` for all options. |
| `run-headless.sh NAME` → `ab-run.sh` + `guest-bench.sh` | Headless boot to `sw_vers`, then exec20, plutil10, find, awk, md5_64m, osascript, sysctl (best of 3, ms). |
| `run-headless-check.sh` → `ab-run-check.sh` + `guest-hlecheck.sh` | Same plus correctness hashes (used to prove HLE changes nothing). |
| `resume.py TAG SAVE [--runs N] [--eager] [--warm]` | Restore timings: running, first new frame, ssh, Calculator. |
| `profile-macos.sh OUTDIR [DUR]` | `perf record` a running QEMU and bucket samples (generated code, emitters, helpers, TLB, dispatch, futex, timers, lavapipe, kernel). |
| `declines-macos.sh [OUT]` | Execution-weighted list of instructions the engine declined, disassembled, from the VM's `qemu.log` (needs `QEMU_MACL_STATS`). |
| `plugin/machot.c`, `profile-hle.py` | TCG plugin counting executions per TB, and per-function aggregation for picking HLE routines. |
| `run.py` | Shared helpers. |

Known rough edges (left as they were when measured): `ab-run.sh`/`ab-run-check.sh` hard-code the bench VM's `vmapple` uuid and call a `jitstat.py` QMP helper that is not included (that step only writes an error into its log); edit the uuid for your VM.
