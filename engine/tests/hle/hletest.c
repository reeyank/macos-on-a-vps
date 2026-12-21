/*
 * HLE seam user-mode test (hle track).
 * Calls memcpy/memmove/memset/memcmp/strlen/strnlen/strcmp/strncmp/memchr/strchr/
 * strrchr plus local crc32/adler32 through volatile function pointers (so the static
 * link cannot inline them) and checks results with hand-written reference loops.
 * Deterministic results go to stdout; timings and the resolved function addresses go
 * to stderr, so stdout can be compared byte-for-byte between TCG, MACL and MACL+HLE.
 * Build: aarch64-linux-gnu-gcc -O2 -static -fno-builtin -o hletest hletest.c
 */
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <time.h>

typedef void *(*memcpy_t)(void *, const void *, size_t);
typedef void *(*memmove_t)(void *, const void *, size_t);
typedef void *(*memset_t)(void *, int, size_t);
typedef void (*bzero_t)(void *, size_t);
typedef int (*memcmp_t)(const void *, const void *, size_t);
typedef size_t (*strlen_t)(const char *);
typedef size_t (*strnlen_t)(const char *, size_t);
typedef int (*strcmp_t)(const char *, const char *);
typedef int (*strncmp_t)(const char *, const char *, size_t);
typedef void *(*memchr_t)(const void *, int, size_t);
typedef char *(*strchr_t)(const char *, int);
typedef char *(*strrchr_t)(const char *, int);
typedef uint32_t (*crc_t)(uint32_t, const unsigned char *, unsigned);
typedef uint32_t (*adler_t)(uint32_t, const unsigned char *, unsigned);

/* libc symbols, forced through volatile pointers */
static memcpy_t volatile v_memcpy = memcpy;
static memmove_t volatile v_memmove = memmove;
static memset_t volatile v_memset = memset;
static bzero_t volatile v_bzero = bzero;
static memcmp_t volatile v_memcmp = memcmp;
static strlen_t volatile v_strlen = strlen;
static strnlen_t volatile v_strnlen = strnlen;
static strcmp_t volatile v_strcmp = strcmp;
static strncmp_t volatile v_strncmp = strncmp;
static memchr_t volatile v_memchr = memchr;
static strchr_t volatile v_strchr = strchr;
static strrchr_t volatile v_strrchr = strrchr;

/* zlib-compatible crc32/adler32 defined here so nm gives them fixed addresses;
 * HLE can replace them with host zlib through the same names. */
