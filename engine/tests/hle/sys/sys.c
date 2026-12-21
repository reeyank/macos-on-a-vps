/*
 * HLE seam system-mode test (hle track): bare-metal EL1 on -M virt with the MMU on,
 * a non-identity 2MB alias (VA 0x80000000 -> PA 0x40000000) for the HLE buffers,
 * a read-only alias (VA 0x80200000 -> PA 0x40200000) for the fault test, and a
 * device-attribute alias (VA 0x80600000 -> PA 0x40000000).  The leaf routines
 * named memcpy/memset/strlen/memcmp/strcmp below are listed in the HLE file at
 * their link addresses, so every call through the volatile table is a call-out
 * TB whose native implementation must walk the guest page tables.
 */
#include <stdint.h>
#include <stddef.h>

extern void psci_off(void);

#define UART_TX (*(volatile uint32_t *)0x09000000ULL)

static void putc_(char c)
{
    UART_TX = (uint8_t)c;
}

static void puts_(const char *s)
{
    while (*s) {
        putc_(*s++);
    }
}

static void puthex(uint64_t v)
{
    static const char d[] = "0123456789abcdef";

    puts_("0x");
    for (int i = 60; i >= 0; i -= 4) {
        putc_(d[(v >> i) & 15]);
    }
}

static void putu(uint64_t v)
{
    char b[24];
    int n = 0;

    if (!v) {
        putc_('0');
        return;
    }
    while (v) {
        b[n++] = (char)('0' + v % 10);
        v /= 10;
    }
    while (n) {
        putc_(b[--n]);
    }
}

static int failures;
static void check(const char *what, int ok)
{
    if (!ok) {
        failures++;
        puts_("sys-hle: FAIL ");
        puts_(what);
        puts_("\n");
    }
}

/* Global leaf routines (fixed linker addresses; HLE substitutes them). */
__attribute__((noinline)) void *memcpy(void *d, const void *s, size_t n);
void *memcpy(void *d, const void *s, size_t n)
{
    unsigned char *dd = d;
    const unsigned char *ss = s;

    for (size_t i = 0; i < n; i++) {
        dd[i] = ss[i];
    }
    return d;
}

__attribute__((noinline)) void *memset(void *d, int c, size_t n);
void *memset(void *d, int c, size_t n)
{
    unsigned char *dd = d;

    for (size_t i = 0; i < n; i++) {
        dd[i] = (unsigned char)c;
    }
    return d;
}

__attribute__((noinline)) size_t strlen(const char *s);
size_t strlen(const char *s)
{
    size_t n = 0;

    while (s[n]) {
        n++;
    }
    return n;
}

__attribute__((noinline)) int memcmp(const void *a, const void *b, size_t n);
int memcmp(const void *a, const void *b, size_t n)
{
    const unsigned char *x = a, *y = b;

    for (size_t i = 0; i < n; i++) {
        if (x[i] != y[i]) {
            return x[i] - y[i];
        }
    }
    return 0;
}

__attribute__((noinline)) int strcmp(const char *a, const char *b);
int strcmp(const char *a, const char *b)
{
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return (unsigned char)*a - (unsigned char)*b;
}

typedef void *(*memcpy_t)(void *, const void *, size_t);
typedef void *(*memset_t)(void *, int, size_t);
typedef size_t (*strlen_t)(const char *);
typedef int (*memcmp_t)(const void *, const void *, size_t);
typedef int (*strcmp_t)(const char *, const char *);

static memcpy_t volatile v_memcpy = memcpy;
static memset_t volatile v_memset = memset;
static strlen_t volatile v_strlen = strlen;
static memcmp_t volatile v_memcmp = memcmp;
static strcmp_t volatile v_strcmp = strcmp;

static uint64_t l1[512] __attribute__((aligned(4096)));
static uint64_t l2[512] __attribute__((aligned(4096)));
static unsigned char bufa[8192] __attribute__((aligned(4096)));
static unsigned char bufb[8192] __attribute__((aligned(4096)));
static char strbuf[256] __attribute__((aligned(64)));

static inline void *alias(void *p)
{
    return (void *)(0x80000000ULL + ((uintptr_t)p - 0x40000000ULL));
}

static inline void *dev_alias(void *p)
{
    return (void *)(0x80600000ULL + ((uintptr_t)p - 0x40000000ULL));
}

