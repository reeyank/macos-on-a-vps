#!/usr/bin/env python3
"""Turn a machot plugin dump (per-TB start pc, static insn count, executed count) from a macOS boot into
a per-function executed-instruction profile for the HLE seam.

  profile-hle.py MACHOT_OUT [--top 50] [--out DIR] [--syms FILE]

MACHOT_OUT lines: "0x<pc>, <trans>, <insns>, <execs>" (header lines ignored).
Executed guest instructions are attributed to a TB's start pc: execs * insns.
--syms FILE: lines "<guest_va_start> <size> <name> <image>" (from ipsw-syms.sh); a TB start inside
[start, start+size) takes that function. Output: top functions (name, image, VA, share), the top hot
TB start PCs without a symbol, and region shares (kernel EL1 / dyld shared cache / other user)."""
import argparse, bisect, collections, os, sys

def parse(path):
    tb = {}
    with open(path, errors='replace') as f:
        for l in f:
            if not l.startswith('0x'):
                continue
            try:
                a = l.split(',')
                pc = int(a[0], 16); ins = int(a[2]); ex = int(a[3])
            except Exception:
                continue
            if pc in tb:
                p_ins, p_ex = tb[pc]; tb[pc] = (max(p_ins, ins), p_ex + ex)
            else:
                tb[pc] = (ins, ex)
    return tb

def region(va):
    if va >= 0xffff000000000000:
        return 'kernel'
    if 0x180000000 <= va < 0x400000000:
        return 'dsc'
    return 'user'

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('machot'); ap.add_argument('--top', type=int, default=50)
    ap.add_argument('--out', default=None); ap.add_argument('--syms', default=None)
    ap.add_argument('--kernel-low', type=lambda x: int(x, 0), default=0xffff000000000000)
    o = ap.parse_args()
    tb = parse(o.machot)
    total = sum(ins * ex for ins, ex in tb.values())
    reg = collections.Counter()
    for pc, (ins, ex) in tb.items():
        reg[region(pc)] += ins * ex
    syms = []
    if o.syms:
        for l in open(o.syms):
            a = l.split()
            if len(a) >= 4 and not l.startswith('#'):
                syms.append((int(a[0], 16), int(a[1]), a[2], a[3]))
        syms.sort()
        starts = [s[0] for s in syms]
    def lookup(pc):
        if not syms: return None
        i = bisect.bisect_right(starts, pc) - 1
        if i >= 0 and pc < syms[i][0] + syms[i][1]: return syms[i]
        return None
    fn = collections.Counter(); nosym = collections.Counter()
    for pc, (ins, ex) in tb.items():
        v = ins * ex
        s = lookup(pc)
        if s: fn[(s[0], s[2], s[3])] += v
        else: nosym[pc] += v
    out = []
    w = out.append
    w('# macOS executed-instruction profile (machot TCG plugin; TB start pc * static insns * exec count)')
    w(f'# machot file: {o.machot}   TBs={len(tb)}   executed guest insns={total:,}')
    w('# region shares: ' + ', '.join(f'{k}={100.0*v/total:.2f}%' for k, v in reg.most_common()))
    if not syms:
        w('# (no --syms: function table not joined yet)')
        w('## top TB start PCs by executed guest instructions')
        for pc, v in nosym.most_common(o.top):
            w(f'{pc:#018x} {v:>16,} {100.0*v/total:6.3f}%')
    else:
        w(f'## top {o.top} functions by executed guest instructions (of {len(fn)} hit functions, {len(syms)} symbols)')
        w(f'{"share":>7}  {"exec-insns":>16}  {"guest VA":>18}  {"image":<40} name')
        for (va, name, img), v in fn.most_common(o.top):
            w(f'{100.0*v/total:6.3f}% {v:>16,} {va:#018x}  {img:<40} {name}')
        w('')
        w('## next 100 hot TB start PCs with no symbol')
        for pc, v in nosym.most_common(100):
            w(f'{pc:#018x} {v:>16,} {100.0*v/total:6.3f}%')
    txt = '\n'.join(out) + '\n'
    if o.out:
        os.makedirs(o.out, exist_ok=True)
        open(os.path.join(o.out, 'hle-profile.txt'), 'w').write(txt)
        # raw aggregates for later joining: function-less pc table
        with open(os.path.join(o.out, 'pc-insns.tsv'), 'w') as f:
            for pc, (ins, ex) in sorted(tb.items(), key=lambda kv: -kv[1][0] * kv[1][1])[:20000]:
                f.write(f'{pc:#018x}\t{ins * ex}\n')
    sys.stdout.write(txt)

if __name__ == '__main__':
    main()
