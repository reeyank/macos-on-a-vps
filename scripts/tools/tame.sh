#!/bin/sh
# Runs as root inside the macOS guest. macOS 27 ignores both offline disabled.plist edits and
# `launchctl disable` for its first-login hogs (they come back after a reboot), and bootout doesn't
# stick (on-demand relaunch). SIGSTOP deadlocked login, and background QoS is not lifted by a
# synchronous request either: UserAccountUpdater sat 20+ min on a demoted remindd. So only pure hogs
# that nothing in login calls are demoted (taskpolicy -b), as they appear, until /tmp/tame.release
# exists (the desktop is drawn) or 30 min pass. Keep remindd, mobileassetd (seedutil) and the
# ScreenTime/accounts daemons off this list.
HOGS=" linkd intelligenceplatformd intelligenceflowd knowledgeconstructiond suggestd \
 photoanalysisd mediaanalysisd mds mds_stores mdworker mdworker_shared mdbulkimport corespotlightd \
 softwareupdated fontworker biomed BiomeAgent biomesyncd duetexpertd triald modelmanagerd \
 generativeexperiencesd siriknowledged siriactionsd assistantd parsecd spotlightknowledged weatherd \
 newsd translationd mlhostd "
pids() { ps -Ao pid=,comm= | while read -r p c; do case "$HOGS" in *" ${c##*/} "*) echo "$p";; esac; done; }
end=$(( $(date +%s) + ${1:-1800} )); seen=" "
while [ ! -f /tmp/tame.release ] && [ "$(date +%s)" -lt "$end" ]; do
  for p in $(pids); do case "$seen" in *" $p "*) ;; *) taskpolicy -b -p "$p" 2>/dev/null && seen="$seen$p ";; esac; done
  sleep 20   # each pass forks ps + a shell loop: ~25% of a vCPU at 5 s under TCG
done
echo "demoted to background QoS: $seen"
