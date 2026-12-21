#!/usr/bin/env python3
"""MACL differential tester: random instruction sequences from encoding templates, run under
qemu-aarch64 three ways (TCG, QEMU_MACL=1, QEMU_MACL=1 QEMU_MACL_PRECISE_FLAGS=1), compared field by
field; failures are reduced to one instruction and its input state.

  macldt.py run CLASS... [--cases N] [--len L] [--seed S] [--out DIR] [--no-reduce]
  macldt.py replay FILE.case          re-run a saved reproducer three ways and print the diff
  macldt.py check-templates [CLASS]   parse templates, print counts and sample encodings

See README.md for the template format."""
import os, sys, struct, random, subprocess, argparse, re, json, tempfile, shutil, time, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
TDIR = os.path.join(HERE, 'templates')
CODE_BASE = 0x40000000
ARENA_BASE = 0x20000000
ARENA_SIZE = 128 * 1024
SLOT = 16384
ST_X, ST_SP, ST_NZCV, ST_FPCR, ST_FPSR, ST_TPIDR, ST_RET, ST_V, ST_SIZE = 0, 248, 256, 264, 272, 280, 288, 304, 816
STATE_PTR = 28
FIELDS = (['sig', 'si_code', 'fault_addr', 'fault_pc'] + ['x%d' % i for i in range(31)] +
          ['sp', 'nzcv', 'fpcr', 'fpsr', 'tpidr'] + ['v%d.%s' % (i // 2, 'lo' if i % 2 == 0 else 'hi') for i in range(64)] + ['arena'])
SYS = {'on': False, 'g16': False, 'smp': 1}   # system-mode target (set by --system)
SYS_CODE_BASE = 0x10000000

def code_base(): return SYS_CODE_BASE if SYS['on'] else CODE_BASE

MODES = [('tcg', {}), ('macl', {'QEMU_MACL': '1'}), ('macl-precise', {'QEMU_MACL': '1', 'QEMU_MACL_PRECISE_FLAGS': '1'})]

# ---------------------------------------------------------------- encoders for harness instructions
def e_ldr(t, n, off): return 0xF9400000 | (off // 8) << 10 | n << 5 | t
def e_str(t, n, off): return 0xF9000000 | (off // 8) << 10 | n << 5 | t
def e_ldp(t, t2, n, off): return 0xA9400000 | ((off // 8) & 0x7f) << 15 | t2 << 10 | n << 5 | t
def e_stp(t, t2, n, off): return 0xA9000000 | ((off // 8) & 0x7f) << 15 | t2 << 10 | n << 5 | t
def e_ldpq(t, t2, n, off): return 0xAD400000 | ((off // 16) & 0x7f) << 15 | t2 << 10 | n << 5 | t
def e_stpq(t, t2, n, off): return 0xAD000000 | ((off // 16) & 0x7f) << 15 | t2 << 10 | n << 5 | t
def e_addi(d, n, imm): return 0x91000000 | imm << 10 | n << 5 | d
def e_subi(d, n, imm): return 0xD1000000 | imm << 10 | n << 5 | d
SYSREG = {'nzcv': 0xD53B4200, 'fpcr': 0xD53B4400, 'fpsr': 0xD53B4420, 'tpidr_el0': 0xD53BD040}
def e_mrs(t, r): return SYSREG[r] | t
def e_msr(r, t): return (SYSREG[r] & ~(1 << 21)) | t
def e_b(off): return 0x14000000 | ((off >> 2) & 0x3ffffff)
def e_bl(off): return 0x94000000 | ((off >> 2) & 0x3ffffff)
def e_br(n): return 0xD61F0000 | n << 5
def e_ret(n=30): return 0xD65F0000 | n << 5
def e_adr(d, off): return 0x10000000 | (off & 3) << 29 | ((off >> 2) & 0x7ffff) << 5 | d
def e_movz(d, imm, sh=0): return 0xD2800000 | (sh // 16) << 21 | (imm & 0xffff) << 5 | d
def e_movk(d, imm, sh=0): return 0xF2800000 | (sh // 16) << 21 | (imm & 0xffff) << 5 | d
def e_movn(d, imm, sh=0): return 0x92800000 | (sh // 16) << 21 | (imm & 0xffff) << 5 | d
def e_cbnz(t, off): return 0xB5000000 | ((off >> 2) & 0x7ffff) << 5 | t

def mov_imm64(d, v):
    """movz/movk sequence for a 64-bit constant (no flags touched)."""
    v &= (1 << 64) - 1
    out = [e_movz(d, v & 0xffff)]
    for sh in (16, 32, 48):
        if (v >> sh) & 0xffff: out.append(e_movk(d, (v >> sh) & 0xffff, sh))
    return out

def prologue():
    w = []
    for r, off in (('nzcv', ST_NZCV), ('fpcr', ST_FPCR), ('fpsr', ST_FPSR), ('tpidr_el0', ST_TPIDR)):
        w += [e_ldr(0, STATE_PTR, off), e_msr(r, 0)]
    w.append(e_addi(0, STATE_PTR, ST_V))
    for i in range(0, 32, 2): w.append(e_ldpq(i, i + 1, 0, i * 16))
    w += [e_ldr(0, STATE_PTR, ST_SP), e_addi(31, 0, 0)]
    for i in range(0, 28, 2): w.append(e_ldp(i, i + 1, STATE_PTR, i * 8))
    w.append(e_ldp(29, 30, STATE_PTR, 29 * 8))
    w.append(e_b(4))   # end the block: the body starts its own TB instead of riding a TCG fallback TB
    return w

def epilogue():
    w = [e_stp(i, i + 1, STATE_PTR, i * 8) for i in range(0, 28, 2)]
    w.append(e_stp(29, 30, STATE_PTR, 29 * 8))
    w += [e_addi(0, 31, 0), e_str(0, STATE_PTR, ST_SP)]
    for r, off in (('nzcv', ST_NZCV), ('fpcr', ST_FPCR), ('fpsr', ST_FPSR), ('tpidr_el0', ST_TPIDR)):
        w += [e_mrs(0, r), e_str(0, STATE_PTR, off)]
    w.append(e_addi(0, STATE_PTR, ST_V))
    for i in range(0, 32, 2): w.append(e_stpq(i, i + 1, 0, i * 16))
    w += [e_ldr(0, STATE_PTR, ST_RET), e_ret(0)]
    return w

# ---------------------------------------------------------------- templates
REG_ROLES = {'r', 'rsp', 'w', 'wsp', 'v', 'base', 'idx', 'tgt', 'wn'}
TGT_ROLES = {'t26': (0, 26), 't19': (5, 19), 't14': (5, 14), 'lit19': (5, 19)}

class Template:
    def __init__(self, cls, name, enc, cons, reject, weight, src):
        self.cls, self.name, self.src, self.weight, self.reject = cls, name, src, weight, reject
        self.fields = {}; self.fixed = 0; self.fixmask = 0
        pos = 32
        for tok in enc.split():
            if ':' in tok:
                nm, wd = tok.split(':'); wd = int(wd); pos -= wd
                if nm in self.fields: raise ValueError('%s: duplicate field %s' % (src, nm))
                self.fields[nm] = (pos, wd)
            else:
                if not re.fullmatch(r'[01x]+', tok): raise ValueError('%s: bad token %r' % (src, tok))
                for ch in tok:
                    pos -= 1
                    if ch != 'x': self.fixmask |= 1 << pos; self.fixed |= int(ch) << pos
                    else: self.fields['_x%d' % pos] = (pos, 1)
        if pos != 0: raise ValueError('%s: encoding is %d bits, not 32' % (src, 32 - pos))
        self.roles = {}; self.vals = {}; self.fixed_roles = {}
        for c in cons:
            m = re.fullmatch(r'(\w+)(!?=)(.+)', c)
            if not m: raise ValueError('%s: bad constraint %r' % (src, c))
            f, op, v = m.groups()
            if re.fullmatch(r'x\d+', f) and f not in self.fields and op == '=' and v == 'tgt':
                self.fixed_roles[int(f[1:])] = v; continue
            if f not in self.fields: raise ValueError('%s: constraint on unknown field %s' % (src, f))
            if op == '=' and (v in REG_ROLES or v in TGT_ROLES or v.startswith('base') or v.startswith('idx')):
                self.roles[f] = v; continue
            s = set()
            for part in v.split(','):
                if '-' in part[1:]:
                    a, b = part.split('-', 1) if not part.startswith('-') else (part, part)
                    s.update(range(int(a, 0), int(b, 0) + 1))
                else: s.add(int(part, 0))
            if op == '!=':
                s = set(range(1 << self.fields[f][1])) - s if self.fields[f][1] <= 16 else ('not', s)
            self.vals[f] = s

def logimm_ok(sf, N, imms):
    """DecodeBitMasks validity for logical immediates."""
    if sf == 0 and N == 1: return False
    v = (N << 6) | (~imms & 0x3f)
    if v == 0: return False
    ln = v.bit_length() - 1
    if ln < 1: return False
    levels = (1 << ln) - 1
    return (imms & levels) != levels

REJECT_ENV = {'logimm_ok': logimm_ok}

def load_templates(cls):
    if cls == 'mixed':
        out = []
        for f in sorted(os.listdir(TDIR)):
            if f.endswith('.tmpl') and f != 'mixed.tmpl':
                ts = load_templates(f[:-5])
                tw = sum(t.weight for t in ts)      # every class draws equally often over the sequence
                for t in ts:
                    t.weight /= tw
                out += ts
        return out
    path = os.path.join(TDIR, cls + '.tmpl')
    out = []
    for ln, line in enumerate(open(path), 1):
        line = line.split('#', 1)[0].strip()
        if not line: continue
        parts = [p.strip() for p in line.split('|')]
        if len(parts) < 2: raise ValueError('%s:%d: need NAME | ENCODING [| CONSTRAINTS] [| reject: EXPR]' % (path, ln))
        cons, reject, weight = [], None, 1.0
        for p in parts[2:]:
            if p.startswith('reject:'): reject = p[7:].strip()
            else:
                for c in p.split():
                    if c.startswith('weight='): weight = float(c[7:])
                    else: cons.append(c)
        out.append(Template(cls, parts[0], parts[1], cons, reject, weight, '%s:%d' % (path, ln)))
    return out

# ---------------------------------------------------------------- random values
M64 = (1 << 64) - 1
INTERESTING64 = [0, 1, 2, M64, M64 - 1, 1 << 63, (1 << 63) - 1, 0xffffffff, 0x80000000, 0x7fffffff, 1 << 32,
                 0xffffffff80000000, 0x7fffffff80000000, 0xff, 0xffff, 0x8000, 0x80, 0x5555555555555555,
                 0xaaaaaaaaaaaaaaaa, 0x00000000ffff0000]

def rnd_x(rng):
    k = rng.random()
    if k < 0.3: return rng.choice(INTERESTING64)
    if k < 0.45: return rng.randrange(64)
    if k < 0.55: return (-rng.randrange(1, 64)) & M64
    if k < 0.7: return rng.getrandbits(32)
    if k < 0.75: return rng.getrandbits(32) | 0xffffffff00000000
    return rng.getrandbits(64)

F64S = [0, 1 << 63, 0x3ff0000000000000, 0xbff0000000000000, 0x7ff0000000000000, 0xfff0000000000000,
        0x7ff8000000000000, 0x7ff4000000000001, 0xfff8000000000123, 0x7ff0000000000001, 1, 0x000fffffffffffff,
        0x0010000000000000, 0x7fefffffffffffff, 0x4330000000000000, 0x43e0000000000000, 0xc3e0000000000000,
        0x3fe0000000000000, 0x4000000000000000, 0x3fefffffffffffff, 0x41dfffffffc00000]
F32S = [0, 0x80000000, 0x3f800000, 0xbf800000, 0x7f800000, 0xff800000, 0x7fc00000, 0x7fa00001, 0xffc00123,
        0x7f800001, 1, 0x007fffff, 0x00800000, 0x7f7fffff, 0x4b000000, 0x4f000000, 0xcf000000, 0x3f000000,
        0x5f000000, 0x4effffff, 0x3f7fffff]
F16S = [0, 0x8000, 0x3c00, 0xbc00, 0x7c00, 0xfc00, 0x7e00, 0x7d01, 0xfe12, 0x7c01, 1, 0x03ff, 0x0400, 0x7bff, 0x3800]

def rnd_lane(rng, bits):
    k = rng.random()
    if bits == 64:
        if k < 0.4: return rng.choice(F64S)
        if k < 0.7: return rng.choice(INTERESTING64)
        if k < 0.85: e = rng.randrange(0x3c0, 0x440); return rng.getrandbits(1) << 63 | e << 52 | rng.getrandbits(52)
        return rng.getrandbits(64)
    if bits == 32:
        if k < 0.4: return rng.choice(F32S)
        if k < 0.6: return rng.choice([0, 1, 0xffffffff, 0x80000000, 0x7fffffff, 0xff, 0x80, 0x7f])
        if k < 0.85: e = rng.randrange(0x60, 0xa0); return rng.getrandbits(1) << 31 | e << 23 | rng.getrandbits(23)
        return rng.getrandbits(32)
    if bits == 16:
        if k < 0.5: return rng.choice(F16S)
        return rng.getrandbits(16)
    return rng.getrandbits(8) if k < 0.7 else rng.choice([0, 0x80, 0x7f, 0xff, 1])

def rnd_vec(rng):
    bits = rng.choice([8, 16, 32, 32, 64, 64])
    v = 0
    for i in range(128 // bits): v |= rnd_lane(rng, bits) << (i * bits)
    return v

def rnd_state(rng, cls):
    st = {'x': [rnd_x(rng) for _ in range(31)], 'v': [rnd_vec(rng) for _ in range(32)],
          'nzcv': rng.randrange(16) << 28, 'fpcr': 0, 'fpsr': 0, 'tpidr': rnd_x(rng),
          'sp': ARENA_BASE + ARENA_SIZE // 2 + 16 * rng.randrange(-64, 64)}
    if cls in ('fp', 'simd-fp', 'simd', 'sys-el0', 'mixed'):
        st['fpcr'] = rng.choice([0, 0, 1, 2, 3]) << 22 | rng.choice([0, 0, 1]) << 25 | rng.choice([0, 0, 1]) << 24 \
            | rng.choice([0, 0, 1]) << 19 | rng.choice([0, 0, 0, 1]) << 26
        st['fpsr'] = rng.choice([0, 0, 0, 0x9f, 1 << 27, rng.getrandbits(5)])
    st['x'][STATE_PTR] = 0
    return st

def pack_state(st):
    b = bytearray(ST_SIZE)
    for i, v in enumerate(st['x']): struct.pack_into('<Q', b, ST_X + 8 * i, v & M64)
    for off, k in ((ST_SP, 'sp'), (ST_NZCV, 'nzcv'), (ST_FPCR, 'fpcr'), (ST_FPSR, 'fpsr'), (ST_TPIDR, 'tpidr')):
        struct.pack_into('<Q', b, off, st[k] & M64)
    for i, v in enumerate(st['v']): struct.pack_into('<QQ', b, ST_V + 16 * i, v & M64, v >> 64)
    return bytes(b)

# ---------------------------------------------------------------- units: one instruction word each
class Unit:
    """word, optional relocation (kind, label), dep = index of a unit this one needs, note for reports."""
    __slots__ = ('word', 'reloc', 'dep', 'note', 'tmpl')
    def __init__(self, word, reloc=None, dep=None, note='', tmpl=None):
        self.word, self.reloc, self.dep, self.note, self.tmpl = word, reloc, dep, note, tmpl
    def to_json(self): return [self.word, self.reloc, self.dep, self.note, self.tmpl]
    @staticmethod
    def from_json(j): return Unit(*j)

class Case:
    def __init__(self, state, units, subs, lits, arena_seed, arena=None, cls=''):
        self.state, self.units, self.subs, self.lits, self.arena_seed, self.arena, self.cls = state, units, subs, lits, arena_seed, arena, cls
    def to_json(self):
        return {'cls': self.cls, 'state': {k: (v if not isinstance(v, list) else [hex(x) for x in v]) for k, v in self.state.items()},
                'units': [u.to_json() for u in self.units], 'subs': [[u.to_json() for u in s] for s in self.subs],
                'lits': self.lits, 'arena_seed': self.arena_seed, 'arena': self.arena.hex() if self.arena else None}
    @staticmethod
    def from_json(j):
        st = {k: ([int(x, 16) for x in v] if isinstance(v, list) else v) for k, v in j['state'].items()}
        return Case(st, [Unit.from_json(u) for u in j['units']], [[Unit.from_json(u) for u in s] for s in j['subs']],
                    j['lits'], j['arena_seed'], bytes.fromhex(j['arena']) if j.get('arena') else None, j.get('cls', ''))

def keep_units(case, keep):
    """Return a case containing only the body units whose indices are in keep (labels re-targeted forward),
    dropping units whose dependency was dropped."""
    keep = set(keep)
    changed = True
    while changed:
        changed = False
        for i in sorted(keep):
            d = case.units[i].dep
            if d is not None and d not in keep: keep.discard(i); changed = True
    order = sorted(keep); newidx = {o: n for n, o in enumerate(order)}
    def remap(lbl):
        if lbl[0] != 'U': return lbl
        j = lbl[1]
        while j < len(case.units) and j not in keep: j += 1
        return ('U', newidx[j]) if j in newidx else ('END',)
    units = []
    for o in order:
        u = case.units[o]
        units.append(Unit(u.word, (u.reloc[0], remap(tuple(u.reloc[1]))) if u.reloc else None,
                          newidx.get(u.dep) if u.dep is not None else None, u.note, u.tmpl))
    return Case(case.state, units, case.subs, case.lits, case.arena_seed, case.arena, case.cls)

def layout(case, rng_off=0):
    """Encode a case into (entry_off, words)."""
    pro, epi = prologue(), epilogue()
    words = list(pro); body0 = len(words)
    words += [u.word for u in case.units]
    end = len(words); words += epi
    sub_at = []
    for s in case.subs:
        sub_at.append(len(words)); words += [u.word for u in s]
    lit_at = len(words)
    if lit_at % 2: words.append(0xd503201f); lit_at += 1
    for v in case.lits: words += [v & 0xffffffff, (v >> 32) & 0xffffffff]
    def addr(lbl):
        k = lbl[0]
        if k == 'U': return body0 + lbl[1]
        if k == 'END': return end
        if k == 'SUB': return sub_at[lbl[1]]
        if k == 'LIT': return lit_at + 2 * lbl[1]
        raise ValueError(lbl)
    def fix(i, u):
        if not u.reloc: return
        kind, lbl = u.reloc; lbl = tuple(lbl)
        off = (addr(lbl) - i) * 4
        if kind == 'adr': words[i] = (words[i] & ~(3 << 29 | 0x7ffff << 5)) | (off & 3) << 29 | ((off >> 2) & 0x7ffff) << 5
        else:
            lo, wd = TGT_ROLES[kind]
            words[i] = (words[i] & ~(((1 << wd) - 1) << lo)) | (((off >> 2) & ((1 << wd) - 1)) << lo)
    for n, u in enumerate(case.units): fix(body0 + n, u)
    for s, base in zip(case.subs, sub_at):
        for n, u in enumerate(s): fix(base + n, u)
    if len(words) * 4 + rng_off > SLOT: raise ValueError('case too long')
    return rng_off, words

MEM_CLASSES = ('ldst', 'sys-el0', 'simd', 'mixed')
BODY_ADDRS = set()
def arena_size_for(cases):
    return ARENA_SIZE if any(c.cls in MEM_CLASSES or c.arena for c in cases) else 4096

def write_casefile(path, cases):
    asz = arena_size_for(cases)
    if SYS['on']: asz = ARENA_SIZE
    out = bytearray(b'MACLDT01' + struct.pack('<IIQQII', len(cases), SLOT, code_base(), ARENA_BASE, asz, (1 if SYS['g16'] else 0) | ((2 | SYS.get('idle', 0) << 8) if SYS.get('idle') else 0) | (4 if SYS.get('stress') else 0) | (8 if SYS.get('sa') else 0)))
    BODY_ADDRS.clear()
    for ci, c in enumerate(cases):
        eoff, words = layout(c, getattr(c, 'entry_off', 0))
        b0 = code_base() + ci * SLOT + eoff + 4 * len(prologue())
        BODY_ADDRS.update(range(b0, b0 + 4 * len(c.units), 4))
        out += struct.pack('<IIQII', eoff, len(words), c.arena_seed, 1 if c.arena else 0, getattr(c, 'sysflags', 0))
        out += pack_state(c.state)
        if c.arena: out += c.arena[:asz].ljust(asz, b'\0')
        out += struct.pack('<%dI' % len(words), *words)
    open(path, 'wb').write(out)

# ---------------------------------------------------------------- generator
class Gen:
    def __init__(self, cls, rng, length, templates):
        self.cls, self.rng, self.length, self.t = cls, rng, length, templates
        self.int_t = templates if cls == 'int' else _templates_cached('int')
        self.weights = [t.weight for t in templates]

    def pick_reg(self, role, chosen, forbid):
        rng = self.rng
        if chosen and rng.random() < 0.2:
            c = rng.choice(chosen)
            if not (role in ('w', 'wsp', 'wn') and c in forbid): return c
        if role in ('r', 'w', 'wsp', 'rsp') and rng.random() < 0.12: r = 31
        else: r = rng.randrange(31)
        if role in ('w', 'wsp', 'wn', 'base', 'idx', 'tgt') and r in forbid: r = rng.choice([x for x in range(31) if x not in forbid])
        if role in ('idx', 'tgt', 'wn') and r == 31: r = rng.choice([x for x in range(31) if x not in forbid])
        if role == 'idx' and r in chosen: r = rng.choice([x for x in range(31) if x not in forbid and x not in chosen])
        return r

    def pick_val(self, t, f):
        pos, wd = t.fields[f]
        if f in t.vals:
            s = t.vals[f]
            if isinstance(s, tuple):
                while True:
                    v = self.rng.getrandbits(wd)
                    if v not in s[1]: return v
            return self.rng.choice(sorted(s))
        if self.rng.random() < 0.3:
            return self.rng.choice([0, 1, (1 << wd) - 1, (1 << wd) - 2, 1 << (wd - 1), (1 << (wd - 1)) - 1]) & ((1 << wd) - 1)
        return self.rng.getrandbits(wd)

    def instance(self, t, forbid):
        """Returns (word, fieldvals, roles) or None if the reject predicate fires repeatedly."""
        for _ in range(50):
            vals = {}; chosen = []
            for f, (pos, wd) in t.fields.items():
                role = t.roles.get(f)
                if role in REG_ROLES or (role and (role.startswith('base') or role.startswith('idx'))):
                    rr = role if role in REG_ROLES else role.split(':')[0]
                    if rr == 'v': vals[f] = self.rng.randrange(32) if not chosen or self.rng.random() > 0.2 else self.rng.choice(chosen)
                    else: vals[f] = self.pick_reg(rr, chosen, forbid)
                    chosen.append(vals[f])
                elif role in TGT_ROLES: vals[f] = 0
                else: vals[f] = self.pick_val(t, f)
            if t.reject:
                try:
                    if eval(t.reject, dict(REJECT_ENV), dict(vals)): continue
                except Exception as e: raise ValueError('%s: reject expression failed: %s' % (t.src, e))
            w = t.fixed
            for f, (pos, wd) in t.fields.items(): w |= (vals[f] & ((1 << wd) - 1)) << pos
            return w, vals
        return None

    def emit_insn(self, units, t, forbid, ngroups_hint, lits):
        inst = self.instance(t, forbid)
        if not inst: return False
        w, vals = inst
        setup = []; reloc = None
        for f, role in t.roles.items():
            r = vals[f]
            if role.startswith('base'):
                # base[:align] -> point the register into the arena (or near its edges, to fault)
                k = self.rng.random()
                align = int(role.split(':')[1]) if ':' in role else 0
                if k < 0.98: off = self.rng.randrange(8192, ARENA_SIZE // 2) & ~(align - 1 if align else self.rng.choice([0, 1, 3, 7, 15, 15, 15]))
                elif k < 0.992: off = ARENA_SIZE - self.rng.randrange(0, 48)
                elif k < 0.997: off = self.rng.randrange(0, 48)
                else: off = self.rng.choice([-(1 << 40), 0x1000 - ARENA_BASE])
                v = (ARENA_BASE + off) & M64
                if r == 31:
                    sc = 27 if 27 not in forbid else 26
                    setup += [Unit(x, note='setup sp') for x in mov_imm64(sc, v)] + [Unit(e_addi(31, sc, 0), note='setup sp')]
                else: setup += [Unit(x, note='setup base') for x in mov_imm64(r, v)]
            elif role.startswith('idx'):
                k = self.rng.random()
                v = self.rng.randrange(0, 1024) if k < 0.9 else (-self.rng.randrange(1, 512)) & M64
                setup += [Unit(x, note='setup index') for x in mov_imm64(r, v)]
            elif role == 'tgt':
                setup.append(Unit(e_adr(r, 0), ('adr', ('U', ngroups_hint)), note='setup target'))
            elif role in ('t26', 't19', 't14'):
                reloc = (role, ('U', ngroups_hint))
            elif role == 'lit19':
                lits.append(self.rng.choice([self.rng.getrandbits(64), rnd_lane(self.rng, 64)]))
                reloc = ('lit19', ('LIT', len(lits) - 1))
        for r, role in t.fixed_roles.items():
            setup.append(Unit(e_adr(r, 0), ('adr', ('U', ngroups_hint)), note='setup target'))
        base = len(units)
        for n, u in enumerate(setup):
            if u.reloc: u.reloc = (u.reloc[0], ('U', base + len(setup) + 1 + self.rng.randrange(0, 6)))
            units.append(u)
        if reloc and reloc[0] != 'lit19':
            tgt = base + len(setup) + 1 + self.rng.randrange(0, 6)
            reloc = (reloc[0], ('U', tgt) if self.rng.random() < 0.9 else ('END',))
        units.append(Unit(w, reloc, dep=(len(units) - 1) if setup else None, note='', tmpl=t.name))
        if setup:
            for k in range(base + 1, len(units) - 1): units[k].dep = base
        return True

    def gen_case(self, seed):
        rng = self.rng = random.Random(seed)
        st = rnd_state(rng, self.cls)
        units, subs, lits = [], [], []
        forbid = {STATE_PTR}
        while len(units) < self.length:
            k = rng.random()
            if self.cls == 'branch' and k < 0.08:
                self.macro_call(units, subs, forbid)
            elif self.cls == 'branch' and k < 0.13:
                self.macro_loop(units, forbid)
            else:
                pool, wts = (self.t, self.weights)
                if self.cls == 'branch' and rng.random() < 0.55: pool, wts = self.int_t, None
                t = rng.choices(pool, weights=wts)[0]
                self.emit_insn(units, t, forbid, len(units), lits)
        fix_targets(units)
        c = Case(st, units, subs, lits, rng.getrandbits(64), cls=self.cls)
        c.entry_off = 4 * rng.randrange(0, 512) if rng.random() < 0.3 else 0
        c.sysflags = (1 if rng.random() < 0.5 else 0) | (2 if rng.random() < 0.5 else 0) \
            | (4 if rng.random() < 0.2 else 0) | rng.randrange(4) << 3 | (32 if rng.random() < 0.15 else 0)
        return c

    def int_units(self, n, forbid):
        units = []
        while len(units) < n:
            self.emit_insn(units, self.rng.choice(self.int_t), forbid, len(units), [])
        return units

    def macro_call(self, units, subs, forbid):
        k = len(subs)
        body = self.int_units(self.rng.randrange(1, 5), forbid | {30})
        if self.rng.random() < 0.5: body.append(Unit(e_ret(30), note='sub ret'))
        else:
            r = self.rng.choice([x for x in range(31) if x not in forbid | {30}])
            body += [Unit(0xAA1E03E0 | r, note='sub mov lr'), Unit(e_ret(r), note='sub ret Xn')]
        subs.append(body)
        if self.rng.random() < 0.6: units.append(Unit(e_bl(0), ('t26', ('SUB', k)), note='call'))
        else:
            r = self.rng.choice([x for x in range(31) if x not in forbid])
            units.append(Unit(e_adr(r, 0), ('adr', ('SUB', k)), note='call setup'))
            units.append(Unit(0xD63F0000 | r << 5, dep=len(units) - 1, note='blr call'))

    def macro_loop(self, units, forbid):
        ctr = 27 if 27 not in forbid else 26
        start = len(units)
        units.append(Unit(e_movz(ctr, self.rng.randrange(1, 6)), note='loop init'))
        top = len(units)
        inner = self.int_units(self.rng.randrange(1, 6), forbid | {ctr})
        for u in inner:
            if u.dep is None: u.dep = start
            else: u.dep += top
            if u.reloc and u.reloc[1][0] == 'U': u.reloc = (u.reloc[0], ('U', u.reloc[1][1] + top))
        units += inner
        units.append(Unit(e_subi(ctr, ctr, 1), dep=start, note='loop dec'))
        units.append(Unit(e_cbnz(ctr, 0), ('t19', ('U', top)), dep=len(units) - 1, note='loop back'))

def fix_targets(units):
    """Forward branch targets may only land on a unit with no dependency (the start of a group), so a
    jump never skips the ADR/MOV setup of an indirect branch or the counter init of a loop."""
    for i, u in enumerate(units):
        if not u.reloc or u.reloc[1][0] != 'U': continue
        j = u.reloc[1][1]
        if u.note.startswith('loop'): continue
        while j < len(units) and (units[j].dep is not None or j <= i): j += 1
        u.reloc = (u.reloc[0], ('U', j) if j < len(units) else ('END',))

_TC = {}
def _templates_cached(cls):
    if cls not in _TC: _TC[cls] = load_templates(cls)
    return _TC[cls]

# ---------------------------------------------------------------- running and comparing
def env_paths():
    work = os.environ.get('MACL_WORK', os.path.expanduser('~/macos27/eng'))
    qemu = os.environ.get('MACL_QEMU', os.path.join(work, 'qemu', 'build', 'qemu-aarch64'))
    runner = os.environ.get('MACL_DT_RUNNER', os.path.join(work, 'difftest', 'runner'))
    return work, qemu, runner

def build_runner():
    work, qemu, runner = env_paths()
    src = os.path.join(HERE, 'runner.c')
    if not os.path.exists(runner) or os.path.getmtime(runner) < os.path.getmtime(src):
        os.makedirs(os.path.dirname(runner), exist_ok=True)
        subprocess.check_call(['aarch64-linux-gnu-gcc', '-O2', '-static', '-fno-stack-protector', '-o', runner, src])
    return runner

def build_sysrunner():
    work, qemu, runner = env_paths()
    out = os.path.join(work, 'difftest', 'sysrunner.elf')
    srcs = [os.path.join(HERE, 'sys', f) for f in ('start.S', 'sysrunner.c', 'link.ld')]
    if not os.path.exists(out) or os.path.getmtime(out) < max(os.path.getmtime(f) for f in srcs):
        os.makedirs(os.path.dirname(out), exist_ok=True)
        subprocess.check_call(['aarch64-linux-gnu-gcc', '-O2', '-ffreestanding', '-nostdlib', '-mgeneral-regs-only',
                               '-fno-stack-protector', '-static', '-Wl,--build-id=none', '-Wl,--no-warn-rwx-segments',
                               '-T', srcs[2], srcs[0], srcs[1], '-o', out])
    return out

def run_mode(casefile, mode_env, arena_dir=None, stats=False, timeout=300):
    if SYS['on']: return run_mode_sys(casefile, mode_env, stats, max(timeout, 600) + SYS.get('idle', 0) // 200)
    work, qemu, runner = env_paths()
    env = dict(os.environ); env.update({'QEMU_PAUTH_FAST': '1'}); env.update(mode_env)
    for k in ('QEMU_MACL', 'QEMU_MACL_PRECISE_FLAGS', 'QEMU_MACL_STATS', 'QEMU_MACL_DEBUG'):
        if k not in mode_env: env.pop(k, None)
    if stats: env['QEMU_MACL_STATS'] = '1'; env['QEMU_MACL_DEBUG'] = '1'
    cpu = os.environ.get('MACL_DT_CPU', 'max')
    if mode_env and os.environ.get('MACL_DT_SELFTEST'): cpu = 'cortex-a57'  # injected divergence: proves detection
    cmd = [qemu, '-seed', '1', '-cpu', cpu, runner, casefile] + (['-a', arena_dir] if arena_dir else [])
    try:
        p = subprocess.run(cmd, env=env, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        return {}, 'TIMEOUT', (e.stdout or b'').decode(errors='replace')
    res = {}
    for line in p.stdout.decode(errors='replace').splitlines():
        parts = line.split()
        if len(parts) == len(FIELDS) + 1: res[int(parts[0])] = [int(x, 16) for x in parts[1:]]
    err = p.stderr.decode(errors='replace')
    status = 'ok' if p.returncode == 0 else 'exit %d' % p.returncode
    return res, status, err

def run_mode_sys(casefile, mode_env, stats=False, timeout=600):
    work, qemu, runner = env_paths()
    qsys = os.environ.get('MACL_QEMU_SYSTEM', os.path.join(os.path.dirname(qemu), 'qemu-system-aarch64'))
    elf = build_sysrunner()
    env = dict(os.environ); env.update({'QEMU_PAUTH_FAST': '1'}); env.update(mode_env)
    for k in ('QEMU_MACL', 'QEMU_MACL_PRECISE_FLAGS', 'QEMU_MACL_STATS', 'QEMU_MACL_DEBUG'):
        if k not in mode_env: env.pop(k, None)
    if stats: env['QEMU_MACL_STATS'] = '1'; env['QEMU_MACL_DEBUG'] = '1'
    cpu = os.environ.get('MACL_DT_CPU', 'max')
    if mode_env and os.environ.get('MACL_DT_SELFTEST'): cpu = 'cortex-a57'
    cmd = [qsys, '-M', 'virt,gic-version=3', '-cpu', cpu, '-smp', str(SYS.get('smp', 1)), '-m', '1G',
           '-display', 'none', '-monitor', 'none', '-serial', 'stdio', '-no-reboot', '-kernel', elf,
           '-device', 'loader,file=%s,addr=0x44000000,force-raw=on' % casefile]
    try:
        p = subprocess.run(cmd, env=env, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        return {}, 'TIMEOUT', (e.stdout or b'').decode(errors='replace')[-2000:]
    res = {}; out = p.stdout.decode(errors='replace')
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == len(FIELDS) + 1 and parts[0].isdigit(): res[int(parts[0])] = [int(x, 16) for x in parts[1:]]
    err = p.stderr.decode(errors='replace')
    ok = p.returncode == 0 and 'sysrunner: done' in out
    if not ok: err = out[-1500:] + err
    return res, 'ok' if ok else 'exit %d' % p.returncode, err

def diff_fields(ref, got, mode):
    d = []
    for i, (a, b) in enumerate(zip(ref, got)):
        if a == b: continue
        if FIELDS[i] == 'nzcv' and mode == 'macl' and ref[0] != 0: continue  # accepted imprecision at faults
        d.append((FIELDS[i], a, b))
    return d

def compare(casefile, n, modes=MODES, want_stats=False):
    """Returns (per-case list of mismatches [(mode, diffs)], errors, coverage string)."""
    results = {}; errors = []; cov = ''
    for name, env in modes:
        res, status, err = run_mode(casefile, env, stats=want_stats and name == 'macl')
        results[name] = res
        if status != 'ok': errors.append('%s: %s %s' % (name, status, err.strip()[-400:]))
        if want_stats and name == 'macl':
            m = re.search(r'coverage=([\d.]+%)', err)
            words = set()
            for mm in re.finditer(r'macl tb pc=([0-9a-f]+) n=(\d+)', err):
                pc = int(mm.group(1), 16)
                if code_base() <= pc < code_base() + n * SLOT: words.update(range(pc, pc + 4 * int(mm.group(2)), 4))
            body = set(BODY_ADDRS)
            cov = 'process %s, body %.1f%% of %d insns' % (m.group(1) if m else '?', 100.0 * len(words & body) / max(1, len(body)), len(body))
    bad = {}
    ref = results['tcg']
    for i in range(n):
        if i not in ref: bad.setdefault(i, []).append(('tcg', [('missing', 0, 0)])); continue
        for name, _ in modes[1:]:
            got = results[name].get(i)
            if got is None: bad.setdefault(i, []).append((name, [('missing', 0, 0)])); continue
            d = diff_fields(ref[i], got, name)
            if d: bad.setdefault(i, []).append((name, d))
    return bad, errors, cov, results

def disasm(words):
    with tempfile.TemporaryDirectory() as td:
        fn = os.path.join(td, 'c.bin'); open(fn, 'wb').write(struct.pack('<%dI' % len(words), *words))
        try:
            out = subprocess.run(['aarch64-linux-gnu-objdump', '-D', '-b', 'binary', '-m', 'aarch64', fn],
                                 capture_output=True, text=True).stdout
        except FileNotFoundError: return ['%08x' % w for w in words]
    lines = [l.split(':', 1)[1].strip() for l in out.splitlines() if re.match(r'\s+[0-9a-f]+:\s', l)]
    return [re.sub(r'\s+', ' ', l) for l in lines]

# ---------------------------------------------------------------- reduction
def mismatch_set(cases, td, tag):
    fn = os.path.join(td, tag + '.case'); write_casefile(fn, cases)
    bad, errors, _, res = compare(fn, len(cases))
    return bad, res

def state_from_result(r, st0):
    """Turn a runner output row into an input state."""
    vals = dict(zip(FIELDS, r))
    st = {'x': [vals['x%d' % i] for i in range(31)], 'sp': vals['sp'], 'nzcv': vals['nzcv'], 'fpcr': vals['fpcr'],
          'fpsr': vals['fpsr'], 'tpidr': vals['tpidr'],
          'v': [vals['v%d.lo' % i] | vals['v%d.hi' % i] << 64 for i in range(32)]}
    st['x'][STATE_PTR] = 0
    return st

def reduce_case(case, outdir, idx):
    """Find the first unit whose inclusion makes the prefix mismatch, then try it alone on the state
    TCG reaches just before it. Returns a report string and writes reproducer files."""
    td = tempfile.mkdtemp(prefix='macldt-red-')
    try:
        n = len(case.units)
        prefixes = [keep_units(case, range(k)) for k in range(n + 1)]
        bad, _ = mismatch_set(prefixes, td, 'prefix')
        first = next((k for k in range(n + 1) if k in bad), None)
        if first is None: return None, 'not reproducible in prefix form (flaky or layout-dependent)'
        if first == 0: return None, 'harness-level mismatch (empty body differs): prologue/epilogue code'
        culprit = first - 1
        # windows ending at the culprit (1..4 units, setup groups kept whole), run from TCG's state
        # (and arena) just before the window
        root = culprit
        while case.units[root].dep is not None: root = case.units[root].dep
        starts = sorted(set([culprit] + [max(0, culprit - k) for k in (1, 2, 3)] + [root]), reverse=True)
        for st0 in starts:
            pre = prefixes[st0]
            fn = os.path.join(td, 'pre.case'); write_casefile(fn, [pre])
            ad = os.path.join(td, 'arena'); os.makedirs(ad, exist_ok=True)
            if SYS['on']: break      # no arena dump from the bare-metal runner: report the prefix instead
            res, status, err = run_mode(fn, {}, arena_dir=ad)
            if 0 not in res or res[0][0] != 0: continue
            st = state_from_result(res[0], case.state)
            arena = open(os.path.join(ad, '0.arena'), 'rb').read()
            win = keep_units(case, range(st0, culprit + 1))
            for u in win.units:
                if u.dep is not None and u.dep >= len(win.units): u.dep = None
            brk = Unit(e_b(4), note='TB break: the window starts a new block')
            for u in win.units:
                if u.dep is not None: u.dep += 1
                if u.reloc and u.reloc[1][0] == 'U': u.reloc = (u.reloc[0], ('U', u.reloc[1][1] + 1))
            one = Case(st, [brk] + win.units, case.subs, case.lits, case.arena_seed, arena, case.cls)
            b1, r1 = mismatch_set([one], td, 'single')
            if 0 in b1:
                kind = ('single instruction' if len(win.units) == 1 else '%d-instruction window' % len(win.units)) + ' in its own TB'
                rep = fmt_report(one, b1[0], r1, kind)
                save_repro(one, outdir, idx, rep)
                return one, rep
        # context-dependent: greedy chunk removal from the failing prefix, keeping any reduction that
        # still mismatches in the same fields
        cur = keep_units(case, range(first))
        b0, _ = mismatch_set([cur], td, 'cur')
        sig0 = sigfields(b0.get(0, []))
        keep = list(range(len(cur.units)))
        chunk = max(1, len(keep) // 2)
        while chunk >= 1 and len(keep) > 1:
            cands = [keep[:s] + keep[s + chunk:] for s in range(0, len(keep), chunk)]
            cands = [k for k in cands if k]
            cs = [keep_units(cur, kk) for kk in cands]
            b, _ = mismatch_set(cs, td, 'dd')
            hit = next((i for i in range(len(cs)) if i in b and cs[i].units and sigfields(b[i]) == sig0), None)
            if hit is not None:
                keep = [k for k in cands[hit] if k in keep]
                keep = sorted(set(keep) & set(range(len(cur.units))))
                chunk = max(1, min(chunk, len(keep) // 2)); continue
            chunk //= 2
        red = keep_units(cur, keep)
        b, r = mismatch_set([red], td, 'final')
        rep = fmt_report(red, b.get(0, []), r, 'minimal sequence (context-dependent)')
        save_repro(red, outdir, idx, rep)
        return red, rep
    finally:
        shutil.rmtree(td, ignore_errors=True)

def sigfields(diffs):
    return tuple(sorted(set(f for m, d in diffs for f, _, _ in d)))

def fmt_report(case, diffs, res, kind):
    words = [u.word for u in case.units]
    dis = disasm(words)
    lines = ['%s, class %s:' % (kind, case.cls)]
    for u, d in zip(case.units, dis):
        lines.append('  %08x  %-40s %s' % (u.word, d, ('[' + (u.tmpl or u.note) + ']') if (u.tmpl or u.note) else ''))
    st = case.state
    lines.append('input: nzcv=%x fpcr=%x fpsr=%x sp=%x' % (st['nzcv'] >> 28, st['fpcr'], st['fpsr'], st['sp']))
    lines.append('  ' + ' '.join('x%d=%x' % (i, v) for i, v in enumerate(st['x']) if i != STATE_PTR))
    if case.cls in ('fp', 'simd', 'simd-fp', 'ldst'):
        lines.append('  ' + ' '.join('v%d=%032x' % (i, v) for i, v in enumerate(st['v'])))
    for mode, d in diffs:
        lines.append('%s differs from tcg:' % mode)
        for f, a, b in d: lines.append('  %-10s tcg=%x %s=%x' % (f, a, mode, b))
    return '\n'.join(lines)

def save_repro(case, outdir, idx, rep):
    os.makedirs(outdir, exist_ok=True)
    base = os.path.join(outdir, 'repro-%s-%d' % (case.cls, idx))
    json.dump(case.to_json(), open(base + '.json', 'w'))
    open(base + '.txt', 'w').write(rep + '\nreplay: macldt.py replay %s.json\n' % base)

# ---------------------------------------------------------------- commands
SYS_MAX_CASES = 1000

def merge_cov(covs):
    """Combine per-chunk 'process P%, body B% of N insns' strings: min process, insn-weighted body."""
    procs, num, den = [], 0.0, 0
    for cv in covs:
        m = re.match(r'process ([\d.]+)%, body ([\d.]+)% of (\d+) insns', cv)
        if not m: return cv
        procs.append(float(m.group(1))); num += float(m.group(2)) * int(m.group(3)); den += int(m.group(3))
    return 'process %.2f%%, body %.1f%% of %d insns' % (min(procs), num / max(1, den), den)

def cmd_run(a):
    build_runner()
    total_bad = 0
    os.makedirs(a.out, exist_ok=True)
    for cls in a.classes:
        t0 = time.time()
        tm = load_templates(cls)
        g = Gen(cls, random.Random(a.seed), a.len, tm)
        if a.system: SYS.update(on=True, g16=(a.system == '16k'), smp=a.smp, idle=a.idle, stress=a.stress, sa=a.sa)
        cases = [g.gen_case((a.seed << 20) ^ (zlib.crc32(cls.encode()) << 32) ^ i) for i in range(a.cases)]
        # the bare-metal runner holds at most ~1000 case slots (CODE_MAX / SLOT): run in chunks
        chunk = SYS_MAX_CASES if a.system else len(cases)
        bad, errors, faults, covs = {}, [], 0, []
        for c0 in range(0, len(cases), chunk):
            fn = os.path.join(a.out, cls + '.case'); write_casefile(fn, cases[c0:c0 + chunk])
            b, e, cv, res = compare(fn, len(cases[c0:c0 + chunk]), want_stats=True)
            bad.update({c0 + i: d for i, d in b.items()}); errors += e; covs.append(cv)
            faults += sum(1 for r in res['tcg'].values() if r[0] != 0)
        cov = covs[0] if len(covs) == 1 else merge_cov(covs)
        print('%s%s: %d cases, %d mismatches (tcg faults %d, tier coverage %s, %.0fs)' % (cls, (' [system %s%s]' % (a.system, (' smp%d' % a.smp) if a.smp != 1 else '')) if a.system else '', len(cases), len(bad), faults, cov, time.time() - t0))
        for e in errors: print('  error:', e)
        total_bad += len(bad) + len(errors)
        reduced = 0; seen = set()
        for i in sorted(bad):
            if a.no_reduce or reduced >= a.max_reduce: break
            if all(f == 'missing' for m, d in bad[i] for f, _, _ in d): continue   # run error, nothing to reduce
            one, rep = reduce_case(cases[i], a.out, i)
            key = (one.units[-1].tmpl if one and one.units else None, tuple(f for m, d in bad[i] for f, _, _ in d)) if one else rep
            if key in seen: continue
            seen.add(key); reduced += 1
            print('  --- case %d reduced ---' % i)
            print('\n'.join('  ' + l for l in rep.splitlines()))
    return 1 if total_bad else 0

def cmd_replay(a):
    build_runner()
    c = Case.from_json(json.load(open(a.file)))
    td = tempfile.mkdtemp(prefix='macldt-rep-')
    fn = os.path.join(td, 'r.case'); write_casefile(fn, [c])
    bad, errors, _, res = compare(fn, 1)
    print(fmt_report(c, bad.get(0, []), res, 'replay'))
    for e in errors: print('error:', e)
    shutil.rmtree(td)
    return 1 if bad or errors else 0

def cmd_check(a):
    for cls in a.classes or sorted(f[:-5] for f in os.listdir(TDIR) if f.endswith('.tmpl')):
        tm = load_templates(cls)
        g = Gen(cls, random.Random(1), 8, tm)
        bad = 0
        for t in tm:
            inst = g.instance(t, {STATE_PTR})
            if not inst: print('  %s: no valid instance (reject always true?)' % t.src); bad += 1; continue
            if a.verbose: print('  %-14s %08x %s' % (t.name, inst[0], disasm([inst[0]])[0]))
        print('%s: %d templates, %d broken' % (cls, len(tm), bad))

def main():
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest='cmd', required=True)
    r = sp.add_parser('run'); r.add_argument('classes', nargs='+'); r.add_argument('--cases', type=int, default=300)
    r.add_argument('--len', type=int, default=24); r.add_argument('--seed', type=int, default=1)
    r.add_argument('--out', default=os.path.join(os.environ.get('MACL_WORK', os.path.expanduser('~/macos27/eng')), 'difftest', 'out'))
    r.add_argument('--system', choices=['4k', '16k'], help='bare-metal -M virt runner with this granule')
    r.add_argument('--smp', type=int, default=1, help='system mode: vCPUs (2+ enables TCG CF_PARALLEL and the locked-atomic paths)')
    r.add_argument('--idle', type=int, default=0, help='system mode: self-checking WFI/spin timer idle phase of N iterations after the cases')
    r.add_argument('--stress', action='store_true', help='system mode, smp >= 2: the other vCPUs run the self-checking TLB remap/TLBI stress during the cases')
    r.add_argument('--sa', action='store_true', help='system mode: SCTLR_EL1.A = 1 (unaligned accesses take alignment faults)')
    r.add_argument('--no-reduce', action='store_true'); r.add_argument('--max-reduce', type=int, default=3)
    p = sp.add_parser('replay'); p.add_argument('file')
    c = sp.add_parser('check-templates'); c.add_argument('classes', nargs='*'); c.add_argument('-v', '--verbose', action='store_true')
    a = ap.parse_args()
    sys.exit({'run': cmd_run, 'replay': cmd_replay, 'check-templates': cmd_check}[a.cmd](a))

if __name__ == '__main__':
    main()
