/* MACL difftest, system mode: bare-metal harness for qemu-system-aarch64 -M virt,gic-version=3.
 * Runs the same case file as the user-mode runner (loaded at CASES_PA by -device loader) with the MMU on
 * (4K or 16K granule, chosen by the case-file header), each case at EL1 or EL0 (per-case flag), under
 * per-case ASIDs and two page-table sets, with periodic arena page remaps + TLBI, and the virtual timer
 * interrupting the code. Prints one line per case on the PL011 in the user runner's format:
 *   idx EC ESR FAR ELR x0..x30 sp nzcv fpcr fpsr tpidr v0lo v0hi ... arenahash   (EC = 0: no trap)
 * Build: aarch64-linux-gnu-gcc -O2 -ffreestanding -nostdlib -mgeneral-regs-only -T link.ld start.S sysrunner.c */
#include <stdint.h>
#include <stddef.h>

#define UART       0x09000000ul
#define GICD       0x08000000ul
#define GICR       0x080A0000ul
#define CASES_PA   0x44000000ul
#define CODE_PA    0x48000000ul
#define ARENA_PA   0x4A000000ul       /* set A: +0, set B: +0x100000, remap spares at +0x200000 */
#define STATE_PA   0x4A400000ul
#define STATE_VA   0x30000000ul
#define CODE_VA    0x10000000ul       /* must equal the case file's code_base */
#define ARENA_VA   0x20000000ul       /* must equal the case file's arena_base */
#define CODE_MAX   (17ul << 20)
#define KCODE_PA   0x4A500000ul       /* TTBR1 "kernel" code: global page, then one non-global page per set */
#define ST_RET 288
#define ST_SIZE 816

#define F_EL0     1u
#define F_SETB    2u
#define F_REMAP   4u
#define F_RO      32u                 /* arena read-only: stores and atomics take a permission fault */
#define F_TLBI(f) (((f) >> 3) & 3u)
#define H_16K     1u                  /* header pad bit: 16K granule */
#define H_IDLE    2u                  /* header flag: idle phase after the cases, flags >> 8 iterations */
#define H_STRESS  4u                  /* header flag: secondary vCPUs run the self-checking TLB stress */
#define H_SA      8u                  /* header flag: SCTLR_EL1.A = 1 (alignment faults for unaligned accesses) */

typedef struct { char magic[8]; uint32_t ncases, slot; uint64_t code_base, arena_base; uint32_t arena_size, flags; } Hdr;
typedef struct { uint32_t entry_off, nwords; uint64_t arena_seed; uint32_t arena_explicit, flags; } CaseHdr;
typedef struct { uint64_t x[31], sp, elr, spsr, esr, far, kind; } Save;

Save fault_save, irq_save;
uint64_t dt_saved_sp;
static volatile uint64_t irq_count, irq_probe_elr, idle_on, idle_early;
static volatile int irq_probe;
extern int dt_enter(void *state, uint64_t entry, int el0);
extern void dt_recover(int);
extern void dt_return_el1(void);
extern void read_vregs(void *);

