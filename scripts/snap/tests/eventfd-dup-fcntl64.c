#define _GNU_SOURCE
#include <stdio.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/eventfd.h>
extern int fcntl64(int, int, ...);
int main(){
  int a=eventfd(0,EFD_NONBLOCK); int b=fcntl64(a,F_DUPFD_CLOEXEC,0);
  for(int i=0;;i++){ uint64_t v=1,r=0; write(b,&v,8); int n=read(a,&r,8); printf("%d dup-alias=%s\n",i,(n==8&&r==1)?"yes":"NO"); fflush(stdout); sleep(1);} }
