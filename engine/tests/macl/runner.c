/* MACL differential test runner (user mode, qemu-aarch64).
 * Loads a case file produced by gen.py: each case is an initial architectural state plus a code
 * sequence (prologue/body/epilogue already encoded). Runs every case and prints one line of final state.
 * Faults (SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE) are caught on an alternate stack and dumped from the
 * signal frame, then the next case runs.
 * usage: runner CASEFILE [-a DIR]   (-a: write the arena after each case to DIR/<n>.arena) */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <signal.h>
#include <setjmp.h>
#include <unistd.h>
#include <ucontext.h>
#include <sys/mman.h>
#include <sys/auxv.h>

#define ST_X 0
#define ST_SP 248
#define ST_NZCV 256
#define ST_FPCR 264
#define ST_FPSR 272
#define ST_TPIDR 280
#define ST_RET 288
#define ST_V 304
#define ST_SIZE 816

typedef struct { char magic[8]; uint32_t ncases, slot; uint64_t code_base, arena_base; uint32_t arena_size, pad; } Hdr;
typedef struct { uint32_t entry_off, nwords; uint64_t arena_seed; uint32_t arena_explicit, pad; } CaseHdr;

extern void dt_enter(void *state, void *entry);
extern char dt_return[];
uint64_t dt_saved_sp;
__asm__(
  ".text\n.global dt_enter\n.type dt_enter,%function\ndt_enter:\n"
  " stp x29,x30,[sp,#-176]!\n stp x19,x20,[sp,#16]\n stp x21,x22,[sp,#32]\n stp x23,x24,[sp,#48]\n"
  " stp x25,x26,[sp,#64]\n stp x27,x28,[sp,#80]\n stp d8,d9,[sp,#96]\n stp d10,d11,[sp,#112]\n"
  " stp d12,d13,[sp,#128]\n stp d14,d15,[sp,#144]\n"
  " adrp x2, dt_saved_sp\n add x2,x2,:lo12:dt_saved_sp\n mov x3,sp\n str x3,[x2]\n"
  " mov x28,x0\n ret x1\n"
  ".global dt_return\ndt_return:\n"
  " adrp x2, dt_saved_sp\n add x2,x2,:lo12:dt_saved_sp\n ldr x3,[x2]\n mov sp,x3\n"
  " ldp d8,d9,[sp,#96]\n ldp d10,d11,[sp,#112]\n ldp d12,d13,[sp,#128]\n ldp d14,d15,[sp,#144]\n"
  " ldp x19,x20,[sp,#16]\n ldp x21,x22,[sp,#32]\n ldp x23,x24,[sp,#48]\n ldp x25,x26,[sp,#64]\n"
  " ldp x27,x28,[sp,#80]\n ldp x29,x30,[sp],#176\n ret\n");

static uint64_t saved_tpidr;
static volatile int in_case;
static sigjmp_buf jb;
static struct { uint64_t sig, code, addr, pc, x[31], sp, nzcv, fpcr, fpsr, tpidr; uint64_t v[64]; } flt;

static void handler(int sig, siginfo_t *si, void *ucv) {
  uint64_t cur; __asm__ volatile("mrs %0, tpidr_el0" : "=r"(cur)); __asm__ volatile("msr tpidr_el0, %0" :: "r"(saved_tpidr));
  if (!in_case) { static const char m[] = "runner: signal outside a case\n"; if (write(2, m, sizeof m - 1)) {} _exit(99); }
  ucontext_t *uc = ucv; mcontext_t *mc = &uc->uc_mcontext;
  memset(&flt, 0, sizeof flt);
  flt.sig = sig; flt.code = si->si_code; flt.addr = (uint64_t)si->si_addr; flt.pc = mc->pc;
  for (int i = 0; i < 31; i++) flt.x[i] = i == 28 ? 0 : mc->regs[i];
  flt.sp = mc->sp; flt.nzcv = mc->pstate & 0xf0000000u; flt.tpidr = cur;
  uint8_t *p = (uint8_t *)mc->__reserved;
  for (int off = 0; off + 8 <= (int)sizeof mc->__reserved;) {
    uint32_t magic = *(uint32_t *)(p + off), size = *(uint32_t *)(p + off + 4);
    if (!magic || !size) break;
    if (magic == 0x46508001) { flt.fpsr = *(uint32_t *)(p + off + 8); flt.fpcr = *(uint32_t *)(p + off + 12);
      memcpy(flt.v, p + off + 16, 512); }
    off += size;
  }
  in_case = 0;
  siglongjmp(jb, 1);
}

static uint64_t fnv(const uint8_t *p, size_t n) { uint64_t h = 1469598103934665603ull; for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ull; } return h; }

