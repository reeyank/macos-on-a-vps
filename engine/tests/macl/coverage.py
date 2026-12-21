#!/usr/bin/env python3
"""Per-decode-pattern tier coverage: for every pattern in target/arm/tcg/a64.decode, generate random
instances that decode to that pattern (first match in file order), run each as the first instruction of a
block under qemu-aarch64 with QEMU_MACL=1 QEMU_MACL_DEBUG=1, and record whether the MACL tier translated it
(a "macl tb" starting at that pc) or declined it to TCG.
usage: coverage.py [--per N] [--out FILE] [--decode PATH]"""
import os, sys, re, random, subprocess, argparse, time
from collections import defaultdict
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import macldt as m

def parse_decode(path):
    pats = []; section = ''; buf = ''; lnum = 0; prev_blank = True
    for ln, raw in enumerate(open(path), 1):
        line = raw.rstrip('\n')
        if line.startswith('###'): section = line.strip('# ').strip(); prev_blank = False; continue
        if line.startswith('# ') and prev_blank and len(line) < 80 and not re.search(r'\b(are|is|allows|encoded)\b', line):
            section = line[2:].strip(); prev_blank = False; continue
        prev_blank = not line.strip()
        if buf: line = buf + ' ' + line.strip()
        else: lnum = ln
        if line.endswith('\\'): buf = line[:-1]; continue
        buf = ''
        code = line.split('#', 1)[0].strip()
        mm = re.match(r'([A-Z][A-Za-z0-9_]*)\s+(.*)', code)
        if not mm: continue
        name, rest = mm.groups(); bits = ''
        for tok in rest.split():
            if tok[0] in '@&%' or '=' in tok: break
            f = re.fullmatch(r'[a-z_][a-z0-9_]*:s?(\d+)', tok)
            if f: bits += '.' * int(f.group(1)); continue
            if re.fullmatch(r'[01.\-]+', tok): bits += tok; continue
            break
        if len(bits) != 32: continue
        fixm = fixv = 0
        for i, ch in enumerate(bits):
            b = 31 - i
            if ch in '01': fixm |= 1 << b; fixv |= int(ch) << b
        pats.append({'name': name, 'line': lnum, 'section': section, 'mask': fixm, 'val': fixv})
    return pats

