# Tier-2: trace optimizing recompiler ("macl2"): design decision (locked 2026-12-20 17:58 UTC, lead engine)

Status: design spec, written before implementation (pass 1 and the vreg allocator have since landed, opt-in). The
implementer starts when it lands; nothing here overrides 00-architecture / 01-core-abi
except where it adds to them.

## Why, and what it must win

Tier 1 already removes the two structural costs of TCG: no TB lookup on linked edges, and inline TLB
probes. What is left in tier 1's own numbers (core-regs, 17:47):

- registers reload and spill at every TB boundary; the register cache does not survive a block edge
  except for the pinned set (core-regs step 1: x0,x1,x2,x19,x20,SP);
- NZCV is materialised into env whenever a block ends on a path whose successor reads flags, so a
  cmp/b.ne loop pays ~17 x86 instructions + 4 stores per iteration;
- per-instruction address arithmetic is not folded into the access; block-head interrupt checks repeat
  inside loops; constant guest PCs are re-materialised; cmp+b.cond is emitted as cmp + jcc + two exits;
- dispatch and stubs still cost on indirect/call-heavy code.

Tier 2 compiles a hot *trace* (a linear path across several blocks) as one unit, with trace-wide register
allocation and flag state, so those costs disappear across the whole loop or call chain. Target: 3–6x TCG
on the M2 userland workloads; tier 1 stays as the cold path, the fallback and the differential reference.

## Central decision: the IR is the tier-1 encoder, recorded

Do NOT write a second instruction frontend and do NOT write a new semantic IR. Every A64 instruction's
semantics in this engine is already an emitter in a64-*.c that drives macl-x86.h. Those emitters are
diff-tested against TCG. Tier 2 reuses them unchanged.

Mechanism: **recorded x86-VM**. Add to MaclCtx a recorder pointer (c->rec). Each x_* function in
macl-x86.h keeps its signature and gains a first line "if (c->rec) { record(c->rec, OP, ...); return; }",
so an x_* call appends an IR op instead of bytes. The register cache, in recording mode, hands out
*virtual register ids* rather than host register numbers:

- Guest-register vregs: ids 16..47 name guest X0..X31 in the current definition; a new definition from
  macl_wx is a new SSA-ish version. id 48+ are temporaries the recorder creates.
- Fixed physical ids 0..15 (RAX..R15, minus RSP and RBP) appear only where tier-1 code hardcodes them:
  HR_ENV (RBP), the per-instruction scratch (RAX, RCX, RDX), and cross-instruction temporaries the
  emitters keep in a host register on purpose (for example the accumulator in a multi-insn sequence).
- The IR op is a small enum with up to 4 operands, each one of: vreg, phys, mem(base, index, shift,
  disp), imm64, label, or a helper/reloc reference. The op set is exactly the x86 forms macl-x86.h
  already emits (about 150 kinds); labels and relocations (x_jcc/x_jmp/x_patch_here, rip-relative
  lea/call, patches into c->tb fields) become explicit label/reloc operands.
- Byte emission is the *only* thing tier 2 changes at the bottom. A final emitter turns IR back into
  x86 bytes through the existing x_* byte encoder after allocation.

Audit before recording works: seam code calls x_e8/x_e32/x_e64/x_patch_here directly in a few places
(the softmmu stub return address, the stats counter, the BTYPE hint edits, masked immediates). Convert
each of those to a named encoder helper first (a tier-1 cleanup commit; the differential gate must stay
green). The audit command is "grep -n 'x_e8\|x_e32\|x_e64\|x_patch_' target/arm/tcg/macl/a64-*.c
target/arm/tcg/macl/macl-mem.c target/arm/tcg/macl/macl-core.c | grep -v 'macl-x86.h'".

## Traces

- Hotness: each tier-1 TB gets a 32-bit execution counter in its prologue (only when QEMU_MACL_T2 is on;
  one add on a TB-private word, no shared cache line with other TBs). At the threshold (default 2000,
  QEMU_MACL_T2_HOT overrides) the counter code jumps to a small C stub that asks the tier-2 compiler for
  a trace at this TB and pc and patches the TB's trace-hook.
