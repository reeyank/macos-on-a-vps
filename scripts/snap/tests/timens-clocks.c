#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <pthread.h>
static double ts(struct timespec t){return t.tv_sec+t.tv_nsec/1e9;}
int main(){
  pthread_mutex_t m=PTHREAD_MUTEX_INITIALIZER; pthread_cond_t c; pthread_condattr_t a;
  pthread_condattr_init(&a); pthread_condattr_setclock(&a,CLOCK_MONOTONIC); pthread_cond_init(&c,&a);
  for(int i=0;;i++){
    struct timespec v,s,r; clock_gettime(CLOCK_MONOTONIC,&v); syscall(SYS_clock_gettime,CLOCK_MONOTONIC,&s); clock_gettime(CLOCK_REALTIME,&r);
    struct timespec d=v; d.tv_sec+=1; pthread_mutex_lock(&m);
    struct timespec b; clock_gettime(CLOCK_REALTIME,&b);
    pthread_cond_timedwait(&c,&m,&d); pthread_mutex_unlock(&m);
    struct timespec e; clock_gettime(CLOCK_REALTIME,&e);
    printf("%d vdso=%.3f sys=%.3f diff=%.3f wait=%.3f\n",i,ts(v),ts(s),ts(v)-ts(s),ts(e)-ts(b)); fflush(stdout);
  }
}
