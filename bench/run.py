#!/usr/bin/env python3
"""Timed headless boot of the reims vmapple VM: hello-screen time, per-thread CPU split, presents.
run.py NAME [--env K=V ...] [--set ARG ...] [--until hello|lang] [--max S] [--perf START:DUR]"""
import argparse, json, os, re, socket, subprocess, sys, time, glob
from PIL import Image, ImageStat
VMDIR = '/vmfs/vms/mac'; SOCK = VMDIR + '/qmp.sock'; GOLD = '/vmfs/gold/disk.img'
OUT = os.path.expanduser('~/macos27/runs')
CARD = lambda W, H: (int(W * 240 / 1280), int(H * 100 / 800), int(W * 1040 / 1280), int(H * 700 / 800))

def qmp(*cmds):
    s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(SOCK); f = s.makefile('rw')
    f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
    out = []
    for c in cmds:
        f.write(json.dumps(c) + "\n"); f.flush()
        while True:
            r = json.loads(f.readline())
            if 'return' in r or 'error' in r: out.append(r); break
    s.close(); return out

def dump(path):
    return qmp({"execute": "screendump", "arguments": {"filename": path, "format": "png", "device": "gfx", "head": 0}})

def ev(events): return {"execute": "input-send-event", "arguments": {"events": events}}
def click(x, y, W, H):
    qmp(ev([{"type": "abs", "data": {"axis": "x", "value": int(x * 32767 / W)}},
            {"type": "abs", "data": {"axis": "y", "value": int(y * 32767 / H)}}])); time.sleep(0.3)
    qmp(ev([{"type": "btn", "data": {"down": True, "button": "left"}}])); time.sleep(0.15)
    qmp(ev([{"type": "btn", "data": {"down": False, "button": "left"}}]))

def ssh(cmd, timeout=25):
    try:
        r = subprocess.run(['ssh', '-p', '10022', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
                            '-o', 'ConnectTimeout=8', '-o', 'LogLevel=ERROR', 'mac@127.0.0.1', cmd], capture_output=True, text=True, timeout=timeout)
        return r.stdout if r.returncode == 0 else ('' if r.returncode == 1 else None)
    except Exception: return None

def threads(pid):
    hz = os.sysconf('SC_CLK_TCK'); d = {}
    for t in glob.glob(f'/proc/{pid}/task/*'):
        try:
            comm = open(t + '/comm').read().strip(); st = open(t + '/stat').read().rsplit(')', 1)[1].split()
            d[t.rsplit('/', 1)[1] + ':' + comm] = (int(st[11]) + int(st[12])) / hz
        except OSError: pass
    return d

def group(d):
    g = {}
    for k, v in d.items():
        c = k.split(':', 1)[1]
        key = 'vcpu' if 'TCG' in c or c.startswith('CPU ') else 'llvmpipe' if c.startswith('llvmpipe') or c.startswith('lp') else 'other'
        g[key] = g.get(key, 0) + v
    return {k: round(v, 1) for k, v in g.items()}

def presents():
    try: L = open(VMDIR + '/logs/qemu.log', errors='replace').read()
    except OSError: return None
    m = re.findall(r'rt-presents[^0-9]*(\d+)', L); return int(m[-1]) if m else None

def qpid():
    for p in os.listdir('/proc'):
        if p.isdigit():
            try:
                c = open(f'/proc/{p}/comm').read()
                if c.startswith('qemu-system') or c.startswith('DMTCP:qemu'): return int(p)
            except OSError: pass

def stop():
    p = qpid()
    if p:
        try: qmp({"execute": "quit"})
        except Exception: os.kill(p, 9)
        for _ in range(30):
            if not qpid(): break
            time.sleep(1)

