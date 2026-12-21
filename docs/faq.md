# FAQ

**Is this real macOS?**
Yes — Apple's arm64 macOS 27.3 restored from Apple's own IPSW, arm64 kernel included, unmodified on disk apart from the offline setup payload (a user account, SSH, auto-login, a few preferences and two LaunchDaemons).

**Does it need KVM, a GPU, or a Mac?**
No. Everything is emulated in software on an x86-64 Linux box. The tested envelope is 4 vCPU / 16 GB / 65 GB.

**Is it usable?**
For scripted jobs, CI-style tasks, or occasional interactive use over screenshots, yes. For daily desktop use, no: boot ~4 min (or ~6 s from a saved desktop), app launches 25–35 s, ~8 fps window drags.

**Why not just use an Intel macOS?**
There isn't one for macOS 27. We also chose not to run Apple's Intel macOS 26 kernel under macOS 27 userland (other projects do); we wanted to see how far the shipped arm64 OS could go.

**Why is it so slow?**
Every arm64 instruction is translated to x86-64 in software, every memory access goes through a software TLB, every pixel is rasterised on the CPU, and macOS does a lot of background work that emulation makes expensive. See [findings.md](findings.md).

**Will a faster translator fix it?**
Partly. The realistic ceiling for engine work is ~2–3× over today; the rest has to come from making macOS do less and from the UI pipeline. See [roadmap.md](roadmap.md).

**Can I get 60 fps?**
Not on a CPU-only VPS, by our analysis. 20–35 fps smooth-feeling 2D looks reachable with more work.

**Can I move a running Mac between servers?**
Yes, with `export`/`import`, if the target has the same CPU features, Mesa build, user name and paths.

**Is this legal?**
Apple's licence only permits macOS virtualization on Apple hardware, so running it on a VPS is outside the licence. This repo contains no Apple software and is published as research into emulation and checkpointing. Don't use it to violate the licence. Not legal advice.

**Which macOS versions work?**
Developed and measured on 27.3 (26C62). The script fetches Apple's current IPSW; newer 27.x builds will probably work but are untested.

**Can I use the engine for something other than macOS?**
Yes — it is a QEMU patch series. It boots arm64 Linux on `-M virt` and runs `qemu-aarch64` user-mode programs; that's how the differential tests run.

**Who made this?**
A small team over two days in December 2026, building on steelbrain's reims-vgpu stack, QEMU, DMTCP and Mesa. See [Credits](../README.md#credits).
