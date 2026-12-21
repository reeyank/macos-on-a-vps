#!/bin/bash
while true; do
  if [ -S /vmfs/vms/mac/qmp.sock ]; then
    t=$(date -u +%H%M%S)
    python3 -I ~/macos27/tools/qmp.py /vmfs/vms/mac/qmp.sock "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$HOME/macos27/shots/$t.png\",\"format\":\"png\",\"device\":\"gfx\",\"head\":0}}" >/dev/null 2>&1
  fi
  sleep 60
done
