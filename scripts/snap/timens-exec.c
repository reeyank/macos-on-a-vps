/* timens-exec MONO_NS BOOT_NS UID GID -- CMD...
 * Runs CMD (as UID/GID, keeping the environment) in a new time namespace whose
 * CLOCK_MONOTONIC and CLOCK_BOOTTIME are shifted by the given nanoseconds, so a
 * process restored on another host (or after a host reboot) sees its clocks
 * continue from where they were at the save. Needs CAP_SYS_ADMIN (sudo -E). */
#define _GNU_SOURCE
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <grp.h>
#include <sys/wait.h>
#ifndef CLONE_NEWTIME
#define CLONE_NEWTIME 0x00000080
#endif
static void split(long long ns, long long *s, long long *n) {
    *s = ns / 1000000000LL; *n = ns % 1000000000LL;
    if (*n < 0) { *n += 1000000000LL; *s -= 1; }
}
int main(int argc, char **argv) {
    if (argc < 7 || strcmp(argv[5], "--")) {
        fprintf(stderr, "usage: timens-exec MONO_NS BOOT_NS UID GID -- CMD...\n");
        return 2;
    }
    long long mono = atoll(argv[1]), boot = atoll(argv[2]), ms, mn, bs, bn;
    uid_t uid = atoi(argv[3]); gid_t gid = atoi(argv[4]);
    if (unshare(CLONE_NEWTIME)) { perror("unshare(CLONE_NEWTIME)"); return 1; }
    split(mono, &ms, &mn); split(boot, &bs, &bn);
    FILE *f = fopen("/proc/self/timens_offsets", "w");
    if (!f) { perror("timens_offsets"); return 1; }
    fprintf(f, "monotonic %lld %lld\nboottime %lld %lld\n", ms, mn, bs, bn);
    if (fclose(f)) { perror("write timens_offsets"); return 1; }
    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 1; }
    if (pid == 0) {
        if (setgroups(0, NULL) || setresgid(gid, gid, gid) || setresuid(uid, uid, uid)) {
            perror("drop privileges"); _exit(1);
        }
        execvp(argv[6], argv + 6);
        perror("execvp"); _exit(127);
    }
    int st;
    waitpid(pid, &st, 0);
    return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}
