#!/usr/bin/env python3
"""Smoothness bench: boot-to-desktop, Calculator cold launch, and UI fps (window drag + Finder scroll)
for the reims vmapple macOS 27 guest on a GPU-less, KVM-less x86 host.

  bench.py NAME [--runs 3] [--ui-runs 1] [--gold DISK] [--env K=V ...] [--extra '-cpu max,pmu=off'] [--hz 60] [--cpus 4] [--res 1280x800]

Each run: reflink the golden disk (a skip-setup disk: autologin user mac, sshd on, ssh key in ~/.ssh), start
QEMU via reims-ctl, then:
  boot_s    QEMU start -> Dock and Finder running (ssh) and the screen holding still for 3 samples (time of the
            first frame of that still streak)
  launch_s  `open -a Calculator` over ssh -> the first frame of the screen's next still state
  ui (on the first --ui-runs runs): open a Finder window on /System/Library/Frameworks, then 10 s of window drag
            and 10 s of wheel scrolling; presents/s and frame-interval p50/p99 from reims-vgpu's pacing line
            (qom-set x-write-counts before and after each action)
Results: ~/macos27/bench/NAME/{run-N/, result.json}; prints the medians."""
import argparse, json, os, re, shutil, statistics, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run import qmp, dump, ev, threads, group, qpid, stop, ssh, VMDIR
from PIL import Image, ImageChops, ImageStat

OUT = os.path.expanduser('~/macos27/bench')
SNAP = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'scripts', 'snap', 'vmsnap.sh')
LOG = VMDIR + '/logs/qemu.log'

def small(path): return Image.open(path).convert('L').resize((160, 100))
def same(a, b): return a is not None and b is not None and a.tobytes() == b.tobytes()
def diff(a, b): return sum(abs(x - y) for x, y in zip(a.getdata(), b.getdata())) / (a.size[0] * a.size[1])

def ask():
    qmp({"execute": "qom-set", "arguments": {"path": "/machine/peripheral/gfx", "property": "x-write-counts", "value": True}})

def pacing_since(off):
    with open(LOG, errors='replace') as f:
        f.seek(off); txt = f.read()
    m = re.findall(r'reims-vgpu: pacing over ([\d.]+) s: presents ([\d.]+)/s, interval p50 ([\d.]+) ms p99 ([\d.]+) ms.*', txt)
    line = re.findall(r'reims-vgpu: pacing .*', txt)
    if not m: return {'raw': line[-1] if line else None}
    s, fps, p50, p99 = map(float, m[-1]); return {'span_s': s, 'fps': fps, 'p50_ms': p50, 'p99_ms': p99, 'raw': line[-1][:400]}

def measured(action, secs):
    ask(); time.sleep(2.2); off = os.path.getsize(LOG); ask_t = time.time()
    action(secs)
    ask(); time.sleep(1.0)
    return pacing_since(off)

def abs_ev(x, y, W, H):
    return [{"type": "abs", "data": {"axis": "x", "value": int(x * 32767 / W)}},
            {"type": "abs", "data": {"axis": "y", "value": int(y * 32767 / H)}}]

def bbox_of_change(a_path, b_path):
    a = Image.open(a_path).convert('L'); b = Image.open(b_path).convert('L')
    d = ImageChops.difference(a, b).point(lambda v: 255 if v > 40 else 0)
    return d.getbbox()

def settle(d, tag, max_s, period=1.0, ref=None):
    """Dump until the screen changed from ref (if given) and then held still twice; returns (t_first_of_final_state, path)."""
    t0 = time.time(); prev = None; prev_t = None; n = 0; changed = ref is None; i = 0
    while time.time() - t0 < max_s:
        i += 1; p = f'{d}/{tag}-{i:03d}.png'
        try: dump(p)
        except Exception: time.sleep(period); continue
        s = small(p); now = time.time()
        if not changed and diff(s, ref) > 1.0: changed = True
        if changed and same(s, prev): n += 1
        else: n = 0; prev_t = now
        prev = s
        if changed and n >= 2: return prev_t - t0, p
        time.sleep(period)
    return None, None

import threading
class Check(threading.Thread):
    def __init__(self, t0): super().__init__(daemon=True); self.t0 = t0; self.out = None; self.t = None
    def run(self):
        self.out = ssh('pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null && echo OK'); self.t = round(time.time() - self.t0, 1)