uint32_t crc32(uint32_t crc, const unsigned char *buf, unsigned len);
uint32_t adler32(uint32_t adler, const unsigned char *buf, unsigned len);
uint32_t crc32(uint32_t crc, const unsigned char *buf, unsigned len)
{
    uint32_t c = crc ^ 0xffffffffu;

    if (!buf) {
        return 0;
    }
    for (unsigned i = 0; i < len; i++) {
        c ^= buf[i];
        for (int k = 0; k < 8; k++) {
            c = (c >> 1) ^ (0xedb88320u & -(c & 1));
        }
    }
    return c ^ 0xffffffffu;
}
uint32_t adler32(uint32_t adler, const unsigned char *buf, unsigned len)
{
    uint32_t s1, s2;

    if (!buf) {
        return 1;
    }
    s1 = adler & 0xffff;
    s2 = (adler >> 16) & 0xffff;
    for (unsigned i = 0; i < len; i++) {
        s1 = (s1 + buf[i]) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}
static crc_t volatile v_crc32 = crc32;
static adler_t volatile v_adler32 = adler32;

/* independent references (direct calls, different names) */
static uint32_t ref_crc32(uint32_t crc, const unsigned char *buf, unsigned len)
{
    uint32_t c = crc ^ 0xffffffffu;

    if (!buf) {
        return 0;
    }
    for (unsigned i = 0; i < len; i++) {
        c ^= buf[i];
        for (int k = 0; k < 8; k++) {
            c = (c >> 1) ^ (0xedb88320u & -(c & 1));
        }
    }
    return c ^ 0xffffffffu;
}
static uint32_t ref_adler32(uint32_t adler, const unsigned char *buf, unsigned len)
{
    uint32_t s1, s2;

    if (!buf) {
        return 1;
    }
    s1 = adler & 0xffff;
    s2 = (adler >> 16) & 0xffff;
    for (unsigned i = 0; i < len; i++) {
        s1 = (s1 + buf[i]) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

static volatile uint64_t sink;
static int failures;

static uint64_t fnv(uint64_t h, const void *p, size_t n)
{
    const unsigned char *b = p;

    for (size_t i = 0; i < n; i++) {
        h = (h ^ b[i]) * 1099511628211ull;
    }
    return h;
}

static void check(const char *what, int ok)
{
    if (!ok) {
        failures++;
        printf("FAIL %s\n", what);
    }
}

static double now(void)
{
    struct timespec t;

    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static unsigned char src[70000], dst[70000], dst2[70000];
static char s1[9000], s2[9000];

static void seed_buffers(void)
{
    uint32_t s = 123456789u;

    for (size_t i = 0; i < sizeof(src); i++) {
        s ^= s << 13;
        s ^= s >> 17;
        s ^= s << 5;
        src[i] = (unsigned char)(s >> 11);
    }
    for (size_t i = 0; i < sizeof(src); i++) {
        dst[i] = (unsigned char)(i * 7 + 3);
    }
}

static void test_memcpy(void)
{
    static const size_t sizes[] = { 0, 1, 2, 3, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65,
                                    127, 255, 256, 1023, 4095, 4096, 16384, 65537 };
    uint64_t h = 1469598103934665603ull;

    for (size_t k = 0; k < sizeof(sizes) / sizeof(sizes[0]); k++) {
        size_t n = sizes[k];
        for (size_t soff = 0; soff < 4; soff++) {
            size_t doff = (soff * 7 + 1) & 3;
            memset(dst, 0xa5, sizeof(dst));
            memcpy_t volatile f = v_memcpy;
            void *r = f(dst + doff, src + soff, n);
            check("memcpy ret", r == (void *)(dst + doff));
            int ok = 1;
            for (size_t i = 0; i < n; i++) {
                if (dst[doff + i] != src[soff + i]) {
                    ok = 0;
                }
            }
            if (doff < sizeof(dst) && n < sizeof(dst) - doff) {
                if (dst[doff + n] != 0xa5) {
                    ok = 0;
                }
            }
            check("memcpy data", ok);
            h = fnv(h, dst + doff, n);
        }
    }
    printf("memcpy hash=%016lx\n", (unsigned long)h);
}

static void test_memmove(void)
{
    uint64_t h = 1469598103934665603ull;

    for (int dir = 0; dir < 2; dir++) {
        for (size_t off = 1; off <= 17; off += 4) {
            size_t n = 1234;
            unsigned char tmp[1234];
            for (size_t i = 0; i < 4096; i++) {
                dst[i] = src[i];
            }
            size_t doff = dir ? 4000 - off - n : 0;
            size_t soff = dir ? 4000 - off : off;
            for (size_t i = 0; i < n; i++) {
                tmp[i] = dst[soff + i];
            }
            memmove_t volatile f = v_memmove;
            void *r = f(dst + doff, dst + soff, n);
            check("memmove ret", r == dst + doff);
            int ok = 1;
            for (size_t i = 0; i < n; i++) {
                if (dst[doff + i] != tmp[i]) {
                    ok = 0;
                }
            }
            check("memmove data", ok);
            h = fnv(h, dst + doff, n);
        }
    }
    /* self-move: memmove(p, p, n) must be a no-op */
    memcpy(dst, src, 4096);
    memmove(dst + 100, dst + 100, 2000);
    check("memmove self", memcmp(dst + 100, src + 100, 2000) == 0);
    /* large overlapping shift, both directions */
    for (size_t i = 0; i < 65536; i++) {
        dst[i] = src[i];
    }
    memmove(dst + 1, dst, 65535);
    check("memmove fwd big", dst[1] == src[0] && dst[65535] == src[65534]);
    for (size_t i = 0; i < 65536; i++) {
        dst[i] = src[i];
    }
    memmove(dst, dst + 1, 65535);
    check("memmove back big", dst[0] == src[1] && dst[65534] == src[65535]);
    h = fnv(h, dst, 65536);
    printf("memmove hash=%016lx\n", (unsigned long)h);
}

static void test_memset(void)
{
    uint64_t h = 1469598103934665603ull;

    for (int c = 0; c < 256; c += 51) {
        for (size_t n = 0; n <= 300; n += (n < 20 ? 1 : 37)) {
            memset(dst, 0x5a, 512);
            memset_t volatile f = v_memset;
            void *r = f(dst + 3, c, n);
            check("memset ret", r == dst + 3);
            int ok = 1;
            for (size_t i = 0; i < n; i++) {
                if (dst[3 + i] != (unsigned char)c) {
                    ok = 0;
                }
            }
            if (dst[3 + n] != 0x5a || dst[2] != 0x5a) {
                ok = 0;
            }
            check("memset data", ok);
            h = fnv(h, dst + 3, n);
        }
    }
    /* cross-page big memset */
    memset_t volatile f = v_memset;
    f(dst + 17, 0x3c, 50000);
    int ok = 1;
    for (size_t i = 0; i < 50000; i++) {
        if (dst[17 + i] != 0x3c) {
            ok = 0;
        }
    }
    check("memset big", ok);
    h = fnv(h, dst + 17, 50000);
    printf("memset hash=%016lx\n", (unsigned long)h);
}

static void test_bzero(void)
{
    uint64_t h = 1469598103934665603ull;

    for (size_t n = 0; n <= 300; n += (n < 20 ? 1 : 41)) {
        memset(dst, 0x5a, 512);
        bzero_t volatile f = v_bzero;
        f(dst + 7, n);
        int ok = 1;
        for (size_t i = 0; i < n; i++) {
            if (dst[7 + i] != 0) {
                ok = 0;
            }
        }
        if (dst[6] != 0x5a || dst[7 + n] != 0x5a) {
            ok = 0;
        }
        check("bzero data", ok);
        h = fnv(h, dst + 7, n);
    }
    bzero_t volatile fb = v_bzero;
    dst[32] = 0x5a;
    dst[33 + 40000] = 0x5a;
    fb(dst + 33, 40000);
    int ok = 1;
    for (size_t i = 0; i < 40000; i++) {
        if (dst[33 + i] != 0) {
            ok = 0;
        }
    }
    check("bzero big", ok && dst[32] == 0x5a && dst[33 + 40000] == 0x5a);
    h = fnv(h, dst + 33, 40000);
    printf("bzero hash=%016lx\n", (unsigned long)h);
}

static void test_memcmp(void)
{
    uint64_t h = 1469598103934665603ull;

    memcpy(dst, src, 4096);
    for (size_t pos = 0; pos < 40; pos++) {
        for (int c = 0; c < 3; c++) {
            unsigned char old = dst[pos];
            if (c == 1) {
                dst[pos] = (unsigned char)(old ^ 1);
            } else if (c == 2) {
                dst[pos] = (unsigned char)(old ^ 0x80);
            }
            memcmp_t volatile f = v_memcmp;
            int r = f(src, dst, 40);
            int ref = 0;
            for (size_t i = 0; i < 40; i++) {
                if (src[i] != dst[i]) {
                    ref = (int)src[i] - (int)dst[i];
                    break;
                }
            }
            check("memcmp sign", (r < 0) == (ref < 0) && (r > 0) == (ref > 0));
            int r0 = f(src, dst, pos);       /* difference is past the limit */
            check("memcmp limit", r0 == 0);
            h = (h * 131) ^ (uint64_t)(r < 0 ? 1 : r > 0 ? 2 : 0) ^ (uint64_t)r0;
            dst[pos] = old;
        }
    }
    unsigned char a = 0x80, b = 0x7f;
    check("memcmp unsigned", (int)(*v_memcmp)(&a, &b, 1) > 0);
    check("memcmp len0", (*v_memcmp)(src, dst, 0) == 0);
    h = fnv(h, dst, 64);
    printf("memcmp hash=%016lx\n", (unsigned long)h);
}

static void test_strings(void)
{
    uint64_t h = 1469598103934665603ull;
    static const size_t lens[] = { 0, 1, 2, 7, 15, 16, 31, 63, 64, 127, 255, 1023, 4095, 4096, 5000 };

    for (size_t k = 0; k < sizeof(lens) / sizeof(lens[0]); k++) {
        size_t n = lens[k];
        for (size_t i = 0; i < n; i++) {
            s1[i] = (char)('a' + (i * 13 + i / 7) % 26);
        }
        s1[n] = 0;
        strlen_t volatile fl = v_strlen;
        strnlen_t volatile fnl = v_strnlen;
        check("strlen", fl(s1) == n);
        check("strnlen", fnl(s1, n + 10) == n);
        check("strnlen cut", fnl(s1, n / 2) == n / 2);
        if (k & 1) {
            s1[n] = 'z';
            s1[n + 1] = 0;
            check("strlen no nul at n", fl(s1) == n + 1);
            s1[n] = 0;
        }
        h = (h * 131) ^ (uint64_t)n;
    }
    /* strcmp / strncmp */
    strcpy(s1, "hello");
    strcpy(s2, "hello");
    strcmp_t volatile fc = v_strcmp;
    strncmp_t volatile fnc = v_strncmp;
    check("strcmp eq", fc(s1, s2) == 0);
    check("strncmp eq", fnc(s1, s2, 5) == 0);
    s2[4] = 'p';
    check("strcmp lt", fc(s1, s2) < 0);           /* 'o' < 'p' */
    check("strcmp gt", fc(s2, s1) > 0);
    check("strncmp prefix", fnc(s1, s2, 4) == 0);
    check("strncmp diff", fnc(s1, s2, 5) != 0);
    s2[4] = 'o';
    s2[5] = 'x';
    check("strcmp prefix", fc(s1, s2) < 0);       /* '\0' < 'x' */
    check("strncmp n5", fnc(s1, s2, 5) == 0);
    s1[0] = (char)0x80;
    s2[0] = 0x7f;
    check("strcmp unsigned", fc(s1, s2) > 0);
    check("strncmp n0", fnc(s1, s2, 0) == 0);
    s1[0] = 0;
    s2[0] = 0;
    s1[1] = 'a';
    s2[1] = 'b';
    check("strcmp empty prefix", fc(s1, s2) == 0);
    check("strncmp empty diff", fnc(s1, s2, 2) == 0);
    s1[1] = 0;
    s2[1] = 0;
    /* long equal/differing strings */
    for (size_t i = 0; i < 4096; i++) {
        s1[i] = (char)('a' + i % 13);
        s2[i] = s1[i];
    }
    s1[4096] = 0;
    s2[4096] = 0;
    check("strcmp long eq", fc(s1, s2) == 0);
    s2[4095] = 'Z';
    check("strcmp long diff", fc(s1, s2) > 0);
    check("strncmp long limit", fnc(s1, s2, 4095) == 0);
    check("strncmp long diff", fnc(s1, s2, 4096) > 0);
    {
        /* only the sign is specified by C; glibc's arm64 strncmp scales it by bit position */
        int r = fnc(s1, s2, 4096);
        h = (h * 131) ^ (uint64_t)(r < 0 ? 1 : r > 0 ? 2 : 0);
    }
    /* memchr / strchr / strrchr */
    strcpy(s1, "the quick brown fox jumps over the lazy dog");
    memset(s2, 0, 64);
    memchr_t volatile fmc = v_memchr;
    strchr_t volatile fsc = v_strchr;
    strrchr_t volatile fsrc = v_strrchr;
    void *p = fmc(s1, 'q', strlen(s1));
    check("memchr", p == s1 + 4);
    check("memchr miss", fmc(s1, 'Q', strlen(s1)) == NULL);
    check("memchr 0", fmc(s1, 0, strlen(s1)) == NULL);
    check("memchr 0 incl", fmc(s1, 0, strlen(s1) + 1) == s1 + strlen(s1));
    p = fmc(s1, 'o', 3);
    check("memchr bound", p == NULL);
    char *cp = fsc(s1, 'o');
    check("strchr first", cp == s1 + 12);
    check("strchr zero", fsc(s1, 0) == s1 + strlen(s1));
    cp = fsc(s1, 'o' + 256);   /* truncated to 'o' by C semantics */
    check("strchr trunc", cp == s1 + 12);
    check("strchr miss", fsc(s1, 'Z') == NULL);
    cp = fsrc(s1, 'o');
    check("strrchr last", cp == s1 + 41);
    check("strrchr zero", fsrc(s1, 0) == s1 + strlen(s1));
    check("strrchr miss", fsrc(s1, 'Z') == NULL);
    check("strrchr trunc", fsrc(s1, 'o' + 256) == s1 + 41);
    /* long page-crossing string scan */
    for (size_t i = 0; i < 8000; i++) {
        s1[i] = (char)('a' + i % 23);
    }
    s1[8000] = 0;
    check("strlen 8000", (*v_strlen)(s1) == 8000);
    {
        size_t first = 7777 % 23;
        size_t last = 7999 - ((7999 - first) % 23);
        char ch = (char)('a' + first);
        check("strchr long", fsc(s1, ch) == s1 + first);
        check("strrchr long", fsrc(s1, ch) == s1 + last);
        check("memchr long", fmc(s1, ch, 8000) == s1 + first);
    }
    h = (h * 131) ^ fnv(1469598103934665603ull, s1, 8000);
    printf("strings hash=%016lx\n", (unsigned long)h);
}

static void test_checksums(void)
{
    uint32_t c1, c2, a1, a2;

    c1 = (*v_crc32)(0, src, 10000);
    c2 = ref_crc32(0, src, 10000);
    check("crc32", c1 == c2);
    a1 = (*v_adler32)(1, src, 10000);
    a2 = ref_adler32(1, src, 10000);
    check("adler32", a1 == a2);
    c1 = (*v_crc32)(0x12345678u, src, 0);
    check("crc32 len0", c1 == 0x12345678u);
    a1 = (*v_adler32)(0x12345678u, src, 0);
    check("adler32 len0", a1 == 0x12345678u);
    check("crc32 null", (*v_crc32)(7, NULL, 0) == 0);
    check("adler32 null", (*v_adler32)(7, NULL, 0) == 1);
    /* cross-page */
    c1 = (*v_crc32)(0, src + 4093, 65536);
    c2 = ref_crc32(0, src + 4093, 65536);
    check("crc32 big", c1 == c2);
    a1 = (*v_adler32)(1, src + 4093, 65536);
    a2 = ref_adler32(1, src + 4093, 65536);
    check("adler32 big", a1 == a2);
    printf("checksums crc=%08x adler=%08x\n", c1, a1);
}

static void bench(void)
{
    static unsigned char big[1 << 20], big2[1 << 20];
    double t0, t1;
    uint64_t acc = 0;

    for (size_t i = 0; i < sizeof(big); i++) {
        big[i] = (unsigned char)(i * 31 + 7);
    }
    memcpy_t volatile fmc = v_memcpy;
    memset_t volatile fms = v_memset;
    memmove_t volatile fmm = v_memmove;
    strlen_t volatile fsl = v_strlen;
    strcmp_t volatile fsc = v_strcmp;
    memcmp_t volatile fmcmp = v_memcmp;

    t0 = now();
    for (int i = 0; i < 2000; i++) {
        fmc(big2, big, 256 * 1024);
        acc += big2[(i * 977) & 0x3ffff];
    }
    t1 = now();
    fprintf(stderr, "TIME memcpy256k x2000: %.4f s\n", t1 - t0);

    t0 = now();
    for (int i = 0; i < 2000; i++) {
        fms(big, i & 0xff, 256 * 1024);
        acc += big[(i * 131) & 0x3ffff];
    }
    t1 = now();
    fprintf(stderr, "TIME memset256k x2000: %.4f s\n", t1 - t0);

    t0 = now();
    for (int i = 0; i < 1000; i++) {
        fmm(big + 1, big, 128 * 1024);
        fmm(big, big + 1, 128 * 1024);
        acc += big[(i * 37) & 0x1ffff];
    }
    t1 = now();
    fprintf(stderr, "TIME memmove128k x2000: %.4f s\n", t1 - t0);

    for (size_t i = 0; i < 4095; i++) {
        s2[i] = (char)('a' + i % 26);
    }
    s2[4095] = 0;
    t0 = now();
    for (int i = 0; i < 100000; i++) {
        acc += fsl(s2);
    }
    t1 = now();
    fprintf(stderr, "TIME strlen4095 x100000: %.4f s\n", t1 - t0);

    for (size_t i = 0; i < 64; i++) {
        s1[i] = s2[i];
    }
    s1[64] = 0;
    t0 = now();
    for (int i = 0; i < 200000; i++) {
        int c = fsc(s1, s2);
        acc += (uint64_t)(c < 0 ? 1 : c > 0 ? 2 : 0);
    }
    t1 = now();
    fprintf(stderr, "TIME strcmp64-eq x200000: %.4f s\n", t1 - t0);

    t0 = now();
    for (int i = 0; i < 100000; i++) {
        int c = fmcmp(big, big2, 256);
        acc += (uint64_t)(c < 0 ? 1 : c > 0 ? 2 : 0);
    }
    t1 = now();
    fprintf(stderr, "TIME memcmp256 x100000: %.4f s\n", t1 - t0);
    sink = acc;
    fprintf(stderr, "bench acc=%016lx\n", (unsigned long)acc);
}

/* Decode a static-binary IFUNC PLT stub (adrp x16; ldr x17,[x16,#imm]; add x16; br x17)
 * and return its resolved GOT target; plain function entries are returned unchanged. */
static uintptr_t resolve_plt(uintptr_t p)
{
    const uint32_t *w = (const uint32_t *)p;
    uint32_t i0 = w[0], i1 = w[1];
    uint64_t immlo, immhi;
    int64_t imm;
    uintptr_t page;

    if ((i0 & 0x9f00001f) != 0x90000010 || (i1 & 0xffc00000) != 0xf9400000 ||
        (i1 & 0x1f) != 17 || ((i1 >> 5) & 0x1f) != 16 || w[3] != 0xd61f0220) {
        return p;
    }
    immlo = (i0 >> 29) & 3;
    immhi = (i0 >> 5) & 0x7ffff;
    imm = (int64_t)((immhi << 2) | immlo);
    if (imm & (1 << 20)) {
        imm |= ~((1ll << 21) - 1);
    }
    page = (p & ~(uintptr_t)0xfff) + (uintptr_t)(imm << 12);
    return *(const uintptr_t *)(page + ((uint64_t)((i1 >> 10) & 0xfff) << 3));
}

static void print_one(const char *name, uintptr_t p)
{
    fprintf(stderr, "ADDR %s 0x%lx\n", name, (unsigned long)p);
    fprintf(stderr, "TARGET %s 0x%lx\n", name, (unsigned long)resolve_plt(p));
}

static void print_addrs(void)
{
    print_one("memcpy", (uintptr_t)v_memcpy);
    print_one("memmove", (uintptr_t)v_memmove);
    print_one("memset", (uintptr_t)v_memset);
    print_one("bzero", (uintptr_t)v_bzero);
    print_one("memcmp", (uintptr_t)v_memcmp);
    print_one("strlen", (uintptr_t)v_strlen);
    print_one("strnlen", (uintptr_t)v_strnlen);
    print_one("strcmp", (uintptr_t)v_strcmp);
    print_one("strncmp", (uintptr_t)v_strncmp);
    print_one("memchr", (uintptr_t)v_memchr);
    print_one("strchr", (uintptr_t)v_strchr);
    print_one("strrchr", (uintptr_t)v_strrchr);
    print_one("crc32", (uintptr_t)v_crc32);
    print_one("adler32", (uintptr_t)v_adler32);
    return;
    fprintf(stderr, "ADDR memcpy 0x%lx\n", (unsigned long)(uintptr_t)v_memcpy);
    fprintf(stderr, "ADDR memmove 0x%lx\n", (unsigned long)(uintptr_t)v_memmove);
    fprintf(stderr, "ADDR memset 0x%lx\n", (unsigned long)(uintptr_t)v_memset);
    fprintf(stderr, "ADDR memcmp 0x%lx\n", (unsigned long)(uintptr_t)v_memcmp);
    fprintf(stderr, "ADDR strlen 0x%lx\n", (unsigned long)(uintptr_t)v_strlen);
    fprintf(stderr, "ADDR strnlen 0x%lx\n", (unsigned long)(uintptr_t)v_strnlen);
    fprintf(stderr, "ADDR strcmp 0x%lx\n", (unsigned long)(uintptr_t)v_strcmp);
    fprintf(stderr, "ADDR strncmp 0x%lx\n", (unsigned long)(uintptr_t)v_strncmp);
    fprintf(stderr, "ADDR memchr 0x%lx\n", (unsigned long)(uintptr_t)v_memchr);
    fprintf(stderr, "ADDR strchr 0x%lx\n", (unsigned long)(uintptr_t)v_strchr);
    fprintf(stderr, "ADDR strrchr 0x%lx\n", (unsigned long)(uintptr_t)v_strrchr);
    fprintf(stderr, "ADDR crc32 0x%lx\n", (unsigned long)(uintptr_t)v_crc32);
    fprintf(stderr, "ADDR adler32 0x%lx\n", (unsigned long)(uintptr_t)v_adler32);
}

int main(int argc, char **argv)
{
    (void)argc;
    (void)argv;
    setvbuf(stdout, NULL, _IONBF, 0);
    print_addrs();
    seed_buffers();
    test_memcpy();
    test_memmove();
    test_memset();
    test_bzero();
    test_memcmp();
    test_strings();
    test_checksums();
    printf("hletest done failures=%d\n", failures);
    fprintf(stderr, "HLE-SELFTEST %s\n", failures ? "FAIL" : "PASS");
    if (!failures) {
        bench();
    }
    return failures != 0;
}
