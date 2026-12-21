#!/usr/bin/env python3
"""Find code that references a C string in a decompressed macOS arm64 kernel collection (MH_FILESET).
usage: kcxref.py KC STRING [--entry com.apple.kernel] [--before 64] [--after 160]
Prints each adrp+add xref inside the entry's __TEXT_EXEC with surrounding disassembly (capstone),
as file offset, VA and instruction bytes, so Ambrosia Kernel > Patch find/replace strings can be built."""
import argparse, struct, sys
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM

def fileset(buf):
    n = struct.unpack_from('<I', buf, 16)[0]; off = 32; out = {}
    for _ in range(n):
        cmd, size = struct.unpack_from('<II', buf, off)
        if cmd == 0x80000035:
            vm, fo, so = struct.unpack_from('<QQI', buf, off + 8)
            out[buf[off + so:buf.index(b'\0', off + so)].decode()] = (vm, fo)
        off += size
    return out

def segments(buf, fo):
    n = struct.unpack_from('<I', buf, fo + 16)[0]; o = fo + 32; segs = []
    for _ in range(n):
        cmd, size = struct.unpack_from('<II', buf, o)
        if cmd == 0x19:
            nm = buf[o + 8:o + 24].split(b'\0')[0].decode()
            vm, vs, f, fs = struct.unpack_from('<QQQQ', buf, o + 24)
            segs.append((nm, vm, vs, f, fs))
        o += size
    return segs

def main():
    a = argparse.ArgumentParser(); a.add_argument('kc'); a.add_argument('string')
    a.add_argument('--entry', default='com.apple.kernel'); a.add_argument('--before', type=int, default=64)
    a.add_argument('--after', type=int, default=160); o = a.parse_args()
    buf = open(o.kc, 'rb').read(); fs = fileset(buf)
    allsegs = []
    for name, (vm, fo) in fs.items():
        for s in segments(buf, fo): allsegs.append((name,) + s)
    def off2va(off):
        for e, nm, vm, vs, f, fsz in allsegs:
            if f <= off < f + fsz: return vm + off - f
    targets = []; i = buf.find(o.string.encode())
    while i >= 0:
        # walk back to the start of the C string
        j = i
        while j > 0 and buf[j - 1] != 0: j -= 1
        va = off2va(j)
        if va: targets.append(va)
        i = buf.find(o.string.encode(), i + 1)
    print('string VAs:', [hex(t) for t in targets])
    text = [s for s in segments(buf, fs[o.entry][1]) if s[0] == '__TEXT_EXEC'][0]
    _, tvm, tvs, tf, tfs = text
    md = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
    for k in range(0, tfs - 4, 4):
        w = struct.unpack_from('<I', buf, tf + k)[0]
        if (w & 0x9f000000) != 0x90000000: continue
        rd = w & 31; immlo = (w >> 29) & 3; immhi = (w >> 5) & 0x7ffff
        imm = ((immhi << 2) | immlo); imm = imm - (1 << 21) if imm & (1 << 20) else imm
        pc = tvm + k; page = (pc & ~0xfff) + (imm << 12)
        for d in range(1, 4):
            w2 = struct.unpack_from('<I', buf, tf + k + 4 * d)[0]
            if (w2 & 0xffc00000) == 0x91000000 and ((w2 >> 5) & 31) == rd:
                tva = page + ((w2 >> 10) & 0xfff)
                if tva in targets:
                    print(f'\n=== xref at VA {pc:#x} fileoff {tf + k:#x}')
                    s = tf + k - o.before * 4
                    for ins in md.disasm(buf[s:s + (o.before + o.after) * 4], tvm + (s - tf)):
                        fo_ = tf + (ins.address - tvm)
                        print(f'{fo_:#09x} {ins.address:#x}: {ins.bytes.hex()}  {ins.mnemonic} {ins.op_str}')
                break

if __name__ == '__main__':
    main()
