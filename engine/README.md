# engine/ — the MACL arm64 → x86-64 tier for QEMU

Write-up: [docs/engine.md](../docs/engine.md). Design spec: [spec/](spec/).

| Path | What |
|---|---|
| `patches/qemu/` | 225 patches, `git am` in order on [steelbrain/qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu) at the commit in `patches/qemu/UPSTREAM`. **GPL-2.0-or-later**, like QEMU. 0001–0008 import the kernel-floor patch, our TCG speed-ups and the vmapple aes/rtc vmstate; the engine starts at 0011. |
| `build-engine.sh` | Build that QEMU for macOS use and install it as reims-ctl's `qemu/current` (called by `scripts/macos27-vps.sh build`; `list`, `use <id>` switch builds). |
| `scripts/setup.sh` | Engine development without macOS: clone, apply the series, build `qemu-system-aarch64` + `qemu-aarch64`, build the Linux test guest (into `~/macos27/eng`; override `MACL_WORK`). `scripts/build.sh` rebuilds. |
| `tests/smoke.sh` | The gate: user-mode equality, Linux boot at smp 1/4, coverage, differential tests. |
| `tests/macl/` | Differential test generator and harness vs TCG (user and bare-metal system mode). [README](tests/macl/README.md). |
| `tests/hle/`, `tests/guest/`, `tests/user/` | HLE tests, the tiny arm64 Linux guest, a user-mode workload. |
| `spec/` | Architecture decision record, core ABI contract, tier-2 design, HLE design. |

Quick check of the series without building:

```bash
git clone https://github.com/steelbrain/qemu-reims-vgpu q && cd q
git checkout -b macl 6770eb3195623444f7624ec2c86f2d998f54af14
git am ../engine/patches/qemu/*.patch
```

Vocabulary in commit messages and the spec: a *seam* is one module of the engine with an owner and an interface (int, ldst, mem, tlb, dispatch, sys, fp, simd, simd-fp, tier2, hle, difftest); a *track* is a line of investigation in the project.