#define L1_TABLE(p) (((uint64_t)(uintptr_t)(p) & ~0xfffull) | 0x3ull)
#define BLOCK(pa, attr, sh, ap) \
    ((uint64_t)(pa) | 0x401ull | ((uint64_t)(attr) << 2) | ((uint64_t)(sh) << 8) | ((uint64_t)(ap) << 6))

static void setup_mmu(void)
{
    uint64_t sctlr, tcr;

    l1[0] = BLOCK(0x00000000ull, 0, 0, 0);      /* device, identity: UART */
    l1[1] = BLOCK(0x40000000ull, 1, 3, 0);      /* normal WB, identity: RAM/code */
    l1[2] = L1_TABLE(l2);                        /* VA 0x80000000..0xbfffffff via L2 */
    l2[0] = BLOCK(0x40000000ull, 1, 3, 0);      /* 0x80000000 -> PA 0x40000000 RW */
    l2[1] = BLOCK(0x40200000ull, 1, 3, 2);      /* 0x80200000 -> PA 0x40200000 RO */
    l2[2] = 0;                                   /* 0x80400000 unmapped */
    l2[3] = BLOCK(0x40000000ull, 0, 0, 0);      /* 0x80600000 -> PA 0x40000000 device */

    __asm__ volatile("dsb ishst\n"
                     "msr mair_el1, %0\n"
                     "msr ttbr0_el1, %1\n"
                     "msr ttbr1_el1, %1\n"
                     "msr tcr_el1, %2\n"
                     "isb\n"
                     "tlbi vmalle1\n"
                     "dsb ish\n"
                     "isb\n"
                     : : "r"(0xffull), "r"((uint64_t)(uintptr_t)l1), "r"(0x0000000000993519ull));
    tcr = 0x0000000000993519ull;    /* T0SZ=25, 39-bit VA, 4K, IRGN/ORGN WB, SH inner, EPD1 */
    (void)tcr;
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));
    sctlr |= 0x1005ull;             /* M | C | I */
    sctlr &= ~0x80002ull;           /* clear WXN, A: no alignment faults, writable code ok */
    __asm__ volatile("msr sctlr_el1, %0\n"
                     "isb\n" : : "r"(sctlr));
}

/* sync exception from EL1h */
void fault_c(uint64_t esr, uint64_t far, uint64_t elr)
{
    puts_("sys-hle: FAULT esr=");
    puthex(esr);
    puts_(" far=");
    puthex(far);
    puts_(" elr=");
    puthex(elr);
    puts_("\n");
    psci_off();
}

void bad_vector_c(uint64_t esr, uint64_t far, uint64_t elr)
{
    puts_("sys-hle: BADVECTOR esr=");
    puthex(esr);
    puts_(" far=");
    puthex(far);
    puts_(" elr=");
    puthex(elr);
    puts_("\n");
    psci_off();
}

static char *fmt_str(char *b, uint64_t v)
{
    static const char d[] = "0123456789abcdef";
    char tmp[20];
    int n = 0;

    b[0] = '0'; b[1] = 'x';
    if (!v) {
        b[2] = '0'; b[3] = 0; return b;
    }
    while (v) {
        tmp[n++] = d[v & 15];
        v >>= 4;
    }
    for (int i = 0; i < n; i++) {
        b[2 + i] = tmp[n - 1 - i];
    }
    b[2 + n] = 0;
    return b;
}

