# Architecture

```mermaid
flowchart TB
    subgraph G["Guest — Apple macOS 27.3, arm64, as shipped"]
        A1["Apps, Finder, Dock"] --> WS["WindowServer (Metal)"]
        A1 --> K["XNU arm64 kernel<br/>(SIP on, auxiliary kext collection via Ambrosia)"]
        WS --> K
    end
    subgraph Q["One Linux process: QEMU (qemu-reims-vgpu fork + our patches)"]
        FW["Ambrosia firmware + vmapple machine model<br/>(AES, RTC, virtio block, USB HID, …)"]
        CPU["CPU emulation<br/>MACL tier: arm64 → x86-64 blocks<br/>TCG: fallback per block + test oracle"]
        MMU["Software TLB<br/>16K-native, ASID-banked"]
        GPU["reims-graphics-pci<br/>paravirtual Apple GPU"]
        M2V["metal2vulkan runtime"]
        CPU --- MMU
        GPU --> M2V
    end
    LVP["Mesa lavapipe — Vulkan rasterised on host CPU threads (LLVM JIT)"]
    D["Patched DMTCP: checkpoint the whole process,<br/>restore lazily via userfaultfd"]
    H["Host: x86-64 Linux, 4 vCPU, 16 GB, no KVM, no GPU"]
    K --> FW
    K --> CPU
    WS --> GPU
    M2V --> LVP
    Q -. checkpoint/restore .- D
    CPU --> H
    LVP --> H
```

## Layers, bottom up

**Host.** An ordinary x86-64 Linux VM. No hardware virtualization means every guest instruction is translated in software; no GPU means every pixel is rasterised on the CPU. The same four cores run the guest's CPUs, the GPU, and QEMU's device emulation.

**QEMU `vmapple` + Ambrosia (steelbrain).** macOS 27 is Apple Silicon only, so the guest must be arm64. QEMU's `vmapple` machine models the virtual Mac that Apple's own Virtualization.framework presents, and steelbrain's [qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu) fork with the Ambrosia firmware boots Apple's restore images on it. Ambrosia can also load an auxiliary kext collection and patch the kernel in memory with SIP left on, which we use for experiments (e.g. `scripts/tools/kc-patch.py`).

**CPU: MACL tier inside TCG (ours).** QEMU's TCG translates guest code a *translation block* (TB) at a time. MACL hooks TB generation: for each block it tries to compile the arm64 code directly to x86-64; anything it doesn't handle, it declines, and TCG compiles that block instead. Both emit ordinary TBs on the same CPU state, so devices, interrupts, exceptions and migration are untouched. TCG also serves as the oracle for differential tests. Details: [engine.md](engine.md).

**Memory: software TLB.** Every guest load/store is translated through QEMU's softmmu TLB. We made it 16K-page aware (macOS uses 16K pages), ASID-banked (context switches no longer flush everything), and cheaper to fill and invalidate. A host-MMU design was prototyped and rejected for now (see [findings](findings.md)).

**GPU: reims-vgpu → metal2vulkan → lavapipe (steelbrain + Mesa).** WindowServer draws through Metal. The paravirtual GPU device carries Metal commands to the host, metal2vulkan turns them into Vulkan, and lavapipe runs Vulkan on the CPU. On a GPU-less box this is the only way to get a composited desktop. Details: [graphics.md](graphics.md).

**Checkpointing: DMTCP (patched, ours).** Because the GPU is just CPU memory inside the QEMU process, the whole process can be checkpointed — guest RAM, device state, Vulkan objects, even LLVM-JITted shader code — and brought back at the same addresses. Details: [save-restore.md](save-restore.md).

**Guest-side tooling (ours).** An offline Setup Assistant skip writes a user, SSH, auto-login and a handful of first-login fixes straight into the APFS Data volume from a tiny Linux helper VM (`scripts/skip-setup/`). A root LaunchDaemon "freezer" stops non-essential daemons once the desktop is up (`scripts/golden/freezer/`).

## Why this shape

- **Why not an x86 macOS?** There is none for 27. Routes that run an Intel macOS 26 kernel under macOS 27 userland exist (Anathema, Liberator) but break the "pure guest" rule we set.
- **Why inside QEMU, not a new emulator?** QEMU already boots macOS via `vmapple` and steelbrain's work. A new emulator would have to re-earn every device and the boot path before measuring anything. Inside TCG, the engine booted Linux on day one and grew coverage by measurement, with TCG catching every mistake.
- **Why not Dynarmic or another existing JIT?** At the time we checked, Dynarmic lacked 231 of 874 A64 instruction forms we needed (all of PAC, LSE atomics, LDAPR, ERET, system instructions) and had no precise mid-block faults, which a full-system emulator needs.
- **Why DMTCP, not QEMU's own migration?** reims-vgpu refuses to migrate once WindowServer has created GPU objects (it can't recreate them at the same GPU addresses). DMTCP sidesteps the problem by saving the process, not the device.
