#!/bin/sh
# Fixed macOS 27 guest workloads (run in the guest over SSH). Prints "name best_ms runs_ms".
# Every workload is stock Apple binaries from the sealed system volume, so stripped/stock kernels
# and QEMU configs run byte-identical guest code.
N=${N:-3}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
run() {
  name=$1; shift; best=999999999; all=""
  for i in $(seq $N); do
    t0=$(ms); sh -c "$*" >/dev/null 2>&1; t1=$(ms); d=$((t1 - t0)); all="$all $d"
    [ $d -lt $best ] && best=$d
  done
  echo "$name $best$all"
}
uptime
run exec20   'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do /usr/bin/true; done'
run plutil10 'for i in 1 2 3 4 5 6 7 8 9 10; do plutil -convert json -o - /System/Library/CoreServices/SystemVersion.plist; done'
run find     'find /System/Library/Frameworks -name "*.plist" | wc -l'
run awk      'awk "BEGIN{s=0;for(i=0;i<2000000;i++)s+=i%7;print s}"'
run md5_64m  'dd if=/dev/zero bs=1048576 count=64 | md5'
run osascript 'osascript -e "return 1"'
run sysctl   'for i in 1 2 3 4 5 6 7 8 9 10; do sysctl -a; done'
