#!/usr/bin/env bash
# Run a root shell command in the guest through the payload's rootrun LaunchDaemon (no sudo).
#   tools/groot.sh 'csrutil status'      (env GROOT_TIMEOUT, default 300 s)
set -uo pipefail
SSH=(ssh -p 10022 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 ${GUEST_USER:-mac}@127.0.0.1)
id=r$$$(date +%s%N | tail -c 7)
printf '%s\n' "$*" | "${SSH[@]}" "cat > /Users/Shared/macl/$id.tmp && mv /Users/Shared/macl/$id.tmp /Users/Shared/macl/$id.cmd" || exit 255
t0=$(date +%s)
until "${SSH[@]}" "test -f /Users/Shared/macl/$id.rc" 2>/dev/null; do
  [ $(( $(date +%s) - t0 )) -lt "${GROOT_TIMEOUT:-300}" ] || { echo "groot: timeout" >&2; exit 124; }; sleep 1; done
"${SSH[@]}" "cat /Users/Shared/macl/$id.out; rc=\$(cat /Users/Shared/macl/$id.rc); rm -f /Users/Shared/macl/$id.out /Users/Shared/macl/$id.rc; exit \$rc"