int sys_main(void)
{
    uint64_t fail0;
    char nb[24];

    puts_("sys-hle: start\n");
    puts_("sys-hle: memcpy@");
    puts_(fmt_str(nb, (uint64_t)(uintptr_t)&memcpy));
    puts_(" memset@");
    puts_(fmt_str(nb, (uint64_t)(uintptr_t)&memset));
    puts_(" strlen@");
    puts_(fmt_str(nb, (uint64_t)(uintptr_t)&strlen));
    puts_("\n");

    setup_mmu();
    puts_("sys-hle: mmu-on\n");

    /* Non-identity alias sanity: buffers must be in the first 2MB of RAM */
    fail0 = (uint64_t)failures;
    check("buffer range", (uintptr_t)bufa >= 0x40000000ull &&
          (uintptr_t)bufa + sizeof(bufa) <= 0x40200000ull);
    for (size_t i = 0; i < sizeof(bufa); i++) {
        bufa[i] = (unsigned char)(i * 7 + 1);
        bufb[i] = 0xee;
    }
    for (size_t i = 0; i < 64; i++) {
        check("alias read", ((volatile unsigned char *)alias(bufa))[i] == bufa[i]);
    }

    /* memcpy across pages through HLE, src/dst unaligned, via the alias VA */
    void *r = v_memcpy(alias(bufb + 17), alias(bufa + 3), 5000);
    check("memcpy ret", r == (void *)alias(bufb + 17));
    for (size_t i = 0; i < 5000; i++) {
        if (bufb[17 + i] != bufa[3 + i]) {
            check("memcpy data", 0);
            break;
        }
    }
    check("memcpy guard", bufb[16] == 0xee && bufb[17 + 5000] == 0xee);

    /* memset through HLE */
    bufb[22] = 0xee;
    bufb[23 + 5000] = 0xee;
    r = v_memset(alias(bufb + 23), 0x3c, 5000);
    check("memset ret", r == (void *)alias(bufb + 23));
    for (size_t i = 0; i < 5000; i++) {
        if (bufb[23 + i] != 0x3c) {
            check("memset data", 0);
            break;
        }
    }
    check("memset guard", bufb[22] == 0xee && bufb[23 + 5000] == 0xee);

    /* memcmp / strcmp through HLE on alias page */
    for (size_t i = 0; i < 300; i++) {
        bufb[200 + i] = bufa[i];
    }
    check("memcmp eq", v_memcmp(alias(bufb + 200), alias(bufa), 300) == 0);
    bufb[200 + 123] = (unsigned char)(bufa[123] + 1);
    check("memcmp gt", v_memcmp(alias(bufb + 200), alias(bufa), 300) > 0);
    check("memcmp lt", v_memcmp(alias(bufa), alias(bufb + 200), 300) < 0);
    check("memcmp limit", v_memcmp(alias(bufb + 200), alias(bufa), 123) == 0);
    bufb[200 + 123] = bufa[123];

    /* strlen through HLE */
    for (size_t i = 0; i < 200; i++) {
        strbuf[i] = (char)('a' + i % 26);
    }
    strbuf[200] = 0;
    check("strlen", v_strlen(alias(strbuf)) == 200);
    strbuf[0] = 0;
    check("strlen empty", v_strlen(alias(strbuf)) == 0);
    strbuf[0] = 'x';

    /* strcmp through HLE */
    for (size_t i = 0; i < 201; i++) {
        bufb[500 + i] = (unsigned char)strbuf[i];
    }
    check("strcmp eq", v_strcmp(alias(strbuf), alias(bufb + 500)) == 0);
    bufb[500 + 150] = 'Z';
    check("strcmp diff", v_strcmp(alias(strbuf), alias(bufb + 500)) > 0);
    check("strcmp rev", v_strcmp(alias(bufb + 500), alias(strbuf)) < 0);
    bufb[500 + 150] = (unsigned char)strbuf[150];

    /* device alias: probe_access must decline and the softmmu byte helpers copy */
    for (size_t i = 0; i < 64; i++) {
        bufa[i] = (unsigned char)(i * 3 + 5);
        bufb[100 + i] = 0;
    }
    r = v_memcpy(alias(bufb + 100), dev_alias(bufa), 64);
    check("dev-alias ret", r == (void *)alias(bufb + 100));
    for (size_t i = 0; i < 64; i++) {
        if (bufb[100 + i] != bufa[i]) {
            check("dev-alias data", 0);
            break;
        }
    }
    r = v_memset(dev_alias(bufb + 100), 0x77, 64);
    for (size_t i = 0; i < 64; i++) {
        if (bufb[100 + i] != 0x77) {
            check("dev-alias memset", 0);
            break;
        }
    }

    /* real MMIO: one byte to the PL011 TX register through HLE memcpy/memset.
     * probe_access on the UART page returns NULL, so this exercises the softmmu
     * byte helpers (helper_ldub_mmu reading RAM, helper_stb_mmu writing MMIO). */
    {
        unsigned char bang = '!';
        r = v_memcpy((void *)0x09000000ULL, &bang, 1);
        check("mmio memcpy ret", r == (void *)0x09000000ULL);
        r = v_memset((void *)0x09000000ULL, '@', 1);
        check("mmio memset ret", r == (void *)0x09000000ULL);
    }

    puts_("sys-hle: checks-done failures=");
    putu((uint64_t)(failures - (int)fail0));
    puts_("\n");

    /* final: store through the read-only alias must raise a guest data abort
     * unwound with ELR at the routine entry and FAR at the target page */
    puts_("sys-hle: fault-test\n");
    v_memcpy((void *)0x80200000ULL, alias(bufa), 32);
    puts_("sys-hle: NO-FAULT\n");
    psci_off();
    return failures;
}
