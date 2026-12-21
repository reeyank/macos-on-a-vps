# Prior art, and what is actually new

We checked before claiming anything. Short version: **running macOS 27 on x86 is not new; our translation tier and our desktop checkpointing are.**

## macOS 27 on non-Apple hardware

| Project | What it does | Relation to us |
|---|---|---|
| [steelbrain/reims-vgpu](https://github.com/steelbrain/reims-vgpu), [qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu), [Ambrosia](https://github.com/steelbrain/ambrosia), metal2vulkan | QEMU `vmapple` + arm64 firmware + paravirtual Metal GPU; boots macOS 27 under KVM on Asahi and under TCG on x86 with a GPU | **The foundation we build on.** Not ours. |
| [merckhung/macos_gg_qemu](https://github.com/merckhung/macos_gg_qemu) | macOS 27 desktop under TCG with lavapipe, 8–12 vCPUs | Got to a GPU-less macOS 27 desktop before us. |
| [Snapintosh / osx-proxmox-next arm64](https://github.com/lucid-fabrics/osx-proxmox-next/blob/main/arm64/README.md) | One CLI, a TCG fork with a persistent translation cache, a 144-daemon quiet profile, snapshot restore (same host); 6–12 vCPUs, ~14–15 fps drag on 12 threads | Has one-command install, a quiet profile and snapshot restore before us. |
| [Stela](https://github.com/tylertms/Stela) | Bare-metal UEFI arm64e → x86-64 translation booting macOS 27 (NVIDIA-only, "very slow"; archived by its author) | Whole-system arm64 macOS translation on x86 was shown here first, outside QEMU. |
| [GoldenGate-VM](https://github.com/JeanxPereira/GoldenGate-VM) | macOS 27 VM under WSL2 | Another x86 route. |
| [Anathema](https://github.com/summythq/anathema), [Liberator](https://github.com/nullmoth/liberator) | Apple's Intel kernel + recompiled/interpreted arm64 userland | Different route; excluded by our "pure guest" rule. |
| OpenCore-Patcher-GoldenGate | Hand-patched x86_64 build of macOS 27 | Not the shipped arm64 OS. |

## Translation

| Work | Relation |
|---|---|
| QEMU TCG | Our fallback and test oracle. |
| HQEMU (CGO 2012), QEMU control-transfer/softmmu rework (2015) | Speed-ups of QEMU translation: 1.4–2.4×. Bounds what to expect. |
| "Foregoing the IR" (arXiv 2501.03427, 2025) | Proposes a direct-translation third engine inside QEMU; synthetic user-mode PoC, no OS. **The idea predates us; a working system-mode tier booting a real OS does not, as far as we found.** |
| Maclator, rebar, AArchX | User-mode arm64 app translators on macOS hosts. |
| Rosetta 2, Prism, FEX, Box64, Houdini, ndk_translation, Dynarmic | User-mode translators, mostly the other direction. Dynarmic was evaluated and rejected (missing PAC, LSE, system instructions, precise faults). |

## Checkpointing

| Work | Relation |
|---|---|
| DMTCP, its KVM/QEMU plugins (2012) and OpenGL record-replay (2013) | DMTCP-with-VMs and DMTCP-with-GL are not new. Our patches (memfds, fcntl64, timer tids, lazy userfaultfd restore, time namespace) are. |
| QEMU migration / savevm | Refused by reims-vgpu at the desktop. |
| Apple Virtualization.framework save/restore (macOS 14+) | Same host only, Apple hardware only. |
| Snapintosh snapshot restore | Same host. |

## So what is new

1. **QEMU_MACL** — a custom arm64 → x86-64 direct translation tier inside QEMU *system mode*, replacing TCG per block with TCG as differential oracle, booting Apple's shipped arm64 XNU + dyld shared cache + macOS 27 userland, and beating TCG (1.78× boot).
2. **Lazy checkpoint/restore of a live macOS desktop including the software-GPU state**, 6.3 s to a new frame in a fresh process, movable between hosts.
3. Narrower: macOS 27 on a **4 vCPU / 16 GB GPU-less** box, which is a smaller envelope than the other GPU-less projects we found.

**Not claimed:** first macOS 27 on x86, first one-command install, first quiet profile, first snapshot resume, any GPU/Metal translation, any 10× breakthrough.

Survey done 2026-12-21; this space moves fast, so corrections are welcome.
