#!/bin/sh
# Bench-only root command runner (bench2 track). Guest sudo stalls once the speed-wall track's freezer has acted, so the
# host runs root commands by dropping NAME.cmd (a sh script) into /Users/Shared/macl as user mac;
# this root LaunchDaemon runs it and leaves NAME.out and NAME.rc. tools/groot.sh is the host side.
D=/Users/Shared/macl
mkdir -p $D; chown 501:20 $D; chmod 700 $D
while :; do
  for f in $D/*.cmd; do
    [ -f "$f" ] || continue
    o=${f%.cmd}; mv "$f" "$o.run"
    /bin/sh "$o.run" > "$o.out" 2>&1; echo $? > "$o.rc.tmp"
    chown 501:20 "$o.out" "$o.rc.tmp"; mv "$o.rc.tmp" "$o.rc"; rm -f "$o.run"
  done
  sleep 1
done