/* ---------------------------------------------------------------- uart */
static void putc_(char ch) { volatile uint32_t *u = (uint32_t *)UART; while (u[6] & (1 << 5)) {} u[0] = ch; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void puthex(uint64_t v) { char b[17]; int n = 0; do { b[n++] = "0123456789abcdef"[v & 15]; v >>= 4; } while (v); while (n) putc_(b[--n]); }
static void putdec(uint64_t v) { char b[21]; int n = 0; do { b[n++] = '0' + v % 10; v /= 10; } while (v); while (n) putc_(b[--n]); }
void *memcpy(void *d, const void *s, size_t n) { uint8_t *a = d; const uint8_t *b = s; while (n--) *a++ = *b++; return d; }
void *memset(void *d, int c, size_t n) { uint8_t *a = d; while (n--) *a++ = c; return d; }

#define SR(name, v) __asm__ volatile("msr " #name ", %0" :: "r"((uint64_t)(v)))
#define GR(name) ({ uint64_t _v; __asm__ volatile("mrs %0, " #name : "=r"(_v)); _v; })
static inline void isb(void) { __asm__ volatile("isb" ::: "memory"); }
static inline void dsb(void) { __asm__ volatile("dsb ish" ::: "memory"); }

void bad_vector_c(uint64_t n) {
  puts_("\nsysrunner: unexpected exception vector "); puthex(n); puts_(" esr="); puthex(GR(esr_el1));
  puts_(" elr="); puthex(GR(elr_el1)); puts_(" far="); puthex(GR(far_el1)); puts_("\n");
  for (;;) { register uint64_t x0 __asm__("x0") = 0x84000008; __asm__ volatile("hvc #0" :: "r"(x0)); }
}

/* ---------------------------------------------------------------- page tables */
static uint64_t gbits, pool_next;
static uint8_t pool[48 << 14] __attribute__((aligned(16384)));
static uint64_t root[2], root1[2];
static int tables_from_sec;
static uint64_t sec_alloc(void);
static uint64_t alloc_table(void) {
  if (tables_from_sec) return sec_alloc();
  uint64_t p = (uint64_t)pool + pool_next; pool_next += 1ul << gbits; memset((void *)p, 0, 1ul << gbits); return p;
}
#define A_DEV   (0ul << 2)
#define A_MEM   (1ul << 2)
#define AP_EL1  (0ul << 6)
#define AP_RW   (1ul << 6)
#define AP_RO   (3ul << 6)
#define SH_IS   (3ul << 8)
#define AF      (1ul << 10)
#define NG      (1ul << 11)
#define PXN     (1ul << 53)
#define UXN     (1ul << 54)
static int levels_start(void) { return gbits == 12 ? 1 : 2; }   /* 4K: 39-bit VA from L1; 16K: 36-bit VA from L2 */
static uint64_t *pte_r(uint64_t rt, uint64_t va, int create) {
  int b = gbits - 3; uint64_t *t = (uint64_t *)rt;
  for (int lvl = levels_start(); lvl < 3; lvl++) {
    int sh = gbits + b * (3 - lvl); uint64_t i = (va >> sh) & ((1ul << b) - 1);
    if (!(t[i] & 1)) { if (!create) return 0; t[i] = alloc_table() | 3; }
    t = (uint64_t *)(t[i] & 0x0000fffffffff000ul & ~((1ul << gbits) - 1));
  }
  return &t[(va >> gbits) & ((1ul << b) - 1)];
}
static uint64_t *pte(int set, uint64_t va, int create) { return pte_r(root[set], va, create); }
static void map(int set, uint64_t va, uint64_t pa, uint64_t size, uint64_t attr) {
  for (uint64_t o = 0; o < size; o += 1ul << gbits) *pte(set, va + o, 1) = (pa + o) | attr | AF | 3;
}
static void map_r(uint64_t rt, uint64_t va, uint64_t pa, uint64_t size, uint64_t attr) {
  for (uint64_t o = 0; o < size; o += 1ul << gbits) *pte_r(rt, va + o, 1) = (pa + o) | attr | AF | 3;
}
static void map1(int set, uint64_t va, uint64_t pa, uint64_t attr) { *pte_r(root1[set], va, 1) = pa | attr | AF | 3; }

/* ---------------------------------------------------------------- secondary-vCPU TLB stress (H_STRESS)
 * Every other vCPU (PSCI CPU_ON) owns a VA region of one level-2 entry (2 MB at 4K, 32 MB at 16K) under its own
 * ASID and table root.  It keeps remapping the region between two physical sets: small pages (optionally
 * permuted), contiguous-bit pages or one level-2 block, always break-before-make with a randomly chosen
 * broadcast TLBI (by VA, by VA last level, by range, by ASID, all-ASID by VA, all), and checks that every
 * page then reads its new physical page's marker.  Meanwhile CPU0 runs the cases, so its TLB sees the
 * other vCPU's broadcasts and the TLB layer handles concurrent fills, remaps and invalidations.
 * Self-checking: a stale translation on a secondary, or a secondary that made no progress, fails the run. */
#define SEC_MAX     4
#define SEC_TPOOL   0x4B000000ul      /* secondary table pool (PA, identity-mapped on the secondaries) */
#define SEC_PA(k)   (0x50000000ul + (uint64_t)(k) * 0x08000000ul)
#define SEC_VA(k)   (0x80000000ul + (uint64_t)(k) * 0x10000000ul)
#define CONT        (1ul << 52)
extern void sec_entry(void);
static uint64_t sec_tnext, sec_root[SEC_MAX], sec_t3[SEC_MAX], sec_tcr, sec_sctlr, sec_mair;
static volatile uint64_t sec_stop, sec_up[SEC_MAX], sec_done[SEC_MAX], sec_iters[SEC_MAX], sec_err[SEC_MAX];
static volatile uint64_t sec_err_info[SEC_MAX][4];
static uint64_t sec_alloc(void) { uint64_t p = SEC_TPOOL + sec_tnext; sec_tnext += 1ul << gbits; memset((void *)p, 0, 1ul << gbits); return p; }
static uint64_t *l2e(uint64_t rt, uint64_t va) {     /* the level-2 entry for va (table walk created above it) */
  int b = gbits - 3; uint64_t *t = (uint64_t *)rt;
  for (int lvl = levels_start(); lvl < 2; lvl++) {
    int sh = gbits + b * (3 - lvl); uint64_t i = (va >> sh) & ((1ul << b) - 1);
    if (!(t[i] & 1)) t[i] = sec_alloc() | 3;
    t = (uint64_t *)(t[i] & 0x0000fffffffff000ul & ~((1ul << gbits) - 1));
  }
  return &t[(va >> (gbits + b)) & ((1ul << b) - 1)];
}
static int64_t psci_cpu_on(uint64_t mpidr, uint64_t entry, uint64_t ctx) {
  register uint64_t x0 __asm__("x0") = 0xc4000003, x1 __asm__("x1") = mpidr, x2 __asm__("x2") = entry, x3 __asm__("x3") = ctx;
  __asm__ volatile("hvc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) :: "memory");
  return (int64_t)x0;
}
/* MMU off, CPU0: build each secondary's tables and write the page markers */
static void sec_setup(void) {
  uint64_t gsz = 1ul << gbits, R = gsz << (gbits - 3);
  for (int k = 1; k < SEC_MAX; k++) {
    sec_root[k] = sec_alloc();
    tables_from_sec = 1;
    map_r(sec_root[k], 0x40000000, 0x40000000, 0x400000, A_MEM | SH_IS | AP_EL1 | UXN);     /* harness */
    map_r(sec_root[k], SEC_TPOOL, SEC_TPOOL, 0x200000, A_MEM | SH_IS | AP_EL1 | PXN | UXN);  /* own tables */
    map_r(sec_root[k], UART, UART, gsz, A_DEV | AP_EL1 | PXN | UXN);
    tables_from_sec = 0;
    sec_t3[k] = sec_alloc();
    (void)l2e(sec_root[k], SEC_VA(k));
    for (uint64_t o = 0; o < 2 * R; o += gsz) *(volatile uint64_t *)(SEC_PA(k) + o) = (SEC_PA(k) + o) ^ 0x5a5a000000000000ul;
  }
}
static uint64_t xs(uint64_t *r) { uint64_t x = *r; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return *r = x; }
static void sec_tlbi(int k, int kind, int leaf, uint64_t va, uint64_t R) {
  uint64_t gsz = 1ul << gbits, asid = (uint64_t)(100 + k) << 48, np = R / gsz;
  switch (kind) {
  case 0: for (uint64_t o = 0; o < R; o += gsz) __asm__ volatile("tlbi vae1is, %0" :: "r"(asid | ((va + o) >> 12))); break;
  case 1: for (uint64_t o = 0; o < R; o += gsz) __asm__ volatile("tlbi vaae1is, %0" :: "r"((va + o) >> 12)); break;
  case 2: __asm__ volatile("tlbi aside1is, %0" :: "r"(asid)); break;
  case 3: __asm__ volatile("tlbi vmalle1is"); break;
  default: {                                         /* range: (NUM+1) << (5*SCALE+1) pages, SCALE 1 */
    uint64_t num = np / 64 - 1, tg = gbits == 12 ? 1 : 2;
    uint64_t op = asid | tg << 46 | 1ul << 44 | num << 39 | (va >> gbits);
    if (leaf) __asm__ volatile("sys #0, c8, c2, #5, %0" :: "r"(op));      /* tlbi rvale1is */
    else __asm__ volatile("sys #0, c8, c2, #1, %0" :: "r"(op));           /* tlbi rvae1is */
    break;
  }
  case 5: for (uint64_t o = 0; o < R; o += gsz) __asm__ volatile("tlbi vale1is, %0" :: "r"(asid | ((va + o) >> 12))); break;
  }
}
void sec_main(uint64_t k) {
  uint64_t gsz = 1ul << gbits, R = gsz << (gbits - 3), np = R / gsz, va = SEC_VA(k), rng = 0x9e3779b97f4a7c15ul * (k + 1);
  uint64_t cont_n = gbits == 12 ? 16 : 128, mode = 0, set = 0, perm = 0;
  uint64_t *l2 = l2e(sec_root[k], va), *t3 = (uint64_t *)sec_t3[k];
  uint64_t attr = A_MEM | SH_IS | AP_EL1 | PXN | UXN | NG | AF;
  SR(mair_el1, sec_mair); SR(tcr_el1, sec_tcr); SR(ttbr0_el1, sec_root[k] | (uint64_t)(100 + k) << 48); isb();
  __asm__ volatile("tlbi vmalle1\n dsb ish\n isb");
  SR(sctlr_el1, sec_sctlr); isb();
  sec_up[k] = 1;
  while (!sec_stop) {
    /* 0: unmapped, 1: small pages, 2: contiguous, 3: block */
    uint64_t r = xs(&rng), nmode = 1 + r % 3, nset = (r >> 8) & 1, nperm = 0;
    if (nmode == 1) nperm = (r >> 16) % np;
    else if (nmode == 2) nperm = ((r >> 16) % (np / cont_n)) * cont_n;
    int leaf_only = mode && mode != 3 && nmode != 3 && (r >> 40) % 2;
    if (leaf_only) {
      for (uint64_t i = 0; i < np; i++) t3[i] = 0;
      dsb();
      sec_tlbi(k, (r >> 44) % 3 == 0 ? 5 : (r >> 44) % 6, 1, va, R);
    } else {
      *l2 = 0;
      dsb();
      sec_tlbi(k, (r >> 44) % 5, 0, va, R);
    }
    dsb();
    if (nmode == 3) {
      *l2 = (SEC_PA(k) + nset * R) | attr | 1;
    } else {
      for (uint64_t i = 0; i < np; i++)
        t3[i] = (SEC_PA(k) + nset * R + ((i ^ nperm) % np) * gsz) | attr | (nmode == 2 ? CONT : 0) | 3;
      dsb();
      if (!leaf_only) *l2 = sec_t3[k] | 3;
    }
    dsb(); isb();
    mode = nmode; set = nset; perm = nperm;
    for (int pass = 0; pass < 2; pass++)
      for (uint64_t i = 0; i < np; i++) {
        uint64_t want = (SEC_PA(k) + set * R + (mode == 3 ? i : (i ^ perm) % np) * gsz) ^ 0x5a5a000000000000ul;
        uint64_t got = *(volatile uint64_t *)(va + i * gsz);
        if (got != want && sec_err[k]++ == 0) {
          sec_err_info[k][0] = sec_iters[k]; sec_err_info[k][1] = va + i * gsz; sec_err_info[k][2] = got; sec_err_info[k][3] = mode;
        }
      }
    sec_iters[k]++;
  }
  dsb();
  sec_done[k] = 1;
}
static int sec_started[SEC_MAX];
static void sec_start(void) {
  for (int k = 1; k < SEC_MAX; k++)
    if (psci_cpu_on(k, (uint64_t)sec_entry, k) == 0) {
      sec_started[k] = 1;
      uint64_t t0 = GR(cntvct_el0), f = GR(cntfrq_el0);
      while (!sec_up[k] && GR(cntvct_el0) - t0 < 5 * f) {}
    }
}
static int sec_finish(void) {
  int bad = 0, n = 0;
  sec_stop = 1; dsb();
  for (int k = 1; k < SEC_MAX; k++) {
    if (!sec_started[k]) continue;
    n++;
    uint64_t t0 = GR(cntvct_el0), f = GR(cntfrq_el0);
    while (!sec_done[k] && GR(cntvct_el0) - t0 < 10 * f) {}
    puts_("sysrunner: tlb stress cpu "); putdec(k); puts_(sec_up[k] ? "" : " (never up)"); puts_(sec_done[k] ? "" : " (no finish)");
    puts_(" iters "); putdec(sec_iters[k]); puts_(" errors "); putdec(sec_err[k]);
    if (sec_err[k]) {
      puts_(" first: iter "); putdec(sec_err_info[k][0]); puts_(" va "); puthex(sec_err_info[k][1]);
      puts_(" got "); puthex(sec_err_info[k][2]); puts_(" mode "); putdec(sec_err_info[k][3]);
    }
    puts_("\n");
    if (!sec_up[k] || !sec_done[k] || !sec_iters[k] || sec_err[k]) bad = 1;
  }
  if (!n) { puts_("sysrunner: tlb stress: no secondary vCPU came up\n"); bad = 1; }
  return bad;
}

/* ---------------------------------------------------------------- TTBR1 kernel calls
 * Every case switches ASID (and TTBR0/TTBR1 between the two table sets) without a TLB flush.  Around
 * each case the harness calls into TTBR1 code: a global page shared by both sets (KG), and a
 * non-global page at the next VA whose physical page and code differ per set (KNG).  KG+16 tail-
 * branches into KNG, so both a direct indirect call and a cross-page jump reach it.  A jump cache or
 * TB lookup shared across ASIDs that does not honour nG returns the other set's value.  The check is
 * self-contained (TCG must pass it too): any mismatch makes the run fail. */
static uint64_t kva;
static uint64_t kcall_bad;
static const uint32_t kng_val[2] = { 0xa1, 0xb2 };
typedef uint64_t (*KFn)(void);
static void kcode_write(uint64_t gsz) {
  uint32_t *kg = (uint32_t *)KCODE_PA;
  kg[0] = 0xd2800000 | (0x11 << 5);                 /* movz x0, #0x11 */
  kg[1] = 0xd65f03c0;                               /* ret */
  kg[4] = 0x14000000 | (uint32_t)(((gsz - 16) >> 2) & 0x3ffffff);   /* b KG + gsz (KNG) */
  for (int s = 0; s < 2; s++) {
    uint32_t *k = (uint32_t *)(KCODE_PA + gsz * (1 + s));
    k[0] = 0xd2800000 | (kng_val[s] << 5);
    k[1] = 0xd65f03c0;
  }
}
static void kcall_check(int set, uint64_t gsz) {
  KFn volatile f_ng = (KFn)(kva + gsz), f_tail = (KFn)(kva + 16), f_g = (KFn)kva;
  uint64_t a = f_ng(), b = f_tail(), g = f_g();
  if (a != kng_val[set] || b != kng_val[set] || g != 0x11) {
    if (kcall_bad++ < 8) {
      puts_("sysrunner: TTBR1 call mismatch set "); putdec(set); puts_(" ng="); puthex(a);
      puts_(" tail="); puthex(b); puts_(" g="); puthex(g); puts_("\n");
    }
  }
}

/* ---------------------------------------------------------------- gic + timer */
#define TIMER_PERIOD 3000
static void gic_init(void) {
  volatile uint32_t *d = (uint32_t *)GICD, *r = (uint32_t *)GICR, *sgi = (uint32_t *)(GICR + 0x10000);
  d[0] = 0x13;                                   /* ARE | EnableGrp1 | EnableGrp0 (DS=1) */
  r[0x14 / 4] &= ~2u; while (r[0x14 / 4] & 4u) {}
  sgi[0x80 / 4] |= 1u << 27;                     /* PPI 27 (virtual timer) group 1 */
  ((volatile uint8_t *)sgi)[0x400 + 27] = 0x80;
  sgi[0x100 / 4] = 1u << 27;
  SR(S3_0_C12_C12_5, 1); isb();                  /* ICC_SRE_EL1 */
  SR(S3_0_C4_C6_0, 0xff);                        /* ICC_PMR_EL1 */
  SR(S3_0_C12_C12_7, 1); isb();                  /* ICC_IGRPEN1_EL1 */
  SR(cntv_tval_el0, TIMER_PERIOD); SR(cntv_ctl_el0, 1);
}
void irq_handler(void) {
  uint64_t iar = GR(S3_0_C12_C12_0);
  if ((iar & 0xffffff) == 27 && idle_on) {
    isb();
    if (GR(cntvct_el0) < GR(cntv_cval_el0) || !(GR(cntv_ctl_el0) & 4)) idle_early++;
  }
  if ((iar & 0xffffff) == 27) { SR(cntv_tval_el0, TIMER_PERIOD); irq_count++; if (irq_probe) { irq_probe_elr = GR(elr_el1); irq_probe = 0; } }
  SR(S3_0_C12_C12_1, iar);
}

/* An IRQ left pending while masked must be taken right after the unmasking MSR (as TCG does: the
 * DAIF write ends the block), for both MSR DAIFClr and MSR DAIF, Xt.  Self-checking like the TTBR1
 * calls.  Runs in the harness with IRQs masked. */
static uint64_t daif_bad;
static void daif_check(void) {
  uint64_t daif0 = GR(daif);
  for (int form = 0; form < 2; form++) {
    uint64_t want, before = irq_count;
    irq_probe_elr = 0; irq_probe = 1;
    SR(cntv_tval_el0, 0); isb();                  /* timer condition met: PPI 27 pending, PSTATE.I set */
    if (form == 0)
      __asm__ volatile("adr %0, 1f\n msr daifclr, #2\n1: nop\n nop\n nop\n nop\n msr daifset, #2" : "=&r"(want) :: "memory");
    else
      __asm__ volatile("adr %0, 1f\n msr daif, xzr\n1: nop\n nop\n nop\n nop\n msr daifset, #2" : "=&r"(want) :: "memory");
    irq_probe = 0;
    SR(daif, daif0);                              /* MSR DAIF, XZR also unmasked D, A and F */
    /* only the first IRQ counts: with a 48 us period a slow host can take more in the window */
    if (irq_count == before || irq_probe_elr != want) {
      if (daif_bad++ < 8) {
        puts_("sysrunner: DAIF unmask check form "); putdec(form); puts_(" irqs "); putdec(irq_count - before);
        puts_(" elr "); puthex(irq_probe_elr); puts_(" want "); puthex(want); puts_("\n");
      }
    }
  }
}

/* Idle phase (H_IDLE): the timer IRQ must (1) wake a WFI, (2) interrupt a running loop that reads CNTVCT
 * and (3) interrupt a tight loop that only polls memory, each within 2 s of virtual time, and must never
 * arrive before CNTV_CVAL.  Self-checking: any failure fails the run in every mode. */
static uint64_t cntvct(void) { isb(); return GR(cntvct_el0); }
static int idle_check(uint32_t iters) {
  uint64_t limit = 2 * GR(cntfrq_el0), lost[3] = { 0, 0, 0 }, maxlat[3] = { 0, 0, 0 }, c0, t0, t;
  idle_early = 0; idle_on = 1;
  for (uint32_t i = 0; i < iters; i++) {
    c0 = irq_count; t0 = cntvct();
    do { __asm__ volatile("msr daifclr, #2\n wfi\n msr daifset, #2" ::: "memory"); t = cntvct(); }
    while (irq_count == c0 && t - t0 < limit);
    if (irq_count == c0) lost[0]++;
    if (t - t0 > maxlat[0]) maxlat[0] = t - t0;
    c0 = irq_count; t0 = cntvct();
    __asm__ volatile("msr daifclr, #2" ::: "memory");
    do { t = GR(cntvct_el0); } while (irq_count == c0 && t - t0 < limit);
    __asm__ volatile("msr daifset, #2" ::: "memory");
    if (irq_count == c0) lost[1]++;
    if (t - t0 > maxlat[1]) maxlat[1] = t - t0;
    c0 = irq_count; t0 = cntvct();
    uint64_t n = 0;
    __asm__ volatile("msr daifclr, #2" ::: "memory");
    while (irq_count == c0 && ++n < 400000000ul) {}
    __asm__ volatile("msr daifset, #2" ::: "memory");
    t = cntvct();
    if (irq_count == c0) lost[2]++;
    if (t - t0 > maxlat[2]) maxlat[2] = t - t0;
  }
  idle_on = 0;
  puts_("sysrunner: idle "); putdec(iters); puts_(" iters, max ticks wfi/spin/poll ");
  puthex(maxlat[0]); putc_('/'); puthex(maxlat[1]); putc_('/'); puthex(maxlat[2]);
  puts_(", lost "); putdec(lost[0]); putc_('/'); putdec(lost[1]); putc_('/'); putdec(lost[2]);
  puts_(", early "); putdec(idle_early); puts_("\n");
  return lost[0] || lost[1] || lost[2] || idle_early;
}

/* ---------------------------------------------------------------- PSCI HVC and timer boundary checks */
/* PSCI value-only HVCs (PSCI_VERSION, MIGRATE_INFO_TYPE, PSCI_FEATURES, unimplemented SMCCC ids) are answered
 * in the block by MACL; like TCG's arm_handle_psci_call they write only x0 and replace the HVC's exception
 * exit.  Self-checking: exact results, x1..x7 untouched, a pending IRQ delivered right after an unmasking MSR
 * that follows the HVC, and results unchanged after CPU_ON has brought up the other vCPUs.  All failures fail
 * the run in every mode. */
static uint64_t psci_bad, tmr_bad;
static volatile uint64_t hvc_got[8];
static void psci_report(const char *what, uint64_t got, uint64_t want) {
  if (psci_bad++ < 8) {
    puts_("sysrunner: PSCI check "); puts_(what); puts_(" got "); puthex(got); puts_(" want "); puthex(want); puts_("\n");
  }
}
static uint64_t hvc_call(uint64_t fn, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t tag) {
  register uint64_t x0 __asm__("x0") = fn, x1 __asm__("x1") = a1, x2 __asm__("x2") = a2, x3 __asm__("x3") = a3;
  register uint64_t x4 __asm__("x4") = tag, x5 __asm__("x5") = tag ^ 0x55u, x6 __asm__("x6") = tag ^ 0xaau, x7 __asm__("x7") = tag + 7;
  __asm__ volatile("hvc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4), "+r"(x5), "+r"(x6), "+r"(x7) :: "memory");
  hvc_got[1] = x1; hvc_got[2] = x2; hvc_got[3] = x3; hvc_got[4] = x4; hvc_got[5] = x5; hvc_got[6] = x6; hvc_got[7] = x7;
  return x0;
}
static void psci_do(const char *name, uint64_t fn, uint64_t a1, uint64_t want) {
  uint64_t tag = 0x1111222233334444ul + ((uintptr_t)name & 0xff8);
  uint64_t got = hvc_call(fn, a1, 0x12345678ul, 0x9abcdef0ul, tag);
  if (got != want) psci_report(name, got, want);
  if (hvc_got[1] != a1 || hvc_got[2] != 0x12345678ul || hvc_got[3] != 0x9abcdef0ul) psci_report("x1..x3 changed", hvc_got[1] ^ a1, 0);
  if (hvc_got[4] != tag || hvc_got[5] != (tag ^ 0x55u) || hvc_got[6] != (tag ^ 0xaau) || hvc_got[7] != tag + 7) psci_report("x4..x7 changed", hvc_got[4] ^ tag, 0);
}
static void psci_check(void) {
  uint64_t daif0 = GR(daif), c0, want;
  /* clean timer, ack anything pending */
  __asm__ volatile("msr daifset, #2" ::: "memory");
  SR(cntv_ctl_el0, 0);
  __asm__ volatile("msr daifclr, #2\n nop\n nop\n msr daifset, #2" ::: "memory");
  SR(cntv_ctl_el0, 0);
  psci_do("VERSION", 0x84000000, 0x1234, 0x10001);
  psci_do("MIGRATE_INFO_TYPE", 0x84000006, 0, 2);
  psci_do("FEATURES(VERSION)", 0x8400000a, 0x84000000, 0);
  psci_do("FEATURES(CPU_ON)", 0x8400000a, 0x84000003, 0);
  psci_do("FEATURES(FN64_CPU_ON)", 0x8400000a, 0xc4000003, 0);
  psci_do("FEATURES(unknown)", 0x8400000a, 0xdead, 0xfffffffffffffffful);
  psci_do("SMCCC 0xc1000000", 0xc1000000ull, 0x11, 0xffffffffffffffffull);
  psci_do("SMCCC_VERSION", 0x80000000ull, 0, 0xffffffffffffffffull);
  if (sec_started[1]) {
    psci_do("CPU_ON already on", 0xc4000003ull, 1, (uint64_t)(int64_t)-4);
    psci_do("AFFINITY_INFO cpu1", 0xc4000004ull, 1, 0);
  }
  /* HVC with the timer IRQ already pending and masked: the IRQ must be taken right after the unmasking MSR */
  SR(cntv_ctl_el0, 0); SR(cntv_cval_el0, cntvct() - 1000); SR(cntv_ctl_el0, 1);
  __asm__ volatile("msr daifclr, #2\n nop\n nop\n nop\n msr daifset, #2" ::: "memory");   /* ack the setup IRQ */
  SR(cntv_ctl_el0, 0); SR(cntv_cval_el0, cntvct() - 1000); SR(cntv_ctl_el0, 1); isb();
  c0 = irq_count; irq_probe_elr = 0; irq_probe = 1;
  {
    register uint64_t x0 __asm__("x0") = 0x84000000, x1 __asm__("x1") = 0xabcdef;
    __asm__ volatile("hvc #0\n msr daifclr, #2\n1: adr %0, 1b\n nop\n nop\n msr daifset, #2"
                     : "=&r"(want), "+r"(x0), "+r"(x1) :: "memory");
    irq_probe = 0;
    if (x0 != 0x10001) psci_report("VERSION with IRQ pending", x0, 0x10001);
    if (x1 != 0xabcdef) psci_report("x1 with IRQ pending", x1, 0xabcdef);
    if (irq_count == c0) psci_report("no IRQ after pending HVC", 0, 1);
    if (irq_probe_elr != want) psci_report("IRQ ELR after pending HVC", irq_probe_elr, want);
  }
  /* timer enable with CVAL in the past while IRQs are unmasked: the IRQ is taken before the next instruction */
  SR(cntv_ctl_el0, 0);
  __asm__ volatile("msr daifclr, #2\n nop\n nop\n msr daifset, #2" ::: "memory");
  SR(cntv_ctl_el0, 0); SR(cntv_cval_el0, cntvct() - 1000); isb();
  c0 = irq_count; irq_probe_elr = 0; irq_probe = 1;
  {
    register uint64_t x1 __asm__("x1") = 1;
    __asm__ volatile("msr daifclr, #2\n msr cntv_ctl_el0, %1\n adr %0, .\n nop\n nop\n nop\n msr daifset, #2"
                     : "=&r"(want) : "r"(x1) : "memory");
    irq_probe = 0;
    if (irq_count == c0) psci_report("no IRQ after timer enable", 0, 1);
    if (irq_probe_elr != want) psci_report("IRQ ELR after timer enable", irq_probe_elr, want);
  }
  SR(cntv_ctl_el0, 0); SR(cntv_tval_el0, TIMER_PERIOD); SR(cntv_ctl_el0, 1);
  SR(daif, daif0);
}

/* Timer write boundary check: CNTV_TVAL <= 0, CNTV_CVAL in the past / far future (exact readback), CTL
 * disable -> enable, IMASK, disabled timer not asserting, CNTP_* readback, each with the timer IRQ taken or
 * not taken exactly as the architecture requires.  Self-checking, run with the other vCPUs busy when --stress. */
static void tmr_report(const char *what, uint64_t got, uint64_t want) {
  if (tmr_bad++ < 12) {
    puts_("sysrunner: timer check "); puts_(what); puts_(" got "); puthex(got); puts_(" want "); puthex(want); puts_("\n");
  }
}
static int tmr_wait_irq(uint64_t before, uint64_t limit) {
  uint64_t t0 = cntvct();
  __asm__ volatile("msr daifclr, #2" ::: "memory");
  while (irq_count == before && cntvct() - t0 < limit) {}
  __asm__ volatile("msr daifset, #2" ::: "memory");
  return irq_count != before;
}
static int tmr_no_irq(uint64_t span) {
  uint64_t c0 = irq_count, t0 = cntvct();
  __asm__ volatile("msr daifclr, #2" ::: "memory");
  while (irq_count == c0 && cntvct() - t0 < span) {}
  __asm__ volatile("msr daifset, #2" ::: "memory");
  return irq_count == c0;
}
static void tmr_arm_expect(int ok, const char *what) {
  if (!ok) tmr_report(what, irq_count, irq_count + 1);
}
static int timer_check(void) {
  uint64_t daif0 = GR(daif), frq = GR(cntfrq_el0), far, limit = 2 * frq, c0;
  __asm__ volatile("msr daifset, #2" ::: "memory");
  SR(cntv_ctl_el0, 0);
  __asm__ volatile("msr daifclr, #2\n nop\n nop\n msr daifset, #2" ::: "memory");
  SR(cntv_ctl_el0, 0);
  /* 1. TVAL = 0 (QEMU clears ISTATUS while ENABLE=0; it reads 1 once enabled with the condition met) */
  SR(cntv_tval_el0, 0);
  if (GR(cntv_ctl_el0) != 0) tmr_report("TVAL=0 CTL while disabled", GR(cntv_ctl_el0), 0);
  if (GR(cntv_cval_el0) > cntvct()) tmr_report("TVAL=0 CVAL > now", GR(cntv_cval_el0), cntvct());
  SR(cntv_ctl_el0, 1);
  if ((GR(cntv_ctl_el0) & 5) != 5) tmr_report("TVAL=0 CTL enabled ISTATUS", GR(cntv_ctl_el0), 5);
  c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "TVAL=0 enable IRQ");
  SR(cntv_ctl_el0, 0);
  /* 2. TVAL = -1 */
  SR(cntv_tval_el0, 0xfffffffful);
  if (GR(cntv_ctl_el0) != 0) tmr_report("TVAL=-1 CTL while disabled", GR(cntv_ctl_el0), 0);
  if (GR(cntv_cval_el0) > cntvct()) tmr_report("TVAL=-1 CVAL > now", GR(cntv_cval_el0), cntvct());
  SR(cntv_ctl_el0, 1);
  if ((GR(cntv_ctl_el0) & 5) != 5) tmr_report("TVAL=-1 CTL enabled ISTATUS", GR(cntv_ctl_el0), 5);
  c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "TVAL=-1 enable IRQ");
  SR(cntv_ctl_el0, 0);
  /* 3. CVAL in the past: exact readback, ISTATUS */
  SR(cntv_cval_el0, 0);
  if (GR(cntv_cval_el0) != 0) tmr_report("CVAL=0 readback", GR(cntv_cval_el0), 0);
  SR(cntv_ctl_el0, 1);
  if ((GR(cntv_ctl_el0) & 5) != 5) tmr_report("CVAL=0 CTL enabled ISTATUS", GR(cntv_ctl_el0), 5);
  c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "CVAL=0 enable IRQ");
  SR(cntv_ctl_el0, 0);
  /* 4. CVAL far future: readback exact, no IRQ while unmasked, then arrives when moved near */
  far = cntvct() + 20 * frq;
  SR(cntv_cval_el0, far);
  if (GR(cntv_cval_el0) != far) tmr_report("CVAL future readback", GR(cntv_cval_el0), far);
  if ((GR(cntv_ctl_el0) & 4) != 0) tmr_report("CVAL future ISTATUS", GR(cntv_ctl_el0) & 4, 0);
  SR(cntv_ctl_el0, 1);
  if (!tmr_no_irq(30000)) tmr_report("IRQ with CVAL 20s ahead", 1, 0);
  SR(cntv_cval_el0, cntvct() + 1000);
  c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "CVAL near IRQ");
  SR(cntv_ctl_el0, 0);
  /* 5. IMASK: condition met, no IRQ until IMASK cleared */
  SR(cntv_cval_el0, 0); SR(cntv_ctl_el0, 1 | 2);
  if ((GR(cntv_ctl_el0) & 4) != 4) tmr_report("IMASK ISTATUS", GR(cntv_ctl_el0), 4);
  if (!tmr_no_irq(30000)) tmr_report("IRQ with IMASK=1", 1, 0);
  SR(cntv_ctl_el0, 1); c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "IMASK clear IRQ");
  SR(cntv_ctl_el0, 0);
  /* 6. disabled timer with condition met raises no IRQ; enabling does */
  SR(cntv_cval_el0, 0); SR(cntv_ctl_el0, 0);
  if (!tmr_no_irq(30000)) tmr_report("IRQ with timer disabled", 1, 0);
  SR(cntv_ctl_el0, 1); c0 = irq_count; tmr_arm_expect(tmr_wait_irq(c0, limit), "disabled->enabled IRQ");
  SR(cntv_ctl_el0, 0);
  /* 7. physical timer readback (no GIC PPI wired: ISTATUS and CVAL only) */
  SR(cntp_ctl_el0, 0); SR(cntp_cval_el0, 0);
  SR(cntp_ctl_el0, 1);
  if ((GR(cntp_ctl_el0) & 5) != 5) tmr_report("CNTP_CVAL=0 ISTATUS", GR(cntp_ctl_el0), 5);
  SR(cntp_ctl_el0, 0);
  far = GR(cntpct_el0) + 10 * frq;
  SR(cntp_cval_el0, far);
  if (GR(cntp_cval_el0) != far) tmr_report("CNTP_CVAL future readback", GR(cntp_cval_el0), far);
  SR(cntp_ctl_el0, 1);
  if ((GR(cntp_ctl_el0) & 5) != 1) tmr_report("CNTP future ISTATUS", GR(cntp_ctl_el0), 1);
  SR(cntp_ctl_el0, 0);
  SR(cntp_tval_el0, 0);
  SR(cntp_ctl_el0, 1);
  if ((GR(cntp_ctl_el0) & 5) != 5) tmr_report("CNTP_TVAL=0 ISTATUS", GR(cntp_ctl_el0), 5);
  SR(cntp_ctl_el0, 0);
  SR(cntv_ctl_el0, 0); SR(cntv_tval_el0, TIMER_PERIOD); SR(cntv_ctl_el0, 1);
  SR(daif, daif0);
  return tmr_bad != 0;
}

