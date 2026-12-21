// resume: a SIGEV_THREAD_ID timer on a worker thread (QEMU's per-vCPU host timer) must keep firing after restart
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>
static volatile long ticks;
static void h(int s, siginfo_t *i, void *u) { ticks++; }
static void *w(void *a) {
  struct sigaction sa = {0}; sa.sa_sigaction = h; sa.sa_flags = SA_SIGINFO | SA_RESTART; sigaction(SIGRTMIN + 3, &sa, 0);
  struct sigevent sev = {0}; sev.sigev_notify = SIGEV_THREAD_ID; sev.sigev_signo = SIGRTMIN + 3; sev._sigev_un._tid = syscall(SYS_gettid);
  timer_t t; if (timer_create(CLOCK_MONOTONIC, &sev, &t)) { perror("timer_create"); return 0; }
  struct itimerspec it = {{0, 10000000}, {0, 10000000}}; timer_settime(t, 0, &it, 0);
  for (;;) pause();
}
int main() { pthread_t p; pthread_create(&p, 0, w, 0);
  for (int i = 0;; i++) { printf("%d ticks=%ld\n", i, ticks); fflush(stdout); sleep(1); } }