def main():
    ap = argparse.ArgumentParser(); ap.add_argument('--per', type=int, default=6)
    ap.add_argument('--out', default=os.path.expanduser('~/macos27/eng/coverage.md'))
    work, qemu, runner = m.env_paths()
    ap.add_argument('--decode', default=os.path.join(work, 'qemu', 'target', 'arm', 'tcg', 'a64.decode'))
    a = ap.parse_args()
    m.build_runner()
    pats = parse_decode(a.decode)
    rng = random.Random(1)
    def first_match(w):
        for i, p in enumerate(pats):
            if w & p['mask'] == p['val']: return i
        return None
    cases, owner = [], []
    for pi, p in enumerate(pats):
        got = 0
        for _ in range(a.per * 40):
            if got >= a.per: break
            w = p['val'] | (rng.getrandbits(32) & ~p['mask'])
            if first_match(w) != pi: continue
            got += 1
            st = m.rnd_state(rng, 'simd-fp')
            st['x'] = [m.ARENA_BASE + 0x8000 + 64 * (i % 8) if i != m.STATE_PTR else 0 for i in range(31)]
            st['sp'] = m.ARENA_BASE + 0x9000
            c = m.Case(st, [m.Unit(m.e_b(4), note='TB break'), m.Unit(w, tmpl=p['name'])], [], [], rng.getrandbits(64), cls='ldst')
            cases.append(c); owner.append(pi)
    # FEAT_MOPS instances (CPY*/SET*) with arena-sized size registers can sweep memory far past the arena
    # (TCG's user-mode SET does not stop at the PROT_NONE guard page) and overwrite later cases' code, so
    # they run last.
    order = sorted(range(len(cases)), key=lambda i: re.match(r'(CPY|SET)', pats[owner[i]]['name']) is not None)
    cases = [cases[i] for i in order]; owner = [owner[i] for i in order]
    env = dict(os.environ, QEMU_MACL='1', QEMU_MACL_DEBUG='1', QEMU_PAUTH_FAST='1')
    t0 = time.time(); starts = set(); nxt = 0; crashes = []
    fn = '/tmp/coverage-%d.case' % os.getpid()
    while nxt < len(cases):
        # a wild instance can kill the runner; restart after the case that did, keeping its translation log
        m.write_casefile(fn, [] or cases[nxt:])
        base_shift = nxt
        p = subprocess.run([qemu, '-seed', '1', '-cpu', 'max', runner, fn], env=env, capture_output=True, text=True, timeout=3600)
        for x in re.findall(r'macl tb pc=([0-9a-f]+) ', p.stderr):
            pc = int(x, 16); slot = (pc - m.CODE_BASE) // m.SLOT
            starts.add(pc + base_shift * m.SLOT)
        done = [int(l.split()[0]) for l in p.stdout.splitlines() if l.split() and l.split()[0].isdigit()]
        last = max(done) if done else -1
        if p.returncode == 0 and last == len(cases) - nxt - 1: break
        crashes.append(nxt + last + 1)
        nxt = nxt + last + 2
    if os.path.exists(fn): os.unlink(fn)
    if crashes: print('note: runner restarted after %d wild instances' % len(crashes))
    npro = len(m.prologue())
    acc = defaultdict(lambda: [0, 0, None])
    for ci, (c, pi) in enumerate(zip(cases, owner)):
        addr = m.CODE_BASE + ci * m.SLOT + npro * 4 + 4
        r = acc[pi]; r[1] += 1
        if addr in starts: r[0] += 1
        elif r[2] is None: r[2] = c.units[1].word
    rows = []; tot = [0, 0, 0]
    decl = [acc[i][2] for i in range(len(pats)) if acc[i][2] is not None]
    dis = dict(zip(decl, m.disasm(decl))) if decl else {}
    by_sec = defaultdict(lambda: [0, 0, 0])
    for i, pt in enumerate(pats):
        ok, n, w = acc[i]
        if n == 0: st = 'untested'
        elif ok == n: st = 'yes'; tot[0] += 1; by_sec[pt['section']][0] += 1
        elif ok: st = 'partial %d/%d' % (ok, n); tot[1] += 1; by_sec[pt['section']][1] += 1
        else: st = 'no'; tot[2] += 1; by_sec[pt['section']][2] += 1
        rows.append('| %s | %d | %s | %s | %s |' % (pt['name'], pt['line'], pt['section'], st,
                    ('`%08x %s`' % (w, dis.get(w, ''))) if w is not None else ''))
    head = ['# MACL tier coverage by a64.decode pattern', '',
            'Generated by tests/macl/coverage.py at %s on QEMU %s (%d patterns, %d random instances each, %d s).' %
            (time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime()),
             subprocess.run(['git', '-C', os.path.join(work, 'qemu'), 'rev-parse', '--short', 'HEAD'], capture_output=True, text=True).stdout.strip(),
             len(pats), a.per, time.time() - t0),
            'An instance counts as translated when the MACL tier emits a block starting at it (the instruction is the',
            'first of its block). "partial" usually means some field values decline (register 31, sizes, reserved',
            'encodings that UNDEF). The sample is one declined instance.', '',
            '**Patterns: %d fully translated, %d partial, %d not translated** (%d shadowed by an earlier pattern, untested).' % (tuple(tot) + (len(pats) - sum(tot),)), '',
            '| Section | yes | partial | no |', '|---|---|---|---|']
    for sec, (y, pa, no) in by_sec.items(): head.append('| %s | %d | %d | %d |' % (sec or '(top)', y, pa, no))
    head += ['', '| Pattern | a64.decode line | Section | Tier | Declined sample |', '|---|---|---|---|---|']
    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    open(a.out, 'w').write('\n'.join(head + rows) + '\n')
    print('coverage: %d patterns: %d yes, %d partial, %d no -> %s' % (len(pats), tot[0], tot[1], tot[2], a.out))

if __name__ == '__main__':
    main()
