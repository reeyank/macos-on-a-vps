# Documentation

The write-up of the research project, roughly in reading order.

| Doc | What it covers |
|---|---|
| [getting-started.md](getting-started.md) | Host requirements, the one-command run, every stage and knob, using the guest, running on the engine, what has and hasn't been re-verified. |
| [architecture.md](architecture.md) | The whole stack from Apple's kernel down to the VPS, and why each layer is there. |
| [engine.md](engine.md) | MACL, our arm64 → x86-64 translation tier inside QEMU: design, coverage, testing, knobs. |
| [save-restore.md](save-restore.md) | Checkpointing a live macOS desktop (GPU included) and lazily restoring it in seconds. |
| [graphics.md](graphics.md) | Metal on a CPU: the reims-vgpu → metal2vulkan → lavapipe path and what limits frame rate. |
| [benchmarks.md](benchmarks.md) | Every headline number, how it was measured, run-by-run tables. |
| [findings.md](findings.md) | What we learned: where the CPU time goes, why there's no 10× trick, why 60 fps isn't reachable here. |
| [prior-art.md](prior-art.md) | Who did what before us, and what is and isn't new in this project. |
| [roadmap.md](roadmap.md) | What we'd do next and what each step is likely worth. |
| [journal.md](journal.md) | How the two days went, in order. |
| [faq.md](faq.md) | Short answers to the obvious questions. |

Deeper engineering notes live next to the code: [engine/spec/](../engine/spec/), [scripts/snap/README.md](../scripts/snap/README.md), [engine/tests/macl/README.md](../engine/tests/macl/README.md).
