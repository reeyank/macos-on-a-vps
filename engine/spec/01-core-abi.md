# Core ABI: what every seam codes against

Source of truth: target/arm/tcg/macl/macl.h and macl-x86.h. This file explains the rules behind them.
The working examples are the skeleton seams (a64-int.c, a64-branch.c, a64-ldst.c, macl-mem.c).

## A block

macl_translate() is called for every TB before TCG. It decodes the TB flags into c->dc (QEMU's DisasContext:
mmu_idx, current_el, fp_excp_el, tbid, isar features via dc_isar_feature(aa64_xxx, &c->dc)), then calls one
seam function per instruction:

    bool macl_tr_<seam>(MaclCtx *c);   /* c->insn, c->pc, c->idx are set */

- Return true after emitting code for the instruction.
- Return false if you do not handle it. The driver rolls back everything you emitted and every cache change
  you made, ends the block before this instruction, and TCG takes over from this pc. Returning false is
  always safe and always correct. Decide before you emit side effects you cannot describe (there are none:
  rollback restores c->st, c->p and the goto_tb slots).
- A block never crosses a guest page and ends at the first control transfer.

Blocks are real TranslationBlocks. Guest state is CPUARMState, exactly as TCG keeps it, at every block
boundary: all 31 X registers and SP in env->xregs[], NZCV in env->NF/ZF/CF/VF in QEMU's format, env->pc set.
That is what makes TCG TBs and MACL TBs chain into each other freely.

## Host registers

| Host | Role |
|---|---|
| RBP | CPUARMState * (HR_ENV). Never write it. |
| RSP | host stack, 16-byte aligned inside a block. Do not push/pop across a helper call. |
| RAX, RCX, RDX | scratch for the seam. Never hold guest registers. |
| RBX, R13–R15, R12 (system mode only) | guest register cache, callee-saved |
| RSI, RDI, R8–R11 | guest register cache, caller-saved |
| XMM0–XMM15 | free for the fp and simd seams (the fp seam owns the vector cache) |

## Guest GPR cache

    int macl_rx(c, g)    host reg holding guest g, loaded, read-only
    int macl_wx(c, g)    host reg you will fully overwrite (all 64 bits), marked dirty, NOT loaded
    int macl_rwx(c, g)   loaded and marked dirty

g is 0..30 for X0..X30 and 31 for SP. The cache never represents XZR: when an encoding means XZR, the seam
handles the zero itself.

Rules:
1. A 32-bit x86 operation zero-extends, which is exactly A64 W-register semantics. A value handed to
   macl_wx must leave all 64 bits correct.
2. Registers obtained in one instruction stay valid until the instruction ends (they are pinned).
   Across instructions, always ask again.
3. Take sources with macl_rx before the destination with macl_wx. If Rd == Rn you get the same host reg;
   your emission must cope with that aliasing.
4. No control flow inside an instruction may skip a cache mutation. Acquire every register first, then
   emit internal jumps (x_jcc / x_patch_here).
5. Never hold a macl_wx result across macl_slow_begin: slow_begin stores "dirty" registers to env and
   would store garbage. Acquire destinations after the call (see macl_mem_load).

## NZCV

x86 EFLAGS hold guest NZCV lazily after a flag-setting instruction:

    macl_flags_set(c, MFK_SUB | MFK_ADD | MFK_LOGIC)   right after the x86 op that produced them
    int xcc = macl_cond(c, a64cond)                    x86 condition testing an A64 condition (or XC_ALWAYS/XC_NEVER)
    macl_flags_clobber(c)                              BEFORE emitting anything that trashes EFLAGS
    macl_flags_to_env(c)                               force env to hold them (EFLAGS stay valid)

- MFK_SUB: after sub/cmp; ARM C is the inverse of x86 CF. MFK_ADD: after add; C = CF.
  MFK_LOGIC: after and/test; C = V = 0.
- Every x86 instruction that writes EFLAGS (add, sub, and, or, xor, shifts, neg, imul, cmp, test, bt...)
  destroys the lazy flags. A guest instruction that does not set NZCV must either use flag-neutral x86
  (mov, lea, movzx/movsx, not, bswap, setcc, cmov, BMI2 shlx/shrx/sarx/rorx, mulx, pdep/pext)
  or call macl_flags_clobber(c) first. The first choice is faster: cmp ...; add ...; b.cond is common.
