#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#include <time.h>
#include <sys/reboot.h>
#include <sys/mount.h>
static uint64_t fib(int n){ return n<2?n:fib(n-1)+fib(n-2); }
static uint32_t crc(const uint8_t*p,size_t n){uint32_t c=~0u;for(size_t i=0;i<n;i++){c^=p[i];for(int k=0;k<8;k++)c=(c>>1)^(0xEDB88320&-(c&1));}return ~c;}
static int cmp(const void*a,const void*b){uint64_t x=*(uint64_t*)a,y=*(uint64_t*)b;return x<y?-1:x>y;}
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec*1e-9;}
int main(void){
  setvbuf(stdout,0,_IONBF,0);
  printf("MACL-GUEST init up\n");
  double t0=now();
  uint64_t s=88172645463325252ull; static uint64_t arr[200000]; static uint8_t buf[1<<20];
  for(int i=0;i<200000;i++){s^=s<<13;s^=s>>7;s^=s<<17;arr[i]=s;}
  for(int i=0;i<(1<<20);i++)buf[i]=arr[i%200000]>>((i%7)*8);
  qsort(arr,200000,8,cmp);
  uint64_t h=0;for(int i=0;i<200000;i+=997)h=h*31+arr[i];
  printf("MACL-GUEST fib(32)=%lu crc=%08x sort=%016lx\n",fib(32),crc(buf,sizeof buf),h);
  long n=0; for(int i=0;i<200000;i++) n+=getppid();
  printf("MACL-GUEST syscalls ok %ld, workload %.3f s\n",n,now()-t0);
  sync(); reboot(RB_POWER_OFF); return 0;}
