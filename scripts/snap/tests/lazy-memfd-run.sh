#!/usr/bin/env bash
# usage: run.sh DMTCP_BIN [eager]  -> prints restart time to first output line and checks sums against ref.txt
set -u; D=$1; P=7792; cd ~/macos27/lt
coord(){ pkill -f "dmtcp_coordinator.*-p $P"; sleep 0.5; $D/dmtcp_coordinator --daemon --exit-on-last -p $P >/dev/null 2>&1; sleep 0.5; }
rm -rf ck; mkdir ck; coord
setsid $D/dmtcp_launch -p $P --ckptdir $PWD/ck --no-gzip ./t > out1.txt 2>&1 &
sleep 12; $D/dmtcp_command -p $P -bc; $D/dmtcp_command -p $P -k; sleep 2
[ "${2:-}" = eager ] && for d in ck/*_files; do touch $d/eager; done
du -sh ck/* | tr '\n' ' '; echo; sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; coord
t0=$(date +%s.%N)
setsid $D/dmtcp_restart -p $P ck/ckpt_t_*.dmtcp > out2.txt 2>&1 &
for i in $(seq 1 200); do grep -q sum out2.txt && break; sleep 0.05; done
t1=$(date +%s.%N); sleep 6
first=$(grep sum out2.txt | head -1); echo "first line after $(awk -v a=$t0 -v b=$t1 "BEGIN{printf \"%.2f\", b-a}") s: $first"
grep sum out2.txt | while read it t s d; do r=$(grep "^$it " ref.txt | cut -d' ' -f3); [ "$s" = "$r" ] && echo "it $it ok $d" || echo "it $it MISMATCH $s vs $r"; done | tail -4
cat ck/*_files/lazy.log 2>/dev/null; grep -i 'assert\|fault' out2.txt | head -3; $D/dmtcp_command -p $P -k >/dev/null
