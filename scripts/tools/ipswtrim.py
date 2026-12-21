"""ipswtrim.py IPSW: punch holes over the large members no VM (vma2) build identity uses.

The restore writes ~27 GB while it reads the 26 GB IPSW, which overflows a 65 GB disk. The zip's
local headers and central directory stay intact, so the IPSW still opens; the punched members
(other Macs' cryptexes and ramdisks, ~4.7 GB on 27.3) read as zeros and no VM restore reads them."""
import ctypes, os, plistlib, struct, sys, zipfile
FALLOC_FL_KEEP_SIZE, FALLOC_FL_PUNCH_HOLE = 1, 2
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
path = sys.argv[1]
z = zipfile.ZipFile(path)
m = plistlib.loads(z.read('BuildManifest.plist'))
keep = set()
for bi in m['BuildIdentities']:
    if 'vma' in bi['Info'].get('DeviceClass', '').lower():
        keep |= {v['Info']['Path'] for v in bi['Manifest'].values() if v.get('Info', {}).get('Path')}
if not keep: sys.exit('no vma build identity in the manifest; not trimming')
fd = os.open(path, os.O_RDWR); freed = 0
with open(path, 'rb') as f:
    for i in z.infolist():
        if i.compress_size < 50_000_000 or i.filename in keep or any(k.startswith(i.filename + '.') or i.filename.startswith(k) for k in keep):
            continue
        f.seek(i.header_offset); h = f.read(30)
        n, e = struct.unpack('<HH', h[26:30])
        start = i.header_offset + 30 + n + e
        if libc.fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, start, i.compress_size) != 0:
            sys.exit(f'fallocate: {os.strerror(ctypes.get_errno())}')
        freed += i.compress_size; print(f'punched {i.filename} {i.compress_size / 1e9:.2f} GB')
os.close(fd); print(f'freed {freed / 1e9:.2f} GB; kept {len(keep)} vma2 members')