/* ---------------------------------------------------------------- cases */
static Hdr *h;
static int cur_set, faulted;
static uint64_t cur_ap[2] = { AP_RW, AP_RW };
static uint64_t arena_pa[2][64];                 /* PA of each arena page, per table set */
static uint64_t spare_toggle;
static uint64_t fnv_add(uint64_t hsh, const uint8_t *p, size_t n) { for (size_t i = 0; i < n; i++) { hsh ^= p[i]; hsh *= 1099511628211ull; } return hsh; }

static volatile int in_case;
void case_trap(void) {
  uint64_t ec = fault_save.esr >> 26;
  if (!in_case) {                  /* a fault in the harness itself: stop instead of re-entering forever */
    puts_("\nsysrunner: harness fault esr="); puthex(fault_save.esr); puts_(" elr="); puthex(fault_save.elr);
    puts_(" far="); puthex(fault_save.far); puts_("\n");
    for (;;) { register uint64_t x0 __asm__("x0") = 0x84000008; __asm__ volatile("hvc #0" :: "r"(x0)); }
  }
  in_case = 0;
  if (fault_save.kind == 2 && ec == 0x15 && (fault_save.esr & 0xffff) == 0xd7) { faulted = 0; dt_recover(0); }
  faulted = 1; dt_recover(1);
}

