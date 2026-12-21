/* Prints CLOCK_MONOTONIC and CLOCK_BOOTTIME in ns: run inside a process's time
 * namespace (nsenter -T) to read the clocks it sees. */
#include <stdio.h>
#include <time.h>
int main(void) {
    struct timespec m, b;
    clock_gettime(CLOCK_MONOTONIC, &m);
    clock_gettime(CLOCK_BOOTTIME, &b);
    printf("%lld %lld\n", (long long)m.tv_sec * 1000000000LL + m.tv_nsec,
           (long long)b.tv_sec * 1000000000LL + b.tv_nsec);
    return 0;
}
