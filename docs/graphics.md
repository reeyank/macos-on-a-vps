# Graphics: Metal on a CPU

macOS's compositor, WindowServer, renders through Metal. On a box with no GPU the path is:

```mermaid
flowchart LR
    WS["WindowServer<br/>(guest, Metal)"] --> PV["reims-graphics-pci<br/>paravirtual GPU"]
    PV --> M2V["metal2vulkan<br/>Metal → Vulkan"]
    M2V --> LVP["Mesa lavapipe<br/>Vulkan on CPU threads"]
    LVP --> FB["Framebuffer<br/>(QMP screendump)"]
```

All of this is steelbrain's reims-vgpu stack plus Mesa; we integrated and measured it, we didn't write it. Two practical notes from bring-up: Ubuntu 24.04's Mesa 25.2.8 lavapipe hung in WindowServer's first shader, so the script installs Mesa 26.3 from the kisak-mesa PPA; and macOS's 10-minute display sleep fired before an emulated first login drew anything, after which the display never woke — the payload disables display sleep.

## Where a frame's time goes

Measured on the engine during a Finder window drag (1280×800, 60 Hz requested, settled desktop):

| | Value |
|---|---|
| Presents per second | 7.5–7.8 drag, ~6.5 scroll (TCG: ~5 drag, ~3 scroll) |
| Present interval p50 | ~105 ms = ~62 ms guest producing the frame + ~40 ms lavapipe rendering it, serialized |
| CPU per drag frame | ~0.39 CPU-s: guest vCPUs 74%, lavapipe 12–14%, QEMU main loop + metal2vulkan ~9% |
| Box utilisation during drag | ~3.7 of 4 cores busy |
| Guest processes during drag | WindowServer ~85%, Finder ~80%, fontworker 31–38%, HID drivers ~30% |

So frame rate is bound by **total CPU on a 4-core box, about 3:1 guest emulation vs. host rendering**. Even with rendering free, the guest alone produces ~16 frames/s.

## Levers we tried

| Lever | Result |
|---|---|
| `LP_NUM_THREADS=2` | no change |
| `LP_NATIVE_VECTOR_WIDTH=512` (AVX-512 lavapipe) | QEMU dies at the first pipeline compile (Mesa 26.3.2 / LLVM 21) — don't |
| Reduce Transparency + Reduce Motion | visibly applied, no measurable fps change (inside ±15–20% boot-to-boot spread) |
| 15 Hz refresh cap | no change |
| Static wallpaper instead of the video "Aerials" wallpaper | large idle-CPU win (the video decoder ate ~180% CPU at idle) — kept |

## Where the remaining wins are

- **Guest side (74%):** the translator's per-frame cost and steady background churn (`fontworker` alone is a third of a core during a drag).
- **Out-of-band cursor:** a software cursor forces full-screen recomposites; verifying the guest uses the hardware cursor path is cheap and potentially the biggest UI lever.
- **A compositor fast path:** recognise WindowServer's plain copy and src-over blend passes and run them with an AVX2 blitter instead of lavapipe's tile rasteriser (bounded at ~25% of the box during a drag).
- **Stop copying:** one boot showed 2.11 GB of texture over-copies and 562 MB of read-only page copies inside reims-vgpu; 12.6 s of cold pipeline compiles that a disk cache would remove.

See [roadmap.md](roadmap.md) and [findings.md](findings.md) for why none of this reaches 60 fps.