- Trace formation: starting from the TB's start pc, walk the tier-1 side: decode the same block
  boundaries, follow direct edges (b, b.cond both ways where the target is on the same page/set,
  cbz/cbnz/tbz/tbnz, bl so returns are visible) up to 1–3 guest pages and about 256 guest instructions,
  or until an indirect branch, a helper that exits, a decline, a regime change (the dc flags differ
  from the start TB's), or a call to anything not on the same page set. Every conditional branch inside
  the trace becomes a guard: taken or not taken, with a side exit at the fall-through or the target.
  Loops that end at the trace start become a back-edge to the trace entry (the hot path).
- Recording one instruction: set c->rec, run the normal tr_insn() with the same MaclCtx (so mapping,
  discharge and helper selection are identical), reset the per-instruction pin state as tr_insn does.
  An instruction whose emitter returns false ends the trace before it.
- Trace ABI: a trace enters with the same register contract as a tier-1 hot entry (cold entry stub
  loads pins from env, then jumps to the trace's entry point with the trace's own entry convention;
  the trace body itself does its own prologue/epilogue). Exits spill all allocated guest vregs whose
  value is newer than env, materialise flags if they are held lazily, set env->pc, and then use the
  same exit stubs as tier 1 (linked goto_tb, inline jump-cache probe/slot, lookup helper).
- Interrupt check: the block-head icount_decr check is kept at the trace entry and at each loop
  back-edge only (not per block inside the trace); a taken request exits through a side exit to the
  main loop as tier 1 does.
- Tier-1 cleanliness: a side exit is allowed to jump into any tier-1 TB (hot or cold entry) or TCG TB
  because it has spilled to env and linked through the standard exit machinery.

## Allocation and optimization passes (in order of payoff)

1. Copy/rename and coalescing: vregs map to host registers; eliminate mov chains the emitters emit
   around aliasing (Rd==Rn etc.). Spill at uses, reload near uses; the pinned guest regs keep their
   homes for the whole trace as tier 1 already does.
2. Memory-access folding: mem(base=vreg, index, shift, disp) becomes [phys + disp] when the base is
   in a register; lea sequences the emitters produce for each access (macl_mem_* compute the address
   in RAX via x_lea before probing) fold into the probe's addressing mode and a scratch register
   recycled from the trace's dead vregs.
3. Flags over the trace: keep the tier-1 lazy-EFLAGS model (MFL_HOST with kind MFK_SUB/ADD/LOGIC),
   but across the whole trace: a flag-setting op whose result flags are dead before any reader is
   emitted without flags (use flag-neutral forms; the emitters already choose those when
   macl_flags_clobber is called; the recorder keeps the effect metadata in the IR so the pass can drop
   cmp/test whose consumers are dead). cmp/b.cond and cmp/csel/ccmp fold to one jcc/cmov. A side exit
   whose flags are live materialises only then.
4. Guest-PC elimination: env->pc is dead inside the trace except before helper calls that may raise.
   Absolute guest PCs (ADRP/BL/literals) stay as constants (tier 1 already embeds them).
5. Block-head duplication removal: interrupt checks, BTYPE stores that only matter at trace entry.
6. Peephole: redundant setcc/movzx pairs, test after flag-setting ops, add+shift into lea, sign/zero
   extension elision for 32-bit W-register results (an x86 32-bit op already zero-extends).

Passes 1–3 are the ones the tier-1 numbers say pay; 4–6 are polish. Do not start 6 before 1–3 measure.

## Objects, linking and invalidation

- A Trace is malloc'd: {start_pc, tb_flags, code (in the existing code_gen buffer so all TB bookkeeping
  works), guest page set, entry pointer, side-exit table, per-exit link cells}. Traces are registered
  in a global list owned by macl2.
- Entry hook: each tier-1 TB's cold entry begins with a fixed 8-byte patchable jump "jmp rel32 body"
  whose body is the tier-1 cold code; the trace hook patches the displacement to the trace's cold
  entry (the trace loads its own pins). Patching is a single aligned 4-byte store to the displacement,
  the same technique QEMU uses for goto_tb. Hot entries from other TBs also go through this jmp.
- Invalidation: any page invalidation (tb_invalidate_phys_page_range, code write, TB flush, regime
  flag change, QEMU_TLB_* flush that changes dc) scans the trace list and for every trace covering an
  affected page or flag unpatches its hook back to body and marks it dead (its code becomes
  unreachable; memory is reclaimed only at the next code buffer flush). Links from other traces into a
  dead trace must be unlinked: side exits do not link directly into a trace entry unless the link is
  registered in the trace's incoming-link list (QEMU's jmp_list mechanism for TBs does this; reuse it by
  representing a trace as a synthetic TranslationBlock for linking purposes: pc = start pc, tc.ptr =
  trace entry, jmp_reset_offset slots, and insert it in the page lists as a multi-page TB). The exact
  TB-plumbing approach (synthetic TB with page set vs own list) is the implementer's call: the
  contract is that no path may enter a dead trace and page invalidation is never missed.
- Unlinking races with running vCPUs are the same class as goto_tb's: patch only through
  tb_target_set_jmp_target-equivalent atomic stores.

## Verification

- tests/smoke.sh must stay green with QEMU_MACL_T2=0 (default off until the flag flips) and
  QEMU_MACL_T2=1, and the differential gate must run with QEMU_MACL_T2=1 as an additional mode
  (run-all.sh gains a fourth comparison configuration once the flag exists; ask difftest).
- All 7 classes plus mixed, user and system, 4K/16K, smp 1 and 2, both flag modes; a long sweep of
  each class with seeds 1..4 at 20k cases.
- Linux guest smp=4 boots x10 with T2 on, plus a loop of 500 self-modifying-code executions (a small
  guest test that writes an instruction and runs it) to exercise trace invalidation.
- Benchmarks: the core-regs track's ireg kernels, the tcg-speed track's bench.c (call, syscall, int, fp, mutexN), auser-space
  suite built with aarch64-linux-gnu-gcc -O2 (coreutils-like text, zlib level 6, sha256, bzip2, qsort
  on a million records); report tier-1, tier-2 and TCG times and the trace coverage.

## Order of work (each step a submitted series, gate green)

1. Encoder audit: named helpers for every raw byte emission in seam files (tier-1 cleanup).
2. Recorder: c->rec, virtual register ids from the cache, IR op table, the "record and re-emit without
   optimization" path proves identical code (compare bytes with QEMU_MACL_T2_DUMP for tier-1 output).
3. Trace finder and guard/side-exit synthesis; single-block traces first, then loops, then call chains.
4. Linear-scan allocation and pass 1; then memory folding (pass 2); then flags (pass 3).
5. Hotness counter, trace hook, invalidation, linking; then enable by default.
