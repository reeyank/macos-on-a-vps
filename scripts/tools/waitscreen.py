"""waitscreen.py SOCK OUT.png MAX_S [MIN_BRIGHT] [MIN_KB]: screendump the reims head every 20 s until the frame is drawn.

Boot screens (black + Apple logo + progress bar) have <1% of pixels above luma 40; Setup Assistant
and the desktop have 60-85%. "Drawn" = the bright fraction is >= MIN_BRIGHT (default 0.5) and the PNG
is >= MIN_KB (default 0; the Golden Gate wallpaper makes ~1.3 MB, a bare menu bar ~100 KB) on two
consecutive frames. Exit 0 when drawn, 1 on timeout, printing seconds waited either way."""
import json, os, socket, sys, time
from PIL import Image
sock, out, mx = sys.argv[1], sys.argv[2], int(sys.argv[3])
min_bright = float(sys.argv[4]) if len(sys.argv) > 4 else 0.5
min_kb = int(sys.argv[5]) if len(sys.argv) > 5 else 0
def dump(path):
    s = socket.socket(socket.AF_UNIX); s.settimeout(60); s.connect(sock); f = s.makefile('rw')
    f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
    f.write(json.dumps({"execute": "screendump", "arguments": {"filename": path, "format": "png", "device": "gfx", "head": 0}}) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if 'return' in r or 'error' in r: break
    s.close(); return 'return' in r
def bright(path):
    h = Image.open(path).convert('L').histogram(); return sum(h[40:]) / sum(h)
t0 = time.time(); hits = 0; tmp = out + '.tmp.png'
while time.time() - t0 < mx:
    try:
        # the first screendump starts the device's asynchronous read-back and returns the previous frame
        dump(tmp); time.sleep(3)
        if dump(tmp) and os.path.exists(tmp):
            b, kb = bright(tmp), os.path.getsize(tmp) // 1024
            ok = b >= min_bright and kb >= min_kb
            hits = hits + 1 if ok else 0
            print(f'+{int(time.time() - t0)}s bright={b:.3f} png={kb}KB', flush=True)
            if hits >= 2:
                os.replace(tmp, out); print(f'drawn after {int(time.time() - t0)}s'); sys.exit(0)
    except (OSError, ValueError) as e:
        print(f'+{int(time.time() - t0)}s qmp: {e}', flush=True); hits = 0
    time.sleep(17)
print(f'not drawn in {mx}s'); sys.exit(1)
