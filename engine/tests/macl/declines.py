#!/usr/bin/env python3
"""Which generated instructions make the tier decline: for a class, regenerate the default run's
cases, run QEMU_MACL=1 QEMU_MACL_DEBUG=1, and count the templates of body instructions where a MACL
block ends without a MACL block starting (the instruction TCG took over at).
usage: declines.py CLASS [--cases N] [--seed S]"""
import sys, os, re, random, zlib, subprocess, argparse
from collections import Counter
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import macldt as m
ap = argparse.ArgumentParser(); ap.add_argument('cls'); ap.add_argument('--cases', type=int, default=1000)
ap.add_argument('--seed', type=int, default=1); ap.add_argument('--len', type=int, default=24); a = ap.parse_args()
m.build_runner()
g = m.Gen(a.cls, random.Random(a.seed), a.len, m.load_templates(a.cls))
cases = [g.gen_case((a.seed << 20) ^ (zlib.crc32(a.cls.encode()) << 32) ^ i) for i in range(a.cases)]
fn = '/tmp/declines-%d.case' % os.getpid(); m.write_casefile(fn, cases)
work, qemu, runner = m.env_paths()
env = dict(os.environ, QEMU_MACL='1', QEMU_MACL_DEBUG='1', QEMU_PAUTH_FAST='1')
err = subprocess.run([qemu, '-seed', '1', '-cpu', 'max', runner, fn], env=env, capture_output=True, text=True).stderr
os.unlink(fn)
starts, ends = set(), set()
for mm in re.finditer(r'macl tb pc=([0-9a-f]+) n=(\d+)', err):
    pc = int(mm.group(1), 16); starts.add(pc); ends.add(pc + 4 * int(mm.group(2)))
where = {}
npro = len(m.prologue())
for i, c in enumerate(cases):
    off = getattr(c, 'entry_off', 0)
    b0 = m.CODE_BASE + i * m.SLOT + off + 4 * npro
    for k, u in enumerate(c.units): where[b0 + 4 * k] = u
cnt, ex = Counter(), {}
for e in ends - starts:
    u = where.get(e)
    if u is None: continue
    key = u.tmpl or u.note
    cnt[key] += 1; ex.setdefault(key, []).append(u.word)
tot = sum(cnt.values())
print('%s: %d tier exits inside test bodies' % (a.cls, tot))
for k, n in cnt.most_common(40):
    ws = sorted(set(ex[k]))[:3]
    print('  %5d  %-16s %s' % (n, k, ' | '.join('%08x %s' % (w, d) for w, d in zip(ws, m.disasm(ws)))))
