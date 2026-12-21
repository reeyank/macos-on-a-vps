#define _GNU_SOURCE
#include <stdio.h>
#include <stdint.h>
#include <unistd.h>
#include <sys/mman.h>
int main(){
  size_t S=1ul<<30; int fd=memfd_create("memory-backend-memfd",0); ftruncate(fd,S);
  uint64_t *p=mmap(0,S,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
  for(size_t i=0;i<S/8;i+=7) p[i]=i*2654435761u; // leaves some zero pages? none; also make holes
  for(size_t i=0;i<S/8;i+=1<<20) for(size_t j=0;j<4096;j++) p[i+j]=0;
  for(int it=0;;it++){ uint64_t h=0; for(size_t i=0;i<S/8;i++) h=h*31+p[i]; printf("%d sum=%lx\n",it,h); fflush(stdout); sleep(1);} }
