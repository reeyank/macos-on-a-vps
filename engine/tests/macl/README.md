# tests/macl: differential testing of the MACL tier against TCG

    tests/macl/run-all.sh [--long] [--seed N] [--cases N] [--len L] [class...]

run-all.sh runs every class in user mode (the files in templates/ plus the `mixed` pseudo-class), then in
system mode with 4K and 16K granules and 1 and 2 vCPUs (300 cases each, 500 for mixed, x10 with --long;
--no-system skips it). ~2.5 min for the default set. The 2-vCPU run is a
different code path, not SMP stress: QEMU gives TBs CF_PARALLEL only when max_cpus > 1, so atomics and
exclusives take the locked host-instruction path instead of the serial one (the second vCPU stays powered
off).

Per class: generate N random cases (default 1000 cases of 24 instructions; --long: 20000 x 64), run them
in one qemu-aarch64 process three ways (TCG, QEMU_MACL=1, QEMU_MACL=1 QEMU_MACL_PRECISE_FLAGS=1; all with
QEMU_PAUTH_FAST=1 and -cpu max), compare every field, reduce up to 3 distinct failures per class, print
`class: N cases, M mismatches (...)`, exit non-zero on any mismatch. Same seed -> same cases.
"body X% of N insns" is the share of the generated test instructions the tier translated (not declined).

Reproducers: `$MACL_WORK/difftest/out/repro-<class>-<case>.{txt,json}`;
`python3 tests/macl/macldt.py replay <file>.json` re-runs one three ways.
Proof that a divergence is caught: `MACL_DT_SELFTEST=1 tests/macl/run-all.sh int` runs the MACL modes with
-cpu cortex-a57 (no CSSC/FlagM), which must report mismatches reduced to single instructions.

## How a case runs (user mode)

- runner.c (static arm64, built on first use into $MACL_WORK/difftest/runner) maps a 16 KB code slot per
  case at 0x40000000 + 16K*i and an arena at 0x20000000 with PROT_NONE guard pages on both sides
  (128 KB for ldst, 4 KB otherwise), seeded per case.
- Generated code per case: prologue (loads NZCV, FPCR, FPSR, TPIDR_EL0, V0-V31, SP, X0-X27, X29, X30 from
  the state block at X28), body, epilogue (stores all of it back, returns via `ret`), then called
  subroutines, then a literal pool. X28 is the state pointer: templates never write it.
- Output per case: signal info (0 if none), X0-X30, SP, NZCV, FPCR, FPSR, TPIDR_EL0, V0-V31, arena hash.
  A fault (SIGSEGV/BUS/ILL/TRAP/FPE) is dumped from the signal frame (alternate stack), so faulting
  accesses are compared too: si_code, fault address, pc and the full register file.
- Comparison: everything must be equal, except NZCV in plain QEMU_MACL=1 mode when the case faulted
  (accepted imprecision, 01-core-abi.md). Precise mode compares NZCV everywhere.
- Reduction: all prefixes of a failing case run as one batch to find the first instruction whose inclusion
  diverges; TCG's state (and arena) just before it becomes the input of a single-instruction case. If that
  alone does not diverge (register-cache or flag-liveness context), the failing prefix is shrunk by
  chunk removal to a minimal sequence. Setup instructions (base/index/branch-target materialisation)
  stay attached to their instruction.

## System mode (sys/)

`macldt.py run CLASS --system 4k|16k` runs the same generated cases on a bare-metal harness
(sys/start.S, sys/sysrunner.c; built on first use into $MACL_WORK/difftest/sysrunner.elf) under
`qemu-system-aarch64 -M virt,gic-version=3 -cpu max`, three ways, output on the PL011.
- MMU on, 4K granule (39-bit VA) or 16K granule (36-bit VA); test code at VA 0x10000000 (read-only,
  executable at EL0 and EL1), arena at VA 0x20000000 with unmapped guard pages, state block at 0x30000000.
