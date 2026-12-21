// resume lazy memfd restore check: a 2 GiB memfd mapped twice (with holes), 512 MiB anonymous.
// Prints a checksum per second, after writing through mapping A and reading through B.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>
#include <sys/mman.h>
static double now(){struct timespec t;clock_gettime(CLOCK_REALTIME,&t);return t.tv_sec+t.tv_nsec/1e9;}
int main(){
  size_t S=2ul<<30, A=512ul<<20; int fd=memfd_create("memory-backend-memfd",0); ftruncate(fd,S);
  uint64_t *p=mmap(0,S,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
  uint64_t *q=mmap(0,S,PROT_READ,MAP_SHARED,fd,0);
  uint64_t *a=mmap(0,A,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
  for(size_t i=0;i<S/8;i+=5) p[i]=i*2654435761u+1;
  for(size_t i=0;i<S/8;i+=1<<18) for(size_t j=0;j<8192;j++) p[i+j]=0;   // 64 KiB holes every 2 MiB
  for(size_t i=0;i<A/8;i+=3) a[i]=i^0x5555;
  for(int it=0;;it++){
    double t=now(); p[it*4097%(S/8)]+=1;  // write through A
    uint64_t h=0; for(size_t i=0;i<S/8;i++) h=h*31+q[i]; for(size_t i=0;i<A/8;i++) h=h*31+a[i];
    printf("%d %.3f sum=%lx (%.2fs)\n",it,t,h,now()-t); fflush(stdout); sleep(1);} }