def one_run(o, k, do_ui):
    d = f'{OUT}/{o.name}/run-{k}'; os.makedirs(d, exist_ok=True); r = {}
    stop()
    if o.restore:
        t0 = time.time()
        subprocess.run([SNAP, 'restore', o.restore], stdout=open(d + '/start.log', 'w'), stderr=subprocess.STDOUT, check=True)
        r['restore_cmd_s'] = round(time.time() - t0, 1); pid = qpid(); W, H = map(int, o.res.split('x'))
    else:
        subprocess.run(['cp', '--reflink=always', o.gold, VMDIR + '/disk.img'], check=True)
        subprocess.run(['cp', '--reflink=always', o.aux or os.path.join(os.path.dirname(o.gold), 'aux.img'), VMDIR + '/aux.img'], check=True)
        subprocess.run(['reims-ctl', 'set', 'mac', '--refresh-rate', o.hz, '--cpus', o.cpus, '--resolution', o.res], check=True, stdout=subprocess.DEVNULL)
        W, H = map(int, o.res.split('x'))
        cmd = ['reims-ctl', 'start', 'mac', '--headless', '--env', 'REIMS_ALLOW_OLD_KERNEL=1'] + sum([['--env', e] for e in o.env], [])
        if o.extra: cmd += ['--extra-args', o.extra]
        subprocess.Popen(cmd, env=dict(os.environ, REIMS_ALLOW_OLD_KERNEL='1'), stdout=open(d + '/start.log', 'w'),
                         stderr=subprocess.STDOUT, start_new_session=True)
        while not qpid(): time.sleep(0.1)
        t0 = time.time()
        time.sleep(1.5); pid = qpid(); qmp({"execute": "human-monitor-command", "arguments": {"command-line": "hostfwd_add net0 tcp:127.0.0.1:10022-:22"}})
    procs = False; chk = None; prev = None; streak_t = None; n = 0; i = 0
    log = open(d + '/boot.tsv', 'w')
    while time.time() - t0 < o.max:
        time.sleep(2.0); i += 1; t = time.time() - t0; p = f'{d}/b{i:04d}.png'
        try: dump(p); s = small(p)
        except Exception: continue
        if same(s, prev): n += 1
        else: n = 0; streak_t = t
        prev = s
        if not procs and (chk is None or not chk.is_alive()):
            if chk is not None and chk.out is not None:
                if 'ssh_s' not in r: r['ssh_s'] = chk.t
                if 'OK' in chk.out: procs = True; r['dock_finder_s'] = chk.t
            if not procs: chk = Check(t0); chk.start()
        log.write(f'{t:.1f}\t{n}\t{json.dumps(group(threads(pid)))}\n'); log.flush()
        if procs and n >= 3 and ImageStat.Stat(s).mean[0] > 8:
            r['boot_s'] = round(streak_t, 1); r['cpu_at_desktop'] = group(threads(pid)); shutil.copy(p, d + '/desktop.png'); break
        if n == 0 and i > 3: [os.remove(x) for x in [f'{d}/b{i-3:04d}.png'] if os.path.exists(x)]
    if 'boot_s' not in r:
        r['error'] = 'no desktop'; stop(); return r
    ref = small(d + '/desktop.png')
    t1 = time.time(); ssh('open -a Calculator'); r['launch_cmd_s'] = round(time.time() - t1, 1)
    lt, lp = settle(d, 'calc', o.max_launch, 1.0, ref)
    if lt is not None: r['launch_s'] = round(lt, 1); shutil.copy(lp, d + '/calculator.png')
    if do_ui:
        ssh('pkill -x Calculator'); time.sleep(3)
        if o.settle:
            ts = time.time(); prev = group(threads(pid)).get('vcpu', 0)
            while time.time() - ts < o.settle:
                time.sleep(10); cur = group(threads(pid)).get('vcpu', 0); rate = (cur - prev) / 10; prev = cur
                if rate < 1.0: break
            r['settle_s'] = round(time.time() - ts, 1); r['settle_vcpu_cores'] = round(rate, 2)
        settle(d, 'q', 60, 1.0)
        dump(d + '/pre-finder.png'); time.sleep(1.5); dump(d + '/pre-finder.png')
        ssh('open /System/Library/Frameworks')
        ft, fp = settle(d, 'finder', 180, 1.0, small(d + '/pre-finder.png'))
        r['finder_open_s'] = ft
        bb = bbox_of_change(d + '/pre-finder.png', fp) if fp else None; r['finder_bbox'] = bb
        if bb:
            shutil.copy(fp, d + '/finder.png')
            x0, y0, x1, y1 = bb; tx, ty = (x0 + x1) / 2, y0 + 14
            def drag(secs):
                qmp(ev(abs_ev(tx, ty, W, H))); time.sleep(0.3)
                qmp(ev([{"type": "btn", "data": {"down": True, "button": "left"}}]))
                steps = int(secs / 0.05); t = time.time()
                for j in range(steps):
                    dx = 150 * (1 - abs((j % 80) - 40) / 40)
                    qmp(ev(abs_ev(tx + dx, ty + dx / 3, W, H)))
                    time.sleep(max(0, t + (j + 1) * 0.05 - time.time()))
                qmp(ev([{"type": "btn", "data": {"down": False, "button": "left"}}]))
            r['drag'] = measured(drag, 10)
            settle(d, 'd', 60, 1.0)
            dump(d + '/pre-scroll.png'); time.sleep(1.5); dump(d + '/pre-scroll.png')
            bb2 = bbox_of_change(d + '/pre-finder.png', d + '/pre-scroll.png') or bb
            cx, cy = (bb2[0] + bb2[2]) / 2, (bb2[1] + bb2[3]) / 2 + 40
            def scroll(secs):
                qmp(ev(abs_ev(cx, cy, W, H))); time.sleep(0.3); t = time.time(); j = 0
                while time.time() - t < secs:
                    b = 'wheel-down' if (j // 60) % 2 == 0 else 'wheel-up'
                    qmp(ev([{"type": "btn", "data": {"down": True, "button": b}}]), ev([{"type": "btn", "data": {"down": False, "button": b}}]))
                    j += 1; time.sleep(0.05)
            r['scroll'] = measured(scroll, 10)
            dump(d + '/after-ui.png')
            fps = [x['fps'] for x in (r.get('drag', {}), r.get('scroll', {})) if 'fps' in x]
            if fps: r['ui_fps'] = round(statistics.mean(fps), 1)
    r['cpu_final'] = group(threads(pid))
    stop(); json.dump(r, open(d + '/result.json', 'w'), indent=1)
    return r

def main():
    a = argparse.ArgumentParser(); a.add_argument('name'); a.add_argument('--runs', type=int, default=3); a.add_argument('--ui-runs', type=int, default=1)
    a.add_argument('--gold', default='/vmfs/gold/desk-v2.img'); a.add_argument('--aux', default='/vmfs/gold/aux-v2.img'); a.add_argument('--env', action='append', default=[])
    a.add_argument('--extra', default='-cpu max,pmu=off'); a.add_argument('--hz', default='60'); a.add_argument('--cpus', default='4')
    a.add_argument('--res', default='1280x800'); a.add_argument('--max', type=int, default=1500); a.add_argument('--max-launch', type=int, default=400); a.add_argument('--settle', type=int, default=0)
    a.add_argument('--restore', help='restore this vmsnap save instead of booting; boot_s is then restore-to-desktop')
    o = a.parse_args(); os.makedirs(f'{OUT}/{o.name}', exist_ok=True)
    runs = []
    for k in range(o.runs):
        r = one_run(o, k, k < o.ui_runs); runs.append(r)
        print(o.name, k, json.dumps({x: r.get(x) for x in ('boot_s', 'launch_s', 'ui_fps', 'ssh_s', 'error')}), flush=True)
    med = lambda key: statistics.median([r[key] for r in runs if r.get(key) is not None]) if any(r.get(key) is not None for r in runs) else None
    res = {'name': o.name, 'config': {k: getattr(o, k) for k in ('gold', 'aux', 'env', 'extra', 'hz', 'cpus', 'res', 'settle', 'restore')},
           'boot_s': med('boot_s'), 'launch_s': med('launch_s'), 'ui_fps': med('ui_fps'), 'runs': runs}
    json.dump(res, open(f'{OUT}/{o.name}/result.json', 'w'), indent=1)
    with open(f'{OUT}/summary.jsonl', 'a') as f: f.write(json.dumps({k: res[k] for k in ('name', 'config', 'boot_s', 'launch_s', 'ui_fps')}) + '\n')
    print('MEDIAN', json.dumps({k: res[k] for k in ('name', 'boot_s', 'launch_s', 'ui_fps')}))

if __name__ == '__main__':
    main()
