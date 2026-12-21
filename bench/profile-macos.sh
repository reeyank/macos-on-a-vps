#!/usr/bin/env bash
# Host-time profile of a running macOS VM's QEMU process: perf record at 99 Hz on the QEMU pid, then bucket
# host samples by symbol/DSO (generated x86 code buffer vs named functions vs host kernel) and report
# per-vCPU-thread CPU and context-switch counts for the same window.
#   bench/profile-macos.sh OUTDIR [DUR=60]
# Finds the running qemu-system-aarch64 -name mac pid; does not start or stop anything.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?outdir}; DUR=${2:-60}; mkdir -p "$OUT"
PERF=${PERF:-/usr/lib/linux-tools-6.8.0-155/perf}
PID=$(pgrep -f "^[^ ]*/qemu-system-aarch64 -name mac " | head -1)
[ -n "$PID" ] || { echo "no QEMU running"; exit 1; }
echo "profiling pid $PID for $DUR s"
# thread snapshot before / after
thr() { for t in /proc/$PID/task/*; do
    awk -v id="${t##*/}" '{n=$2; sub(/^\(/,"",n); sub(/\).*/,"",n); printf "%s %s %d %d\n", id, n, $3, ($14+$15)}' "$t/stat" 2>/dev/null; done; }
snap() { for t in /proc/$PID/task/*; do
    id=${t##*/}; s=$(awk '{print $3}' "$t/stat" 2>/dev/null); cs=$(awk '/^voluntary_ctxt_switches/{print $2}' "$t/status" 2>/dev/null)
    nc=$(awk '/^nonvoluntary_ctxt_switches/{print $2}' "$t/status" 2>/dev/null); [ -n "$s" ] && echo "$id $s $cs $nc"; done; }
cp /proc/$PID/maps "$OUT/maps.txt" 2>/dev/null
thr > "$OUT/threads-before.txt"; snap > "$OUT/ctxwf-before.txt"
sudo "$PERF" record -F 99 -p "$PID" -o "$OUT/perf.data" -- sleep "$DUR" > "$OUT/perf-record.log" 2>&1
thr > "$OUT/threads-after.txt"; snap > "$OUT/ctxwf-after.txt"
python3 - "$OUT" "$PERF" <<'PY'
import collections, os, re, subprocess, sys
out, perf = sys.argv[1], sys.argv[2]
def run(*a): return subprocess.run(['sudo', perf] + list(a), capture_output=True, text=True).stdout
rep = run('report', '-i', out + '/perf.data', '--no-children', '-g', 'none', '--sort', 'dso,sym', '--stdio', '--percent-limit', '0.05')
rows = []
for l in rep.splitlines():
    m = re.match(r'\s*([\d.]+)%\s+(.*?)\s+\[(.)\]\s+(.*)', l)
    if m: rows.append((float(m.group(1)), m.group(2), m.group(3), m.group(4).strip()))
tot = sum(r[0] for r in rows) or 1.0
cats = collections.Counter(); other = collections.Counter(); named = []
B = [
 ('jit_generated', lambda d,s: d in ('[JIT]','[unknown]') or re.match(r'^[0-9a-fx]+$', s) or 'memfd' in d),
 ('macl_emitters', lambda d,s: re.search(r'macl_|a64_(int|ldst|fp|simd|sys|branch|pac)|x86_|x_e|target_arm_tcg_macl', s)),
 ('helpers_softfloat', lambda d,s: re.search(r'softfloat|float|helper_f|helper_gvec|gvec|neon_|do_vfp', s)),
 ('helpers_loadstore', lambda d,s: re.search(r'helper_(ld|st|le|be|atomic|exclusive)|probe_access|atomic_mmu|probe_write|probe_read', s)),
 ('tlb_ptw', lambda d,s: re.search(r'tlb_|ptw|get_phys_addr|regime_|mmu_|page_table|victim_', s)),
 ('tb_dispatch_exit', lambda d,s: re.search(r'tb_|lookup_tb|cpu_exec|cpu_tb_exec|jmp_cache|exit_|longjmp|siglongjmp|setjmp|code_gen_buffer', s)),
 ('qemu_mutex_futex_poll', lambda d,s: re.search(r'mutex|futex|cond_|sem_|qemu_event|poll|ppoll|epoll|nanosleep|clock_nanosleep|__lll|pthread', s)),
 ('timer_irq_exc', lambda d,s: re.search(r'arm_cpu_do_interrupt|gic|timer|qemu_clock|raise_exception|cpu_handle|interrupt', s)),
 ('lavapipe', lambda d,s: re.search(r'llvmpipe|lp_|lvp_|libvulkan_lvp|libLLVM|libgallium|reims', d + s)),
]
for p, dso, kind, sym in rows:
    if kind == 'k': cats['host_kernel'] += p; continue
    for name, f in B:
        if f(dso, sym): cats[name] += p; break
    else: cats['other_host'] += p; other[sym] += p
    named.append((p, dso, sym))
def ctxwf(path):
    d = {}
    for l in open(path):
        a = l.split()
        if len(a) >= 4: d[a[0]] = (a[1], int(a[2]), int(a[3]))
    return d
try:
    b, a = ctxwf(out + '/ctxwf-before.txt'), ctxwf(out + '/ctxwf-after.txt')
    names = {}
    for f in (out + '/threads-before.txt',):
        for l in open(f):
            x = l.split(None, 3)
            if len(x) >= 2: names[x[0]] = x[1]
    lines = ['', 'per-thread window: voluntary/nonvoluntary context switches, state at end']
    for tid in sorted(a, key=lambda t: -(a[t][1] + a[t][2] - (b.get(t, (0,0,0))[1] + b.get(t, (0,0,0))[2]))):
        if tid not in b: continue
        lines.append(f'  {tid:>7} {names.get(tid, "?"):<16} state={a[tid][0]} vol={a[tid][1]-b[tid][1]:>7} invol={a[tid][2]-b[tid][2]:>6}')
except Exception as e:
    lines = [f'(ctxwf failed: {e})']
txt = []
txt.append(f'# macOS engine host-time profile (perf record 99 Hz on QEMU pid, {os.path.getsize(out + "/perf.data")//1024} KiB perf.data)')
txt.append(f'# perf report total attributed {tot:.1f}%')
txt.append('## buckets (% of samples)')
for k, v in cats.most_common(): txt.append(f'  {k:<24} {100*v/tot:6.2f}%')
txt.append('## top 40 host symbols / DSOs')
for p, dso, sym in named[:40]: txt.append(f'  {100*p/tot:6.2f}%  {sym}  [{dso}]')
txt.append('## top other symbols: ' + ', '.join(f'{k} {100*v/tot:.2f}%' for k, v in other.most_common(15)))
txt += lines
open(out + '/profile-macos.txt', 'w').write('\n'.join(txt) + '\n')
print('\n'.join(txt))
PY