- Per case (random flags): run at EL1 (epilogue returns into the harness) or EL0 (ERET in, the epilogue
  returns to an `svc #0xd7` trampoline); one of two page-table sets with per-case ASIDs (1-8, nG
  mappings, no TLBI on switch); 20% of cases first remap arena page 0 to another physical page and
  invalidate with TLBI VAE1IS / ASIDE1IS / VMALLE1IS / VALE1 (a stale translation shows as an arena-hash
  or register mismatch).
- The virtual timer (GICv3 PPI 27) interrupts every ~48 us while cases run, at EL0 and EL1; the handler is
  transparent, so asynchronous interrupts land at arbitrary block boundaries.
- Traps are dumped from the exception frame: sig = 0x100 | ESR.EC, si_code = ESR.ISS, fault_addr = FAR
  (for aborts), fault_pc = ELR. So data-abort syndromes (ISV/SAS/SRT/WnR) are compared too.
- Reduction in system mode finds the first divergent prefix and shrinks it (no single-instruction step,
  because the bare-metal runner does not dump the arena).

## Template format (templates/<class>.tmpl)

One line per decode pattern (a64.decode is the source):

    NAME | ENCODING | CONSTRAINTS | reject: PYTHON-EXPR

- ENCODING: tokens MSB first, totalling 32 bits. `0`/`1` runs are fixed bits, `x` is a free bit,
  `name:W` is a W-bit field.
- CONSTRAINTS (space separated):
  - `f=3`, `f=0-7`, `f=1,2,5`, `f!=3`: allowed values (default: random over the width, biased to edges
    0, 1, max, max-1, top bit).
  - register roles: `r` read, 31 = XZR; `rsp` read, 31 = SP; `w` write, 31 = XZR; `wsp` write, 31 = SP;
    `v` vector register; `wn` written, never 31. Written registers never get X28.
  - `base`: address base; the generator materialises it (movz/movk, or via X27 for SP) to point into the
    arena, at 16/8/4/2/1-byte alignments; 1.2% land near the arena end and 0.5% near its start so some
    accesses cross into a guard page and fault, 0.3% far away.
  - `base:N`: as `base`, always N-byte aligned (exclusives and atomics use base:16; they still fault
    near the arena edges).
  - `idx`: index register, set to 0..1023 (90%) or small negative (10%; faults with UXTW).
  - `tgt`: indirect-branch register, set by an ADR to a later instruction just before; `x30=tgt` does the
    same for an implicit register (RETAA).
  - `t26`, `t19`, `t14` (offset field at bits 0/5/5): forward branch target inside the sequence (or the
    end). `lit19`: PC-relative literal in the case's literal pool.
  - `weight=N`: relative frequency (default 1).
- `reject:` a Python expression over the field values; the instance is redrawn when it is true. Use it for
  unallocated or CONSTRAINED UNPREDICTABLE combinations (for example `rt == rt2` on loads with writeback).
  Helper available: `logimm_ok(sf, N, imms)`.
- Branch class: branch templates are mixed with int templates as filler, plus generated macros: calls
  (BL or ADR+BLR to a subroutine that RETs, directly or via a copy of LR) and bounded loops
  (movz X27,#k; body; sub; cbnz). Branch targets never land inside a setup group or a loop.

Templates fp.tmpl, simd.tmpl and simd-fp.tmpl were generated from a64.decode in a separate test-generation
pass and reviewed here.

## Coverage table

`python3 tests/macl/coverage.py [--per N] [--out FILE]` parses a64.decode, draws N (default 6) random
instances per pattern that decode to it (first match in file order), runs each as the first instruction of
a block under QEMU_MACL=1 QEMU_MACL_DEBUG=1, and writes the per-pattern table (yes / partial / no, with a
declined sample) to ~/macos27/eng/coverage.md (~10 s). FEAT_MOPS instances run last: TCG's user-mode SET*
with an arena-sized count does not stop at the PROT_NONE guard page and overwrites later cases' code.

`mixed` is a pseudo-class: it draws from every template in every class at once (no file of its own),
each class drawing equally often.
Repeated registers, flags and FPCR/FPSR state carry across classes inside one block, which
single-class cases do not exercise. It is in the default run-all set; `run-all.sh --no-system mixed`
runs it alone.

Check templates: `python3 tests/macl/macldt.py check-templates -v [class]` decodes one instance of every
template through objdump.