- macl_flags_clobber, macl_flags_to_env, macl_cond, macl_sync and macl_slow_begin may clobber **RCX only**.
  RAX and RDX survive them.
- If you read flags yourself (ADC, CCMP, CSEL with odd conditions), use macl_cond, or call
  macl_flags_to_env and read env->CF etc.
- Liveness: the driver knows, from macl_flags_effect(), whether NZCV is read after each instruction, and
  skips materialisation when it is dead. If you add an instruction that reads or writes NZCV in a way
  macl_flags_effect() does not know, tell the lead: an unknown reader is a silent bug. Unknown encodings
  default to "reads", which is safe.
- Accepted imprecision: flags that are dead on the straight-line path may be stale in env when a
  synchronous exception is taken. QEMU_MACL_PRECISE_FLAGS=1 turns the optimisation off; the differential
  suite runs both ways.

## Helper calls

Any call into C can raise a guest exception (longjmp out of the block) and clobbers caller-saved registers.

    macl_slow_begin(c);            /* NZCV and all dirty registers go to env; EFLAGS are dead from here */
    ... set up arguments in RDI, RSI, RDX, RCX, R8, R9 ...
    x_call_abs(c, helper);
    macl_slow_end(c, -1);          /* reloads cached registers that live in caller-saved hosts */

- After macl_slow_begin env is fully up to date, so load an argument straight from env with
  macl_arg_gpr(c, HR_RSI, g), or move it from a cache register before you overwrite that register.
- Target helpers have a prefix: use HELPER(name), not helper_name. Include "helper.h" and "helper-a64.h".
- Exception unwinding: QEMU finds the guest pc from the host return address. That works automatically for a
  call emitted in the instruction's inline code. A helper that takes an explicit retaddr (the softmmu
  load/store helpers) gets an address inside the inline code (lea reg, [rip]). If you call from an
  out-of-line stub, store env->pc (and exception.syndrome if the helper relies on it) before the call.
- insn_start word 2 (the data-abort syndrome hint) is 0 in the skeleton. The ldst seam owns making it
  match TCG's disas_ldst syndrome so ESR_EL1.ISS is identical.

## Exits

    macl_exit_goto_tb(c, dest_pc)                 direct, chained when QEMU's rules allow
    macl_exit_indirect(c, hr_with_pc)             computed target (hr may be RAX)
    macl_exit_cc(c, xcc, taken_pc, not_taken_pc)  conditional; EFLAGS must hold xcc when called

Each stores NZCV and dirty registers, sets env->pc and ends the block. A seam that raises an exception
through a helper (SVC, BRK, UDF) uses macl_slow_begin, stores env->pc, calls the helper, and sets
c->ended = true.

## Memory

    macl_mem_load(c, rt, size, sign, ext64)   address in RAX; rt = guest register or -1 to discard
    macl_mem_store(c, src_hr, size)           address in RAX; src_hr = a cache register or RDX

Both clobber RAX, RCX, RDX and the lazy flags state. Only the mem seam knows how an access is implemented;
ldst, fp and simd call these (and the vector variants the mem seam adds). Compute the address with lea so
flags survive until the access.

## Instrumentation

- QEMU_MACL=1 enables the tier. QEMU_PAUTH_FAST=1 is mandatory with it.
- QEMU_MACL_STATS=1 prints at exit (N > 1: every N seconds) the share of executed guest instructions on the
  tier and the top declined opcode buckets weighted by execution. This list is the priority queue for
  every instruction seam.
- QEMU_MACL_DEBUG=1 logs each translated block and each regime decline.
- QEMU_MACL_PRECISE_FLAGS=1 as above.

## Core changes

macl.h, macl-x86.h, macl-core.c, macl-rt.c and meson.build belong to the lead. If you need a new encoder
helper, put it as a static function in your own file. If you need a core API change, make it a separate
commit whose subject starts with "core:" and say why in your report; the lead merges or rewrites it.