def main():
    a = argparse.ArgumentParser(); a.add_argument('name'); a.add_argument('--env', action='append', default=[])
    a.add_argument('--set', action='append', default=[]); a.add_argument('--hz', default='60'); a.add_argument('--gold', default=GOLD); a.add_argument('--cpus'); a.add_argument('--until', default='hello')
    a.add_argument('--max', type=int, default=1500); a.add_argument('--perf'); a.add_argument('--res', default='1280x800')
    a.add_argument('--nogold', action='store_true'); a.add_argument('--keep', action='store_true'); a.add_argument('--attach', action='store_true')
    o = a.parse_args(); W, H = map(int, o.res.split('x'))
    d = f'{OUT}/{o.name}'; os.makedirs(d, exist_ok=True); log = open(d + '/log.tsv', 'w')
    if not o.attach: stop()
    if not o.attach and not o.nogold: subprocess.run(['cp', '--reflink=always', o.gold, VMDIR + '/disk.img'], check=True); subprocess.run(['cp', '--reflink=always', '/vmfs/gold/aux.img', VMDIR + '/aux.img'], check=True)
    if not o.attach:
        subprocess.run(['reims-ctl', 'set', 'mac', '--refresh-rate', o.hz, '--cpus', o.cpus or '4', '--resolution', o.res], check=True, stdout=subprocess.DEVNULL)
    for s in o.set: subprocess.run(['reims-ctl', 'set', 'mac'] + s.split(), check=True)
    if not o.attach:
        try: os.rename(VMDIR + '/logs/qemu.log', d + '/prev-qemu.log')
        except OSError: pass
    cmd = ['reims-ctl', 'start', 'mac', '--headless', '--env', 'REIMS_ALLOW_OLD_KERNEL=1'] + sum([['--env', e] for e in o.env], [])
    env = dict(os.environ, REIMS_ALLOW_OLD_KERNEL='1')
    if not o.attach: subprocess.Popen(cmd, env=env, stdout=open(d + '/start.log', 'w'), stderr=subprocess.STDOUT, start_new_session=True)
    while not qpid(): time.sleep(0.2)
    pid = qpid(); t0 = time.time()
    if o.attach: t0 = time.time() - int(subprocess.check_output(['ps', '-o', 'etimes=', '-p', str(pid)]))
    open(d + '/cmdline', 'w').write(open(f'/proc/{pid}/cmdline').read().replace('\0', ' '))
    res = {'name': o.name, 'env': o.env, 'set': o.set, 'hz': o.hz, 'res': o.res, 'cpus': o.cpus or '4'}; phase = 'boot'; tclick = None; perfp = None; i = 0
    if o.perf: ps, pd = map(int, o.perf.split(':'))
    if o.until == 'desktop':
        phase = 'desk'; time.sleep(1.5)
        try: qmp({"execute": "human-monitor-command", "arguments": {"command-line": "hostfwd_add net0 tcp:127.0.0.1:10022-:22"}})
        except Exception as e: print('hostfwd', e)
    ssh_ok = False; prevh = None; stable = 0; tlaunch = None; procs_ok = False
    while time.time() - t0 < o.max:
        time.sleep(2.5); i += 1; t = time.time() - t0
        if o.perf and perfp is None and t >= ps:
            perfp = subprocess.Popen(['sudo', 'perf', 'record', '-F', '199', '-g', '-p', str(pid), '-o', d + '/perf.data', '--', 'sleep', str(pd)],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        f = f'{d}/s{i:04d}.png'
        try: dump(f)
        except Exception as e: print('dump err', e); continue
        try: im = Image.open(f).convert('L'); m = ImageStat.Stat(im).mean[0]
        except Exception: m = -1
        th = group(threads(pid)); p = presents()
        log.write(f'{t:.1f}\t{phase}\t{m:.1f}\t{p}\t{json.dumps(th)}\n'); log.flush()
        if i % 4 and (m < 2 or phase == 'cont'): os.remove(f)
        if phase in ('desk', 'app'):
            h = im.resize((160, 100)).tobytes(); stable = stable + 1 if h == prevh else 0; prevh = h
            if phase == 'desk' and i % 3 == 0 and not procs_ok:
                r = ssh('pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null && echo OK')
                if r is not None and not ssh_ok:
                    ssh_ok = True; res['ssh_s'] = round(t, 1); res['cpu_at_ssh'] = th; print(f'{o.name}: ssh at {t:.1f}s', flush=True)
                if r and 'OK' in r:
                    procs_ok = True; res['dock_finder_s'] = round(t, 1); print(f'{o.name}: Dock+Finder at {t:.1f}s', flush=True)
            if phase == 'desk' and procs_ok and stable >= 3:
                res['desktop_s'] = round(t, 1); res['cpu_at_desktop'] = th; res['presents_at_desktop'] = p
                print(f'{o.name}: desktop drawn+stable at {t:.1f}s cpu={th}', flush=True)
                import shutil; shutil.copy(f, d + '/desktop.png')
                ref = im.resize((160, 100)); ssh('open -a Calculator'); tlaunch = time.time() - t0; phase = 'app'; stable = 0
            elif phase == 'app':
                diff = sum(abs(x - y) for x, y in zip(im.resize((160, 100)).getdata(), ref.getdata())) / 16000
                if diff > 2 and stable >= 2:
                    res['app_s'] = round(t - tlaunch, 1); res['cpu_at_app'] = th
                    import shutil; shutil.copy(f, d + '/app.png')
                    print(f'{o.name}: Calculator drawn {t - tlaunch:.1f}s after open', flush=True); break
            continue
        if phase == 'boot' and m > 50:
            res['hello_s'] = round(t, 1); res['cpu_at_hello'] = th; res['presents_at_hello'] = p
            print(f'{o.name}: hello at {t:.1f}s cpu={th} presents={p}', flush=True)
            if o.until == 'hello': break
            time.sleep(8); click(W / 2, H * 682 / 800, W, H); tclick = time.time() - t0; phase = 'lang'; ref = im.resize((160, 100))
        elif phase == 'lang':
            # language page: dominated by a white list; detect big structural change vs the hello frame
            sm = im.resize((160, 100)); diff = sum(abs(x - y) for x, y in zip(sm.getdata(), ref.getdata())) / 16000
            if diff > 60 and m > 150:
                res['lang_s'] = round(t - tclick, 1); res['cpu_at_lang'] = th; res['presents_at_lang'] = p
                print(f'{o.name}: language page {t - tclick:.1f}s after click cpu={th}', flush=True)
                if o.until == 'lang': break
                time.sleep(15); dump(f'{d}/lang-ref.png'); time.sleep(3); dump(f'{d}/lang-ref.png')
                lref = Image.open(f'{d}/lang-ref.png').convert('L').crop(CARD(W, H)).resize((200, 150))
                click(W * 1005 / 1280, H * 670 / 800, W, H); tcont = time.time() - t0; phase = 'cont'; res['cpu_at_cont_click'] = th
        elif phase == 'cont':
            sm = im.crop(CARD(W, H)).resize((200, 150)); diff = sum(abs(x - y) for x, y in zip(sm.getdata(), lref.getdata())) / 30000
            log.write(f'#diff {diff:.2f}\n')
            if diff > 8:
                res['cont_s'] = round(t - tcont, 1); res['cpu_at_cont'] = th; res['presents_at_cont'] = p
                print(f'{o.name}: next page {t - tcont:.1f}s after Continue cpu={th}', flush=True); break
    res['final_cpu_threads'] = threads(pid)
    if perfp: perfp.wait()
    json.dump(res, open(d + '/result.json', 'w'), indent=1)
    if not o.keep: stop()
    print(json.dumps({k: v for k, v in res.items() if k != 'final_cpu_threads'}))
if __name__ == "__main__":
    main()
