#!/bin/bash
# HLE seam verification (hle track): user-mode and system-mode tests.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
fail=0
"$HERE/run-user.sh" "$@" || fail=1
"$HERE/run-sys.sh" || fail=1
[ $fail = 0 ] && echo "HLE ALL OK" || { echo "HLE FAILED"; exit 1; }
