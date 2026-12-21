#!/usr/bin/env python3
"""Resume bench: a saved macOS desktop (snap/vmsnap.sh save NAME) brought back in a fresh QEMU process.

  resume.py TAG SAVE [--runs 3] [--warm] [--eager] [--no-calc]

Each run kills any VM, drops the host page cache (unless --warm: then the save's files may be cached),
and times from the restore command's start:
  running_s       QMP `cont` returned (vmsnap.sh restore exited)
  first_frame_s   first screendump whose menu bar differs from the restored frame (the guest drew a new
                  frame: the clock shows seconds, so a live WindowServer changes it every second)
  ssh_s           guest sshd answers a command
  calc_s          `open -a Calculator` (issued once ssh answers) -> its window drawn and still; calc_launch_s
                  is the same from the moment it was issued
--eager drops a file `eager` beside the memfd copies (DMTCP 0002 then loads them before the process runs,
as save-restore did); default is the lazy userfaultfd load. Results: ~/macos27/bench/TAG/{run-N/, result.json}."""
import argparse, json, os, statistics, subprocess, sys, threading, time, glob
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run import qmp, dump, ssh, qpid, threads, group, VMDIR
from PIL import Image
from PIL import ImageChops

BAR = 28  # menu bar height: it carries a seconds clock (so a new frame is visible at once after a restore)

def barless(path):
    """The screen below the menu bar, at full size."""
    im = Image.open(path).convert('L'); return im.crop((0, BAR, im.size[0], im.size[1]))

def changed_frac(a, b):
    """Fraction of the area whose pixels differ by more than 40 levels."""
    d = ImageChops.difference(a, b).point(lambda v: 255 if v > 40 else 0)
    h = d.histogram(); return h[255] / (d.size[0] * d.size[1])

OUT = os.path.expanduser('~/macos27/bench')
SNAP = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'scripts', 'snap', 'vmsnap.sh')
SNAPS = os.environ.get('SNAPS', '/vmfs/snaps')

def menubar(p):
    im = Image.open(p).convert('L'); return im.crop((0, 0, im.size[0], 28)).tobytes()

def one(o, k):
    d = f'{OUT}/{o.tag}/run-{k}'; os.makedirs(d, exist_ok=True); r = {}
    subprocess.run([SNAP, 'kill'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for f in glob.glob(f'{SNAPS}/{o.save}/ckpt_*_files/eager'): os.remove(f)
    if o.eager:
        for f in glob.glob(f'{SNAPS}/{o.save}/ckpt_*_files'): open(f + '/eager', 'w').close()
    for f in glob.glob(f'{SNAPS}/{o.save}/ckpt_*_files/lazy.log'): os.remove(f)
    if not o.warm:
        subprocess.run('sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null', shell=True)
    t0 = time.time()
    p = subprocess.Popen([SNAP, 'restore', o.save], stdout=open(d + '/restore.log', 'w'), stderr=subprocess.STDOUT)
    p.wait(); r['running_s'] = round(time.time() - t0, 2)
    if p.returncode != 0: r['error'] = 'restore failed'; return r
    ref = None; t_ssh = [None]
    def sshloop():
        while time.time() - t0 < o.max:
            if ssh('true', timeout=15) is not None: t_ssh[0] = time.time(); return
            time.sleep(0.3)
    th = threading.Thread(target=sshloop, daemon=True); th.start()
    i = 0
    while time.time() - t0 < o.max:
        i += 1; f = f'{d}/f{i:03d}.png'
        try: dump(f)
        except Exception: time.sleep(0.2); continue
        mb = menubar(f)
        if ref is None: ref = mb; os.rename(f, d + '/restored.png'); continue
        if mb != ref: r['first_frame_s'] = round(time.time() - t0, 2); os.rename(f, d + '/first-frame.png'); break
        os.remove(f); time.sleep(0.1)
    th.join(o.max)
    if t_ssh[0]: r['ssh_s'] = round(t_ssh[0] - t0, 2)
    if t_ssh[0] and not o.no_calc:
        # Calculator: `open -a Calculator` over ssh, then dump the screen until a region larger than a
        # Dock tile's (>= 1% of the area below the menu bar) has changed from the restored desktop and
        # holds still twice. The tile appearing in the Dock (about 0.2%) is not a window.
        dump(d + '/pre-calc.png'); ref = barless(d + '/pre-calc.png')
        t1 = time.time(); ssh('open -a Calculator')
        tc = time.time(); prev = None; prev_t = None; n = 0; i = 0; win = None
        while time.time() - tc < o.max:
            i += 1; f = f'{d}/calc-{i:03d}.png'
            try: dump(f)
            except Exception: time.sleep(0.3); continue
            im = barless(f); frac = changed_frac(im, ref); now = time.time() - tc
            if win is None and frac >= 0.01:
                win = now; r['calc_window_s'] = round(time.time() - t0, 2); r['calc_window_frac'] = round(frac, 4)
                os.rename(f, d + '/calc-window.png'); prev = None; continue
            if win is not None and prev is not None and changed_frac(im, prev) < 0.0005:
                n += 1
            else:
                n = 0; prev_t = now
            prev = im
            if n >= 2:
                t_still = tc + prev_t
                r['calc_launch_s'] = round(t_still - t1, 2)   # from `open` to the still window
                r['calc_s'] = round(t_still - t0, 2)          # from the restore command's start
                os.rename(f, d + '/calculator.png'); break
            time.sleep(0.3)
        for x in glob.glob(f'{d}/calc-[0-9]*.png'): os.remove(x)
        ssh('pkill -x Calculator')
    try: r['restore_line'] = open(d + '/restore.log').read().strip().splitlines()[-1]
    except Exception: pass
    for f in glob.glob(f'{SNAPS}/{o.save}/ckpt_*_files/lazy.log'): r['lazy'] = open(f).read().strip()
    pid = qpid()
    if pid: r['cpu'] = group(threads(pid))
    json.dump(r, open(d + '/result.json', 'w'), indent=1)
    return r

def main():
    a = argparse.ArgumentParser(); a.add_argument('tag'); a.add_argument('save'); a.add_argument('--runs', type=int, default=3)
    a.add_argument('--warm', action='store_true'); a.add_argument('--eager', action='store_true'); a.add_argument('--no-calc', action='store_true')
    a.add_argument('--max', type=int, default=300); a.add_argument('--keep', action='store_true', help='leave the last VM running')
    o = a.parse_args(); runs = []
    for k in range(o.runs):
        r = one(o, k); runs.append(r); print(o.tag, k, json.dumps(r), flush=True)
    if not o.keep: subprocess.run([SNAP, 'kill'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for f in glob.glob(f'{SNAPS}/{o.save}/ckpt_*_files/eager'): os.remove(f)   # leave the save in lazy mode
    keys = ('running_s', 'first_frame_s', 'ssh_s', 'calc_window_s', 'calc_launch_s', 'calc_s')
    med = {k: statistics.median([r[k] for r in runs if k in r]) for k in keys if any(k in r for r in runs)}
    res = {'tag': o.tag, 'save': o.save, 'eager': o.eager, 'warm': o.warm, 'median': med, 'runs': runs}
    os.makedirs(f'{OUT}/{o.tag}', exist_ok=True); json.dump(res, open(f'{OUT}/{o.tag}/result.json', 'w'), indent=1)
    print('MEDIAN', o.tag, json.dumps(med))

if __name__ == '__main__': main()