static void set_ttbr(int set, uint64_t asid) { SR(ttbr0_el1, root[set] | asid << 48); isb(); }

int sys_main(void) {
  h = (Hdr *)CASES_PA;
  int g16 = (h->flags & H_16K) != 0;
  gbits = g16 ? 14 : 12;
  uint64_t gsz = 1ul << gbits;
  puts_("sysrunner: "); putdec(h->ncases); puts_(" cases, granule "); puts_(g16 ? "16K" : "4K"); puts_("\n");
  if (h->code_base != CODE_VA || h->arena_base != ARENA_VA) { puts_("sysrunner: bad bases\n"); return 1; }
  kva = g16 ? 0xfffffff000000000ul : 0xffffff8000000000ul;
  /* tables: both sets share the harness (global) mappings */
  for (int s = 0; s < 2; s++) {
    root[s] = alloc_table();
    root1[s] = alloc_table();
    map(s, 0x08000000, 0x08000000, 0x200000, A_DEV | AP_EL1 | PXN | UXN);          /* GIC */
    map(s, UART, UART, gsz, A_DEV | AP_EL1 | PXN | UXN);
    map(s, 0x40000000, 0x40000000, 0x400000, A_MEM | SH_IS | AP_EL1 | UXN);       /* harness RWX at EL1 */
    map(s, CASES_PA, CASES_PA, 0x2000000, A_MEM | SH_IS | AP_EL1 | PXN | UXN);
    map(s, CODE_PA, CODE_PA, CODE_MAX, A_MEM | SH_IS | AP_EL1 | PXN | UXN);       /* writable alias of code */
    map(s, ARENA_PA, ARENA_PA, 0x400000, A_MEM | SH_IS | AP_EL1 | PXN | UXN);     /* alias of arenas */
    map(s, CODE_VA, CODE_PA, CODE_MAX, A_MEM | SH_IS | AP_RO | NG);               /* test code: RX at EL0+EL1 */
    map(s, STATE_VA, STATE_PA, gsz, A_MEM | SH_IS | AP_RW | NG | PXN | UXN);
    for (uint64_t o = 0; o < h->arena_size; o += gsz) {
      arena_pa[s][o / gsz] = ARENA_PA + s * 0x100000 + o;
      map(s, ARENA_VA + o, arena_pa[s][o / gsz], gsz, A_MEM | SH_IS | AP_RW | NG | PXN | UXN);
    }
    map1(s, kva, KCODE_PA, A_MEM | SH_IS | AP_EL1 | UXN);                           /* KG: global */
    map1(s, kva + gsz, KCODE_PA + gsz * (1 + s), A_MEM | SH_IS | AP_EL1 | UXN | NG);  /* KNG: per set */
  }
  kcode_write(gsz);                                              /* MMU still off: PA writes */
  if (h->flags & H_STRESS) sec_setup();
  SR(mair_el1, 0xff00);                                          /* attr0 device nGnRnE, attr1 normal WB */
  uint64_t tsz = g16 ? 28 : 25;
  uint64_t tcr = tsz | 1ul << 8 | 1ul << 10 | 3ul << 12 | (g16 ? 2ul : 0ul) << 14
      | tsz << 16 | 1ul << 24 | 1ul << 26 | 3ul << 28 | (g16 ? 1ul : 2ul) << 30 | 2ul << 32;
  SR(tcr_el1, tcr); isb();
  SR(ttbr1_el1, root1[0]);
  set_ttbr(0, 1);
  __asm__ volatile("tlbi vmalle1\n dsb ish\n isb");
  uint64_t sctlr = 1ul << 0 | 1ul << 2 | 1ul << 12           /* M C I */
      | 1ul << 11 | 1ul << 20 | 1ul << 22 | 1ul << 23 | 1ul << 28 | 1ul << 29   /* RES1 (v8.0) incl. SPAN */
      | 1ul << 14 | 1ul << 15 | 1ul << 16 | 1ul << 18 | 1ul << 26             /* DZE UCT nTWI nTWE UCI */
      | 1ul << 31 | 1ul << 30 | 1ul << 27 | 1ul << 13;                         /* EnIA EnIB EnDA EnDB */
  if (h->flags & H_SA) sctlr |= 1ul << 1;
  SR(sctlr_el1, sctlr); isb();
  sec_tcr = tcr; sec_sctlr = sctlr; sec_mair = 0xff00; dsb();
  /* load all code through the alias */
  CaseHdr **chs = (CaseHdr **)(0x40300000ul);
  uint8_t **sts = (uint8_t **)(0x40300000ul + 8 * 4096), **ars = (uint8_t **)(0x40300000ul + 16 * 4096);
  uint8_t *p = (uint8_t *)(CASES_PA + sizeof(Hdr));
  if (h->ncases > 4096 || (uint64_t)h->ncases * h->slot + 4096 > CODE_MAX) { puts_("sysrunner: too many cases\n"); return 1; }
  for (uint32_t i = 0; i < h->ncases; i++) {
    CaseHdr *ch = (CaseHdr *)p; p += sizeof *ch; chs[i] = ch; sts[i] = p; p += ST_SIZE;
    ars[i] = 0; if (ch->arena_explicit) { ars[i] = p; p += h->arena_size; }
    memcpy((void *)(CODE_PA + (uint64_t)i * h->slot + ch->entry_off), p, ch->nwords * 4); p += ch->nwords * 4;
  }
  /* end-of-case trampoline for EL0 cases: svc #0xd7 */
  uint64_t tramp = (uint64_t)h->ncases * h->slot;
  *(uint32_t *)(CODE_PA + tramp) = 0xd4001ae1;
  __asm__ volatile("dsb ish\n ic iallu\n dsb ish\n isb" ::: "memory");
  gic_init();
  if (h->flags & H_STRESS) sec_start();
  static uint64_t vregs[64] __attribute__((aligned(16)));
  for (uint32_t i = 0; i < h->ncases; i++) {
    CaseHdr *ch = chs[i];
    uint32_t f = ch->flags;
    int set = (f & F_SETB) ? 1 : 0;
    if (f & F_REMAP) {
      /* move arena page 0 of this set to a different physical page, then invalidate as the flags say */
      uint64_t npa = ARENA_PA + 0x200000 + set * 0x80000 + ((spare_toggle++ & 1) ? 0 : gsz);
      if (npa == arena_pa[set][0]) npa = ARENA_PA + set * 0x100000;
      arena_pa[set][0] = npa;
      *pte(set, ARENA_VA, 0) = npa | A_MEM | SH_IS | ((f & F_RO) ? (3ul << 6) : AP_RW) | NG | PXN | UXN | AF | 3;
      dsb();
      uint64_t asid_all = 0; (void)asid_all;
      switch (F_TLBI(f)) {
      case 0: for (int a = 0; a < 9; a++) __asm__ volatile("tlbi vae1is, %0" :: "r"((ARENA_VA >> 12) | (uint64_t)a << 48)); break;
      case 1: for (int a = 0; a < 9; a++) __asm__ volatile("tlbi aside1is, %0" :: "r"((uint64_t)a << 48)); break;
      case 2: __asm__ volatile("tlbi vmalle1is"); break;
      default: for (int a = 0; a < 9; a++) __asm__ volatile("tlbi vale1, %0" :: "r"((ARENA_VA >> 12) | (uint64_t)a << 48)); break;
      }
      dsb(); isb();
    }
    cur_set = set;
    /* arena permissions for this case (RO arena gives permission-fault aborts on stores/atomics) */
    {
      uint64_t ap = (f & F_RO) ? (3ul << 6) : AP_RW;
      uint64_t asid = 1 + (i % 4) + 4 * set;
      if (ap != cur_ap[set]) {
        for (uint64_t o = 0; o < h->arena_size; o += gsz) {
          *pte(set, ARENA_VA + o, 1) = arena_pa[set][o / gsz] | A_MEM | SH_IS | ap | NG | PXN | UXN | AF | 3;
        }
        cur_ap[set] = ap;
        __asm__ volatile("dsb ish\n tlbi vmalle1\n dsb ish\n isb");
      }
      /* ASID switch without a flush: the sets use disjoint ASIDs, global entries are identical */
      SR(ttbr1_el1, root1[set]);
      SR(ttbr0_el1, root[set] | asid << 48); isb();
      kcall_check(set, gsz);
    }
    /* arena contents through the alias */
    if (ars[i]) for (uint64_t o = 0; o < h->arena_size; o += gsz) memcpy((void *)arena_pa[set][o / gsz], ars[i] + o, gsz);
    else { uint64_t s = ch->arena_seed | 1; for (uint64_t o = 0; o < h->arena_size; o += 8) {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17; *(uint64_t *)(arena_pa[set][o / gsz] + o % gsz) = s; } }
    uint8_t *st = (uint8_t *)STATE_VA;
    memcpy(st, sts[i], ST_SIZE);
    int el0 = (f & F_EL0) != 0;
    *(uint64_t *)(st + ST_RET) = el0 ? CODE_VA + tramp : (uint64_t)dt_return_el1;
    dsb();
    in_case = 1;
    int trapped = dt_enter(st, CODE_VA + (uint64_t)i * h->slot + ch->entry_off, el0);
    in_case = 0;
    (void)trapped;
    uint64_t tp = GR(tpidr_el0), fpcr = GR(fpcr), fpsr = GR(fpsr);
    SR(fpcr, 0); SR(fpsr, 0);
    putdec(i);
    if (faulted) {
      uint64_t ec = fault_save.esr >> 26;
      int far_valid = ec == 0x20 || ec == 0x21 || ec == 0x22 || ec == 0x24 || ec == 0x25;
      read_vregs(vregs);
      putc_(' '); puthex(0x100 | ec); putc_(' '); puthex(fault_save.esr & 0x1ffffff); putc_(' ');
      puthex(far_valid ? fault_save.far : 0); putc_(' '); puthex(fault_save.elr);
      for (int r = 0; r < 31; r++) { putc_(' '); puthex(r == 28 ? 0 : fault_save.x[r]); }
      putc_(' '); puthex(fault_save.sp); putc_(' '); puthex(fault_save.spsr & 0xf0000000u);
      putc_(' '); puthex(fpcr); putc_(' '); puthex(fpsr); putc_(' '); puthex(tp);
      for (int r = 0; r < 64; r++) { putc_(' '); puthex(vregs[r]); }
    } else {
      uint64_t *q = (uint64_t *)st;
      puts_(" 0 0 0 0");
      for (int r = 0; r < 31; r++) { putc_(' '); puthex(r == 28 ? 0 : q[r]); }
      putc_(' '); puthex(q[31]); putc_(' '); puthex(q[32] & 0xf0000000u); putc_(' '); puthex(q[33]);
      putc_(' '); puthex(q[34]); putc_(' '); puthex(tp);
      for (int r = 0; r < 64; r++) { putc_(' '); puthex(q[38 + r]); }
    }
    uint64_t hsh = 1469598103934665603ull;
    for (uint64_t o = 0; o < h->arena_size; o += gsz) hsh = fnv_add(hsh, (uint8_t *)arena_pa[set][o / gsz], gsz);
    putc_(' '); puthex(hsh); putc_('\n');
    faulted = 0;
    kcall_check(set, gsz);
    daif_check();
  }
  if (kcall_bad) { puts_("sysrunner: TTBR1 call mismatches "); putdec(kcall_bad); puts_("\n"); return 1; }
  if (daif_bad) { puts_("sysrunner: DAIF unmask mismatches "); putdec(daif_bad); puts_("\n"); return 1; }
  psci_check();
  if (psci_bad) { puts_("sysrunner: PSCI check mismatches "); putdec(psci_bad); puts_("\n"); return 1; }
  if (timer_check()) { puts_("sysrunner: timer check failed\n"); return 1; }
  if ((h->flags & H_IDLE) && idle_check(h->flags >> 8)) { puts_("sysrunner: idle check failed\n"); return 1; }
  if ((h->flags & H_STRESS) && sec_finish()) { puts_("sysrunner: tlb stress failed\n"); return 1; }
  puts_("sysrunner: done, timer irqs "); putdec(irq_count); puts_("\n");
  return 0;
}
