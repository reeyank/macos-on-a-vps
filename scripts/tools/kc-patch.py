#!/usr/bin/env python3
"""Add Ambrosia "Kernel > Patch" find/replace entries to a reims VM's loader config cpio
(macOS 27.3 26C62 boot KC, kernelcache.release.vma2, md5 4d41f0939a9788d1c7a2ef1a7d762e34).
Applied in RAM at every boot by Ambrosia; nothing on the sealed disk changes.

  kc-patch.py verify KC [--sip-off] [--noslide]
  kc-patch.py merge  IN.cpio OUT.cpio [--kc KC] [--sip-off] [--noslide]

--sip-off  the speed-wall track's two csr_config entries: csr_config = 0x7f at init and
           ignore the DT lp-sip0 overwrite, so csrutil reports SIP disabled.
--noslide  pin the dyld shared cache slide to 0 (bench2 track): in shared_region_map_and_slide_2_np
           (bsd/vm/vm_unix.c) the kernel picks slide = (read_random() % max_slide) & ~0x3fff; the
           -disable_aslr boot-arg that zeroes it exists only on DEVELOPMENT/DEBUG kernels, and dyld
           never asks for slide 0 (opts.disableASLR = false), so on this RELEASE kernel nothing pins
           it. The entry replaces 'and w8,w8,#0xffffc000' after the udiv/msub with 'mov w8,wzr', so
           every boot maps the shared cache at its preferred address (slide 0) and an HLE table of
           unslid symbol addresses is valid on every boot. Site: VA 0xfffffe000a5cf040.
"""
import argparse, io, plistlib, struct, sys

SIP = [
    ('com.apple.kernel', 'ff1700f95486feb09f5a08b9', '5486feb0e80f8052885a08b9',
     'speed-wall SIP off: csr_config = 0x7f at init'),
    ('com.apple.kernel', 'a8835df8080140f9885a08b9', 'a8835df8080140f91f2003d5',
     'speed-wall SIP off: ignore DT lp-sip0 overwrite of csr_config'),
]
NOSLIDE = [
    # ldr w8,[sp,#0x2c]; udiv w9,w8,w25; msub w8,w9,w25,w8; and w8,w8,#0xffffc000  ->  ...; mov w8,wzr
    ('com.apple.kernel', 'e82f40b90909d91a28a1191b08451212', 'e82f40b90909d91a28a1191be8031f2a',
     'bench2 shared cache slide = 0'),
]

def entries(o):
    e = []
    if o.sip_off: e += SIP
    if o.noslide: e += NOSLIDE
    if not e: raise SystemExit('nothing selected (--sip-off and/or --noslide)')
    return e

def verify(buf, ents):
    ok = True
    for ident, f, r, c in ents:
        n = buf.count(bytes.fromhex(f)); good = n == 1
        ok &= good
        print('  [%s] %-50s find x%d in KC' % ('OK' if good else 'FAIL', c, n))
    return ok

def read_newc(b):
    files = []; i = 0
    while True:
        h = b[i:i + 110]; assert h[:6] == b'070701', 'not newc'
        fld = [int(h[6 + 8 * k:14 + 8 * k], 16) for k in range(13)]
        namesize, filesize, mode = fld[11], fld[6], fld[1]
        name = b[i + 110:i + 110 + namesize - 1].decode()
        i = (i + 110 + namesize + 3) & ~3
        data = b[i:i + filesize]; i = (i + filesize + 3) & ~3
        if name == 'TRAILER!!!': return files
        files.append((name, mode, data))

def write_newc(files):
    o = io.BytesIO(); ino = 1
    def ent(name, mode, data):
        nonlocal ino
        n = name.encode() + b'\0'
        hdr = '070701' + ''.join('%08X' % v for v in (ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(n), 0))
        o.write(hdr.encode() + n); o.write(b'\0' * ((-o.tell()) % 4))
        o.write(data); o.write(b'\0' * ((-o.tell()) % 4)); ino += 1
    for f in files: ent(*f)
    ent('TRAILER!!!', 0, b'')
    return o.getvalue()

def merge(cin, cout, ents):
    out = []; done = False
    for name, mode, data in read_newc(open(cin, 'rb').read()):
        if name == 'config.plist':
            cfg = plistlib.loads(data); k = cfg.setdefault('Kernel', {})
            k['Patch'] = list(k.get('Patch', [])) + [
                {'Identifier': i, 'Find': bytes.fromhex(f), 'Replace': bytes.fromhex(r), 'Count': 1,
                 'Enabled': True, 'Comment': c} for i, f, r, c in ents]
            data = plistlib.dumps(cfg, fmt=plistlib.FMT_XML); done = True
            print('config.plist: %d Kernel > Patch entries' % len(k['Patch']), file=sys.stderr)
        out.append((name, mode, data))
    if not done: raise SystemExit('no config.plist in ' + cin)
    open(cout, 'wb').write(write_newc(out))

if __name__ == '__main__':
    a = argparse.ArgumentParser(); a.add_argument('cmd', choices=['verify', 'merge']); a.add_argument('args', nargs='+')
    a.add_argument('--kc'); a.add_argument('--sip-off', action='store_true'); a.add_argument('--noslide', action='store_true')
    o = a.parse_args(); ents = entries(o)
    if o.cmd == 'verify':
        sys.exit(0 if verify(open(o.args[0], 'rb').read(), ents) else 1)
    if o.kc and not verify(open(o.kc, 'rb').read(), ents): raise SystemExit('find bytes not unique; aborting')
    merge(o.args[0], o.args[1], ents)