int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: runner CASEFILE [-a DIR]\n"); return 2; }
  const char *adir = (argc >= 4 && !strcmp(argv[2], "-a")) ? argv[3] : NULL;
  FILE *f = fopen(argv[1], "rb"); if (!f) { perror(argv[1]); return 2; }
  fseek(f, 0, SEEK_END); long fl = ftell(f); fseek(f, 0, SEEK_SET);
  uint8_t *buf = malloc(fl); if (fread(buf, 1, fl, f) != (size_t)fl) return 2; fclose(f);
  Hdr *h = (Hdr *)buf; if (memcmp(h->magic, "MACLDT01", 8)) { fprintf(stderr, "bad magic\n"); return 2; }
  uint8_t *code = mmap((void *)h->code_base, (size_t)h->ncases * h->slot, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
  uint8_t *ar = mmap((void *)(h->arena_base - 4096), h->arena_size + 8192, PROT_NONE,
                     MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
  if (code == MAP_FAILED || ar == MAP_FAILED) { perror("mmap"); return 2; }
  ar += 4096; mprotect(ar, h->arena_size, PROT_READ | PROT_WRITE);
  /* load all code first so no case writes to a page holding translated code */
  struct { CaseHdr *ch; uint8_t *st, *arena; } *cs = calloc(h->ncases, sizeof *cs);
  size_t off = sizeof(Hdr);
  for (uint32_t i = 0; i < h->ncases; i++) {
    CaseHdr *ch = (CaseHdr *)(buf + off); off += sizeof *ch;
    cs[i].ch = ch; cs[i].st = buf + off; off += ST_SIZE;
    if (ch->arena_explicit) { cs[i].arena = buf + off; off += h->arena_size; }
    memcpy(code + (size_t)i * h->slot + ch->entry_off, buf + off, ch->nwords * 4); off += ch->nwords * 4;
  }
  __builtin___clear_cache((char *)code, (char *)code + (size_t)h->ncases * h->slot);
  stack_t ss = { .ss_sp = malloc(1 << 16), .ss_size = 1 << 16 }; sigaltstack(&ss, NULL);
  struct sigaction sa = { .sa_sigaction = handler, .sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER };
  int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGSYS, SIGALRM };
  for (unsigned i = 0; i < sizeof sigs / sizeof *sigs; i++) sigaction(sigs[i], &sa, NULL);
  __asm__ volatile("mrs %0, tpidr_el0" : "=r"(saved_tpidr));
  int has_sme = (getauxval(AT_HWCAP2) & (1ul << 23)) != 0;   /* HWCAP2_SME */
  static uint8_t st[ST_SIZE] __attribute__((aligned(16)));
  for (uint32_t i = 0; i < h->ncases; i++) {
    CaseHdr *ch = cs[i].ch;
    if (cs[i].arena) memcpy(ar, cs[i].arena, h->arena_size);
    else { uint64_t s = ch->arena_seed | 1; for (uint32_t k = 0; k < h->arena_size; k += 8) {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17; *(uint64_t *)(ar + k) = s; } }
    memcpy(st, cs[i].st, ST_SIZE);
    *(uint64_t *)(st + ST_RET) = (uint64_t)dt_return;
    int faulted = 0;
    if (sigsetjmp(jb, 1) == 0) { in_case = 1; alarm(10); dt_enter(st, code + (size_t)i * h->slot + ch->entry_off); in_case = 0; }
    else faulted = 1;
    alarm(0);
    uint64_t tp; __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp));
    __asm__ volatile("msr tpidr_el0, %0" :: "r"(saved_tpidr));
    __asm__ volatile("msr fpcr, xzr\n msr fpsr, xzr");
    if (has_sme) __asm__ volatile(".inst 0xd503467f");   /* smstop: a case may have entered streaming mode */
    printf("%u", i);
    if (faulted) {
      printf(" %lx %lx %lx %lx", flt.sig, flt.code, flt.addr, flt.pc);
      for (int r = 0; r < 31; r++) printf(" %lx", flt.x[r]);
      printf(" %lx %lx %lx %lx %lx", flt.sp, flt.nzcv, flt.fpcr, flt.fpsr, flt.tpidr);
      for (int r = 0; r < 64; r++) printf(" %lx", flt.v[r]);
    } else {
      uint64_t *q = (uint64_t *)st;
      printf(" 0 0 0 0");
      for (int r = 0; r < 31; r++) printf(" %lx", r == 28 ? 0 : q[r]);
      printf(" %lx %lx %lx %lx %lx", q[ST_SP / 8], q[ST_NZCV / 8] & 0xf0000000u, q[ST_FPCR / 8], q[ST_FPSR / 8], tp);
      for (int r = 0; r < 64; r++) printf(" %lx", q[ST_V / 8 + r]);
    }
    printf(" %lx\n", fnv(ar, h->arena_size));
    if (adir) { char fn[512]; snprintf(fn, sizeof fn, "%s/%u.arena", adir, i); FILE *o = fopen(fn, "wb"); fwrite(ar, 1, h->arena_size, o); fclose(o); }
    fflush(stdout);
  }
  return 0;
}
