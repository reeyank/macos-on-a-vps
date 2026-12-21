#!/usr/bin/env python3
"""Directed MO_ALIGN coverage for system mode: one case per memory-access form at an unaligned arena address
(0x20000007), compared TCG vs MACL at 4K/16K, smp 1/2, with SCTLR_EL1.A=0 and A=1.  Every form whose
alignment requirement differs between the tiers shows up as a mismatch; the forms that fault must report the
same ESR/FAR/ELR.  Usage: directed_align.py [--asm-only]"""
import os, sys, subprocess, tempfile, re, random
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import macldt as M

FORMS = [
    # plain loads/stores
    ('ldr_b', 'ldr w0, [x10]'), ('ldr_h', 'ldr w0, [x10]'), ('ldr_w', 'ldr w0, [x10]'), ('ldr_x', 'ldr x0, [x10]'),
    ('str_b', 'str w0, [x10]'), ('str_h', 'str w0, [x10]'), ('str_w', 'str w0, [x10]'), ('str_x', 'str x0, [x10]'),
    ('ldrsw', 'ldrsw x0, [x10]'), ('ldrsh', 'ldrsh x0, [x10]'), ('ldrsb', 'ldrsb x0, [x10]'),
    ('ldr_reg', 'ldr x0, [x10, x2]'), ('str_reg', 'str x0, [x10, x2]'), ('ldur', 'ldur x0, [x10, #1]'),
    ('stur', 'stur x0, [x10, #3]'), ('ldr_xtw', 'ldr x0, [x10, w2, uxtw]'),
    # pairs
    ('ldp_w', 'ldp w0, w1, [x10]'), ('ldp_x', 'ldp x0, x1, [x10]'), ('stp_w', 'stp w0, w1, [x10]'),
    ('stp_x', 'stp x0, x1, [x10]'), ('ldp_q', 'ldp q0, q1, [x10]'), ('stp_q', 'stp q0, q1, [x10]'),
    ('ldp_post', 'ldp x0, x1, [x10], #16'), ('stp_pre', 'stp x0, x1, [x10, #16]!'),
    ('ldpsw', 'ldpsw x0, x1, [x10]'),
    # vector single
    ('ldr_q', 'ldr q0, [x10]'), ('str_q', 'str q0, [x10]'), ('ldr_d', 'ldr d0, [x10]'), ('str_s', 'str s0, [x10]'),
    ('ldr_h_v', 'ldr h0, [x10]'), ('ldr_b_v', 'ldr b0, [x10]'), ('ld1_16b', 'ld1 {v0.16b}, [x10]'),
    ('st1_4s', 'st1 {v0.4s}, [x10]'), ('ld1_8h', 'ld1 {v0.8h}, [x10]'),
    # exclusives / ordered
    ('ldxr_b', 'ldxrb w0, [x10]'), ('ldxr_h', 'ldxrh w0, [x10]'), ('ldxr_w', 'ldxr w0, [x10]'), ('ldxr_x', 'ldxr x0, [x10]'),
    ('stxr_w', 'stxr w1, w0, [x10]'), ('stxr_x', 'stxr w1, x0, [x10]'),
    ('ldaxr_x', 'ldaxr x0, [x10]'), ('stlxr_x', 'stlxr w1, x0, [x10]'),
    ('ldxp_w', 'ldxp w0, w1, [x10]'), ('ldxp_x', 'ldxp x0, x1, [x10]'), ('ldaxp_x', 'ldaxp x0, x1, [x10]'),
    ('stxp_x', 'stxp w2, x0, x1, [x10]'), ('stlxp_x', 'stlxp w2, x0, x1, [x10]'),
    ('ldar_x', 'ldar x0, [x10]'), ('stlr_x', 'stlr x0, [x10]'), ('ldapr_x', 'ldapr x0, [x10]'),
    ('ldaprb', 'ldaprb w0, [x10]'), ('ldaprh', 'ldaprh w0, [x10]'), ('ldlar_x', 'ldlar x0, [x10]'),
    ('stllr_x', 'stllr x0, [x10]'),
    # LSE atomics
    ('cas_w', 'cas w0, w1, [x10]'), ('cas_x', 'cas x0, x1, [x10]'), ('casa_x', 'casa x0, x1, [x10]'),
    ('casl_x', 'casl x0, x1, [x10]'), ('casb', 'casb w0, w1, [x10]'), ('cash', 'cash w0, w1, [x10]'),
    ('swp_x', 'swp x0, x1, [x10]'), ('swpa_w', 'swpa w0, w1, [x10]'),
    ('ldadd_x', 'ldadd x0, x1, [x10]'), ('ldadda_w', 'ldadda w0, w1, [x10]'),
    ('ldclr_x', 'ldclr x0, x1, [x10]'), ('ldsetal_x', 'ldsetal x0, x1, [x10]'),
    ('ldeoral_x', 'ldeoral x0, x1, [x10]'), ('ldsmax_x', 'ldsmax x0, x1, [x10]'),
    ('ldumin_x', 'ldumin x0, x1, [x10]'), ('ldaddb', 'ldaddb w0, w1, [x10]'), ('ldaddh', 'ldaddh w0, w1, [x10]'),
    # prefetch and cache
    ('prfm', 'prfm pldl1keep, [x10]'), ('prfum', 'prfum pldl1keep, [x10, #1]'),
    ('dc_zva', 'dc zva, x10'), ('dc_cvac', 'dc cvac, x10'), ('ic_ivau', 'ic ivau, x10'),
]

