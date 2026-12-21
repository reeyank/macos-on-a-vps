# HLE seam: host-level emulation of hot guest library routines (hle track)

Native x86-64 replacements for hot arm64 guest routines (dyld shared cache, libc, zlib).
Hook point: TB translation. A TB whose start pc equals a listed routine entry becomes a
call-out TB: full guest state is materialised to env, a C implementation runs on the
guest addresses, x0 receives the result, and the block exits indirectly to x30 exactly
like the routine's own `ret`.

Enabled with `QEMU_MACL_HLE=<file>` (with `QEMU_MACL=1`). Off by default: with the
variable unset the only added cost is one parsed-empty table probe per TB and zero
changed bytes of emitted code.

## 1. File format

    # comment
    <hex guest virtual address> <routine name> [ignored free-form note]
    1800f4a20 memcpy
    0x1800f4a60 memmove
    ...

Parsed once, lazily, on the first TB translation (QEMU threads have not started TB
translation yet). A name with no registered implementation is skipped for that address
and logged once at parse (`MACL HLE: no implementation for 'foo' at 0x..., skipping`).
A missing or empty `QEMU_MACL_HLE` disables the seam. Addresses are guest VAs as they
appear in `tb->pc` (the dyld shared cache's preferred load addresses on macOS; symbol
addresses from the guest binary in the Linux tests). One `(address, name)` per line;
duplicates are tolerated. Keying by cache UUID is a bench-seam extension.

## 2. Call-out TB

`macl_translate()` initialises the register cache and pins, emits the cold/hot entry
and the CF_NOIRQ exit-request check, then enters the per-instruction loop. The core
hook is one line at the top of `tr_insn()`:

    if (c->idx == 0 && macl_hle_try(c)) {
        return true;
    }

`macl_hle_try()` looks up `c->pc_first` and, on a hit, emits one pseudo instruction
that ends the block:

    macl_slow_begin(c)               NZCV and every dirty/pinned register -> env
    env->pc = pc_first               fault/unwind pc while in C
    rdi = env; rsi = &impl; rdx = meta
    call macl_hle_dispatch
    rax = env->xregs[30]             the routine's ret target
    macl_exit_indirect(c, RAX)       indirect-branch exit (jump-cache/IC dispatch)
    c->ended = true

