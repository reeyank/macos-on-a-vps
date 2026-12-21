#!/bin/bash
# poll until `sw_vers` over SSH (key auth) succeeds; print seconds since boot start
s=$(cat ~/macos27/logs/boot4.start)
for i in $(seq 1 ${1:-120}); do
  if timeout 90 ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 mac@127.0.0.1 'sw_vers; uname -a; id; uptime' > ~/macos27/logs/sw_vers.txt 2>&1 && grep -q ProductVersion ~/macos27/logs/sw_vers.txt; then
    echo "sw_vers OK at +$(( $(date +%s) - s ))s"; cat ~/macos27/logs/sw_vers.txt; exit 0; fi
  sleep 15
done; echo "no ssh"; cat ~/macos27/logs/sw_vers.txt
