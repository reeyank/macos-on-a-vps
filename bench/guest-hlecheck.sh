#!/bin/sh
# Correctness checks for engine/HLE runs: stock-binary hashes and searches whose results must be
# byte-identical with HLE off and on (exercises memcpy/memmove/memset/strlen/strcmp/grep/md5/shasum/zlib).
set -e
MD5=$(command -v md5 || echo /sbin/md5)
echo "== sw_vers"; sw_vers
echo "== file hashes"
for f in /System/Library/CoreServices/SystemVersion.plist /usr/lib/dyld /usr/bin/true /usr/bin/grep "$MD5" /bin/sh; do
  printf '%s ' "$f"; "$MD5" -q "$f"; printf '%s ' "$f"; shasum -a 256 "$f" | cut -d' ' -f1
done
echo "== pipelines"
plutil -convert xml1 -o - /System/Library/CoreServices/SystemVersion.plist | md5 -q
find /System/Library/Frameworks/Foundation.framework -name '*.plist' 2>/dev/null | LC_ALL=C sort > /tmp/hle-find
md5 -q /tmp/hle-find
wc -l < /tmp/hle-find
rm -f /tmp/hle-find
grep -l "CFBundleIdentifier" /System/Library/CoreServices/SystemVersion.plist /System/Library/CoreServices/CoreTypes.bundle/Contents/Info.plist /System/Library/Frameworks/Foundation.framework/Resources/Info.plist 2>/dev/null | LC_ALL=C sort | md5 -q
echo "== mem"
dd if=/dev/zero bs=1048576 count=32 2>/dev/null | md5 -q
dd if=/dev/zero bs=1048576 count=16 2>/dev/null > /tmp/hle-a; cp /tmp/hle-a /tmp/hle-b; cmp /tmp/hle-a /tmp/hle-b && echo cmp-ok
(printf 'x%.0s' 1 2 3 4 5 6 7 8 9 10; printf 'foo bar baz\n'; printf 'abc\n' ) | grep -c foo
printf '%s\n' a b c d e f g h i j | tr '\n' ' ' | md5 -q
rm -f /tmp/hle-a /tmp/hle-b
echo "== zlib (gzip)"
printf 'repeat this line for compression %.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 | gzip -n -c | md5 -q
echo "== done"
