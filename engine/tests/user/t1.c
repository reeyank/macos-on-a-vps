#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
static uint64_t fib(int n){ return n<2?n:fib(n-1)+fib(n-2); }
static uint32_t crc(const uint8_t*p,size_t n){uint32_t c=~0u;for(size_t i=0;i<n;i++){c^=p[i];for(int k=0;k<8;k++)c=(c>>1)^(0xEDB88320&-(c&1));}return ~c;}
static int cmp(const void*a,const void*b){uint64_t x=*(uint64_t*)a,y=*(uint64_t*)b;return x<y?-1:x>y;}
int main(int argc,char**argv){
  int n=argc>1?atoi(argv[1]):27;
  uint64_t s=88172645463325252ull; static uint64_t arr[200000]; static uint8_t buf[1<<20];
  for(int i=0;i<200000;i++){s^=s<<13;s^=s>>7;s^=s<<17;arr[i]=s;}
  for(int i=0;i<(1<<20);i++)buf[i]=arr[i%200000]>>((i%7)*8);
  qsort(arr,200000,8,cmp);
  uint64_t h=0;for(int i=0;i<200000;i+=997)h=h*31+arr[i];
  printf("fib(%d)=%lu crc=%08x sort=%016lx\n",n,fib(n),crc(buf,sizeof buf),h);
  double d=0;for(int i=1;i<2000000;i++)d+=1.0/i; printf("h=%.12f\n",d);
  return 0;}