def assemble():
    src = '    .arch armv8.7-a\n    .text\n'
    for name, insn in FORMS:
        src += 'movz x10, #7\n    movk x10, #0x2000, lsl #16\n    %s\n    nop\n' % insn
    with tempfile.TemporaryDirectory() as td:
        s = os.path.join(td, 'a.s'); o = os.path.join(td, 'a.o')
        open(s, 'w').write(src)
        subprocess.check_call(['aarch64-linux-gnu-gcc', '-c', s, '-o', o])
        out = subprocess.check_output(['aarch64-linux-gnu-objdump', '-d', o], text=True)
        words = [int(m.group(1), 16) for m in re.finditer(r'^\s+[0-9a-f]+:\s+([0-9a-f]{8})\s', out, re.M)]
    assert len(words) == 4 * len(FORMS), (len(words), len(FORMS))
    return [words[4 * i + 2] for i in range(len(FORMS))], words[0], words[1]

def main():
    enc, movz, movk = assemble()
    tm = M.load_templates('ldst'); g = M.Gen('ldst', random.Random(1), 8, tm)
    base = g.gen_case(1).state
    cases = []
    for i, (name, insn) in enumerate(FORMS):
        st = dict(base); st['x'] = list(base['x']); st['v'] = list(base['v'])
        st['x'] = [0x1000 + i] * 31
        cases.append(M.Case(st, [M.Unit(movz, None, None, name, None), M.Unit(movk, None, None, name, None),
                                 M.Unit(enc[i], None, None, name, None)], [], [], 12345 + i, None, 'align'))
    fails = 0
    for g16 in (False, True):
        for smp in (1, 2):
            for sa in (False, True):
                M.SYS.update(on=True, g16=g16, smp=smp, sa=sa, idle=0, stress=False)
                fn = '/tmp/directed_align.case'; M.write_casefile(fn, cases)
                bad, errors, cov, res = M.compare(fn, len(cases))
                print('%s smp%d A=%d: %d mismatches, errors %d' % ('16k' if g16 else '4k', smp, sa, len(bad), len(errors)))
                for e in errors: print('  error:', e[:200])
                for i in sorted(bad):
                    fails += 1
                    if fails <= 40:
                        print('  MISMATCH %-10s %-28s %s' % (FORMS[i][0], FORMS[i][1],
                              ', '.join('%s: %s' % (m, [f for f, a, b in dd]) for m, dd in bad[i])))
                if not sa and smp == 2:
                    nf = sum(1 for r in res['tcg'].values() if r[0] != 0)
                    print('  A=0 smp2: %d/%d forms take a fault in TCG' % (nf, len(cases)))
    return 1 if fails else 0

if __name__ == '__main__':
    sys.exit(main())
