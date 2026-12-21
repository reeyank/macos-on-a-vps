#!/bin/sh
# speed-wall: SIP keeps Apple's launchd jobs from being disabled on macOS 27, so freeze the non-essential
# ones instead: SIGSTOP keeps a process alive, so launchd does not respawn it, and it uses no CPU.
# freeze-early.txt: frozen from boot on (nothing the login waits on). freeze-names.txt: frozen once
# the user's Dock and Finder run (freezing some of them before that can stall the login).
D=/Library/macl
freeze() {
  ps -axo pid=,stat=,comm= | awk -v names="$1" '
    BEGIN { n = split(names, a, " "); for (k = 1; k <= n; k++) want[a[k]] = 1 }
    { c = $3; sub(/.*\//, "", c); if ((c in want) && $2 !~ /T/) print $1 }' | xargs kill -STOP 2>/dev/null
}
EARLY=$(tr '\n' ' ' < $D/freeze-early.txt)
LATE="$EARLY $(tr '\n' ' ' < $D/freeze-names.txt)"
i=0; names=$EARLY
while :; do
  if [ "$names" = "$EARLY" ] && pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null; then names=$LATE; fi
  freeze "$names"
  i=$((i + 1))
  if [ $i -lt 300 ]; then sleep 2; else sleep 30; fi
done
