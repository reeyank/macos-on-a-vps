#!/usr/bin/env bash
set -u; D=$1; P=7793; cd ~/macos27/tt
coord(){ pkill -f "dmtcp_coordinator.*-p $P"; sleep 0.5; $D/dmtcp_coordinator --daemon --exit-on-last -p $P >/dev/null 2>&1; sleep 0.5; }
rm -rf ck; mkdir ck; coord
setsid $D/dmtcp_launch -p $P --ckptdir $PWD/ck --no-gzip ./tt > out1.txt 2>&1 &
sleep 4; $D/dmtcp_command -p $P -bc; $D/dmtcp_command -p $P -k; sleep 1; tail -1 out1.txt; coord
setsid $D/dmtcp_restart -p $P ck/ckpt_tt_*.dmtcp > out2.txt 2>&1 & sleep 4; grep -v WARN out2.txt | tail -3; $D/dmtcp_command -p $P -k >/dev/null