`impl` points to the routine's record `{ name, fn }`; `meta` is `dc->tbid` in user mode
or `arm_to_core_mmu_idx(dc->mmu_idx)` in system mode. `macl_hle_dispatch(env, impl,
meta)` builds a context `{env, meta, ra}`, where `ra = __builtin_return_address(0)` is
the return address inside the call-out TB (so a guest fault raised by a memory
accessor unwinds to the TB's `insn_start` at the routine entry), calls `impl->fn`,
stores the result in `env->xregs[0]` and returns it.

Everything else comes free from being a normal MACL TB: the core's BTYPE landing check
already ran on the real routine's first instruction before the body; `macl_exit_indirect`
resets BTYPE; `gen_insn_data` is filled by the core loop with one instruction at
`pc_first` and `gen_insn_end_off[0]` covering the whole call-out; `tb->size = 4`,
`tb->icount = 1`; the CF_NOIRQ request check sits before the body; hot-entry chaining,
TB invalidation on code writes, jump-cache/IC dispatch at the return and statistics
counting are unchanged. At the call, env holds the complete guest state and the cache
is empty (`macl_slow_begin` stored all dirty registers), so a host C call cannot
disturb any cached host copy; `macl_exit_indirect` then stores/reloads exactly as a
`ret` TB does. The emitted call is allowed to longjmp out on a guest exception; env
and `env->pc` are exact at that point.

Commit split: `hle:` adds `a64-hle.c` and `macl-hle.h`; `core:` adds the one-line hook
plus include in `macl-core.c` and the source entry in `meson.build`.

## 3. Routine contract (AAPCS)

HLE is only sound for **AAPCS leaf routines whose callers cannot rely on x0–x18
across the call**: `memcpy, memmove, memset, bzero, strlen, strnlen, strcmp, strncmp,
memcmp, memchr, strchr, strrchr, crc32, adler32` (14 routines).

Register rules implemented by every adapter (the native C implementation only writes
`env->xregs[0]`; dispatch writes the returned x0):

- **x0**: the return value. Pointers and `size_t` are full 64-bit values (tag bits of
  a tagged input pointer are preserved by address arithmetic). 32-bit `int` results
  are zero-extended as AArch64 C code leaves them by writing w0: comparison routines
  return `(uint32_t)(int)result`; crc32/adler32 return the zero-extended 32-bit
  checksum (zlib's `uLong` value fits 32 bits).
- **x1–x18**: left exactly as on entry. AAPCS makes these caller-saved/UNKNOWN after
  the call, so not clobbering them is a legal post-call value. Limitation: an assembly
  caller relying on a caller-saved register surviving a call is already
  non-conforming; HLE would actually preserve the value (real hardware need not), and
  nothing conforming can observe the garbage a particular libc build would leave.
  x16/x17 (IP0/IP1) are likewise preserved, stricter than required.
- **x19–x29, SP**: never written by the adapters or the exit path; they were fully
  materialised to env before the C call and the cache is empty afterwards, so host C
  would preserve them anyway per the host ABI.
- **NZCV**: materialised to env by `macl_slow_begin` and never touched by adapters.
  AAPCS leaves NZCV unspecified after a call; preserving it is legal by the same
  UNKNOWN-value argument.
- **FPCR/FPSR and V registers**: never read or written. Guest V0–V31 live only in env.
  Host AVX state used by glibc/zlib is host state, not guest state.
- **Memory**: only the bytes the C routine's contract allows. Overlapping `memcpy` is
  undefined on the host exactly as in the guest (use `memmove`).
- **Comparisons**: `memcmp/strcmp/strncmp` return the host libc's `int`; only its sign
  is specified by C, and the two libcs can differ in magnitude (arm64 glibc's strncmp
  scales the byte difference by the differing bit position; glibc `memcmp` returns
  the byte difference). Host and guest agree on sign for all unsigned-byte
  comparisons. `strx` functions compare as unsigned char.
- **bzero**: `bzero(dst, n)` zeroes n bytes; its x0 is unspecified (left as the entry
  value).
- **crc32/adler32** have zlib's signature `(uLong init, const Bytef *buf, uInt len)`:
  a NULL buffer yields 0 (crc32) / 1 (adler32); `len == 0` with a non-NULL buffer
  returns `init` in the low 32 bits; otherwise the result is `(uint32_t)` of zlib's
  `crc32()`/`adler32()`.

### Tail calls

On AArch64 every call path leaves the return address in X30: `bl`/`blr` set it, and a
tail `b memcpy` enters with X30 still holding the caller's return address. Returning
to X30 therefore reproduces the routine's own `ret` for both call and tail-call
entries; there is no call-site-dependent target to reconstruct. (Entering via `br`
with a non-address in X30 is not HLE-able; it never happens for the supported set.)

## 4. Guest memory accessors

All adapters take guest virtual addresses and reach memory only through the accessor
primitives in `a64-hle.c` (two builds):

- **CONFIG_USER_ONLY**: `host = guest_base + tag_clean(addr)`, where `tag_clean`
  replicates the tier's TBI path (`clean_tbi` in macl-mem.c) using `dc->tbid` passed
  as `meta`: tbid 0 leaves the address unchanged (on AArch64 the guest and host share
  the little-endian byte order and the top byte is ignored for data); tbid 1/2/3
  sign-extend or merge bit 55 as `gen_top_byte_ignore` does. `hle_map()` returns the
  whole requested range as one host pointer (glibc does the work in one tuned call).
  A bad address raises the host SIGSEGV that user-mode QEMU delivers to the guest.
- **System mode**: `hle_map(m, ga, n, write, &len)` caps `len` at the end of the
  current guest page and calls `probe_access(env, ga, len, MMU_DATA_LOAD/STORE,
  memidx, ra)`, which walks/fills the softmmu TLB, checks permissions, watchpoints,
  clean/self-modifying-code (`TLB_NOTDIRTY`) and alignment. A RAM page returns a host
  pointer and glibc operates on it directly, chunk by chunk (normally one chunk for
  the whole buffer; `memcpy`/`memmove`/`memset`/`memcmp`/`memchr`/`strlen`/
  `strnlen`/`strcmp`/`strncmp`/`crc32`/`adler32` all loop over chunks; `memmove`
  copies backwards when the ranges overlap and the destination is above the source).
  A `NULL` return means MMIO or another slow page; the byte path falls back to
  `helper_ldub_mmu`/`helper_stb_mmu` (from `tcg/tcg-ldst.h`) with
  `oi = make_memop_idx(MO_UB | MO_LE, memidx)` and the same `retaddr`, giving exact
  device and slow-page semantics. `strchr`/`strrchr` scan chunked host bytes (with
  `strrchr` walking backwards bytewise through the helper after finding the length).
  `memidx` is the core index `arm_to_core_mmu_idx(dc->mmu_idx)` captured at
  translation.
- A fault inside any accessor raises the guest exception with the routine entry as
  pc: `ra` is inside the TB and the TB's `insn_start` data names `pc_first` (verified
  in the system test: permission fault ELR equals the listed entry address).

This gives the host's AVX2 glibc memset/memcpy on >99% of real accesses while staying
architectural on MMIO, cross-page, unaligned, watchpoint and faulting accesses.

## 5. Known limitations

- **Fault pc**: a mid-routine fault is attributed to the routine entry, whereas TCG's
  guest libc faults at the exact faulting instruction inside the routine. Page-fault
  retry/fixup is unaffected (the routine restarts from the top with the same inputs),
  but a core dump or debugger sees the entry pc; the sys test shows the difference
  (`elr=entry` vs TCG's `entry+0xc`).
- **Partial writes on fault**: if a fault occurs midway through a copy whose earlier
  bytes were already written by the host glibc routine, the set of bytes already
  written is glibc's order, not the guest routine's instruction order. Valid
  programs cannot observe the state after a faulting copy except via a SIGSEGV
  handler, which could in principle inspect the partial destination.
- **Timing/cycle counters**: an HLE routine consumes near-zero emulated time.
- **Interposition**: self-modifying/patching a listed routine is handled by normal TB
  invalidation (`tb->size = 4`, the call-out TB dies on the code write). IFUNC/PLT
  resolution: list the resolved implementation entry address, not the PLT stub; the
  user test resolves each static-binary IFUNC PLT stub and lists the target.
- **Not HLE-able**: anything reading its return address non-return purposes, longjmp,
  frame-pointer inspection by the caller, TLS/errno (`strerror`), locks visible to the
  guest, or x8 indirect-result callers — none of the supported set does these.

## 6. Routines

One table in `a64-hle.c`: name → adapter. All string/memory adapters call host glibc
(AVX2-tuned on the target x86-64-v3 hosts); `crc32`/`adler32` call zlib's `crc32()`/
`adler32()` (libz is already linked into QEMU). Unknown names are skipped and logged
once at parse time. Adding a routine is one line in the table plus an adapter of the
form `uint64_t hle_name(CPUARMState *env, HleCtx *m)` reading args from
`env->xregs[]` and using the accessors above.

## 7. Verification

Tests and scripts live in `engine/tests/hle/` (`run.sh [cpus...]`):

1. **User mode (`run-user.sh`, default `-cpu max cortex-a72`)**. Static aarch64 binary
   `hletest.c` calls every supported libc routine through volatile function-pointer
   tables (so static linking cannot inline them) plus local `crc32`/`adler32`
   definitions at fixed symbols, with hand-written reference checks (memcpy, memmove,
memset, bzero, memcmp, strlen, strnlen, strcmp, strncmp, memchr, strchr, strrchr,
crc32, adler32): sizes 0..65537,
   unaligned offsets, page-crossing spans, overlap both directions for memmove, all
   byte values for memset, limit/boundary cases and unsigned-byte semantics for the
   string routines, zlib NULL-buffer and len-0 rules. Deterministic hashes go to
   stdout (timings/addresses to stderr). The script resolves each IFUNC PLT stub to
   its implementation entry, verifies through `nm -S` + `objdump -d` that every
   listed target is a global text symbol with zero `bl`/`blr` instructions (leaf),
   lists them in the HLE file plus one unknown name, and requires:
   - TCG and MACL without HLE stdout byte-identical, selftest PASS;
   - MACL+HLE stdout byte-identical to TCG, selftest PASS, 14 addresses loaded,
     unknown name logged once;
   - HLE actually executes: guest-instruction count drops from ~170M to ~13M.
   Results on the 2-vCPU runner (hot loops; TCG vs MACL+HLE):
   | loop | `-cpu max` | `-cpu cortex-a72` |
   |---|---|---|
   | strlen 4095 x100000 | 0.560 s → 0.0053 s (105x) | 0.690 s → 0.0037 s (186x) |
   | memcpy 256K x2000 | 0.0124 s → 0.0113 s (TCG already uses MOPS) | 0.046 s → 0.0087 s (5.3x) |
   | memset 256K x2000 | 0.0053 s → 0.0043 s (MOPS) | 0.021 s → 0.0042 s (5.1x) |
   whole process wall: ~0.65 s TCG → ~0.05–0.09 s MACL+HLE (~8–12x).
   (`-cpu max` resolves memcpy/memmove/memset to `__memcpy_mops` etc., which TCG
   already executes as host memcpy in one guest instruction; cortex-a72 resolves to
   the generic SIMD routines and shows the full memcpy/memset gain.)
2. **System mode (`run-sys.sh`)**. Bare-metal EL1 harness on `-M virt` (link address
   0x40100000, vectors, PSCI off) sets up 4K page tables, enables the MMU, and maps
   non-identity aliases: VA 0x80000000→PA 0x40000000 normal RW (2MB), VA
   0x80200000→PA 0x40200000 read-only, VA 0x80600000→PA 0x40000000 device-attribute,
   and an identity 1GB RAM/device block. Its leaf `memcpy/memset/strlen/memcmp/strcmp`
   are listed at their linker addresses. It checks cross-page unaligned memcpy/memset
   through the alias, memcmp/strcmp/strlen, device-attribute copies, a one-byte
   memcpy/memset to the PL011 UART TX register (probe_access returns NULL, so this
   runs the `helper_ldub_mmu`/`helper_stb_mmu` byte fallback and the markers `!@`
   appear in the output), and finally a store through the read-only alias, which must
   raise a guest data abort. TCG, MACL and MACL+HLE all print identical output after
   normalizing the fault ELR; the HLE fault ELR equals the listed `memcpy` entry
   (0x40100fe0) with ESR 0x9600004e and FAR 0x80200000, proving the accessor, the
   softmmu helper path, the unwind and the indirect exit. A second HLE run lists the
   same entries shifted by -0x100000 with `QEMU_MACL_HLE_SLIDE=100000` and must
   produce identical normalized output (slide path verified).
3. **Gate**: `tests/smoke.sh` prints SMOKE OK with HLE unset (all gates unchanged),
   and both HLE scripts pass with it on.

## 8. Measurement

User-mode numbers are in §7. Expected macOS share removed: HLE converts each call of a
listed routine into one call-out TB, removing 100% of that routine's guest
instructions from the emulation (the remaining cost per call is the call-out TB:
state sync + C call + indirect exit). Once the bench seam publishes
the macOS profile and the per-function profile, the top routines are
added to the table and the removed executed-instruction share is computed as the sum
of their profile shares. Local macOS measurements are not available in this wave-3
worker environment (no macOS run here; the bench seam validates there).
