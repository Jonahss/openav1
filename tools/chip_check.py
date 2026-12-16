#!/usr/bin/env python3
"""chip_check.py <ref> [--base REF] [--modules a,b] [--name-prefix P] [--tol 0.01] [--out FILE]

The chip clock as a merge check (K60-189, WF-49; rule of 2026-12-05: every changed module gets a block-level
Nangate45 synthesis before it goes on `next`). For the RTL modules <ref> changes against --base (default: the merge
base of main and <ref>):
  1. the modules: every `module` declared in an rtl/*.sv file the change touches (or --modules). Packages are listed,
     not synthesised (their users are not followed). A file that is not among the decoder's sources
     (`fpga/u200/build.sh --sources`: a bench top such as coef_top) is listed, not synthesised: bin/chip_synth.sh
     reads that list and cannot elaborate it (K60-201: the check of a change to coef_top.sv aborted on it). dec_top / dec_host / tile_engines are the whole decoder's
     business (one whole-decoder run a batch: tools/chip_scoreboard.py) and are listed, not run;
  2. each module on both sides, as its own top at its default parameters, with `bin/chip_synth.sh <module> --lib
     nangate45` (1 ns target, repair_timing) in a detached checkout of that side, through ramq (label chip-synth).
     A side whose rtl/ tree was synthesised before is read from the record (~/chip/check/blocks.tsv: module, the
     git tree id of rtl/, figures) instead of run again;
  3. the figures: needed ns = 1 ns less the worst setup slack (every endpoint, ports included: as docs/chip-memories.md
     reads a block), the register-to-register needed ns, NAND2-equivalents (tools/chip_figures.py's total) and
     flip-flops;
  4. the verdict per module: SLOWER when the needed ns grew by more than --tol (default 1 %), FASTER when it fell by
     more, SAME otherwise; BIGGER when the NAND2-eq grew by more than 5 %.
Prints a table and, last, `CHIP_CHECK <ref sha>: N modules, K slower[: names]` (or `CHIP_CHECK_ABORT <why>`), also
written to --out (default ~/chip/check/<sha>.txt). Exit 0 when nothing is slower, 3 when something is, 1 on an abort.
The block's figure is at its default parameters, which differ from the decoder's for some blocks (docs/chip-layout.md
lists them): good for before / after, not for the decoder's clock."""
import argparse
import datetime
import fcntl
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHK = os.path.expanduser('~/chip/check')
REC = os.path.join(CHK, 'blocks.tsv')
FIELDS = ['module', 'rtl_tree', 'commit', 'lib', 'needed_ns', 'r2r_ns', 'nand2_k', 'ff', 'run', 'written']
WHOLE = {'dec_top', 'dec_host', 'tile_engines'}
# ramq reservations (GB) from the k185 block runs (ramq ledger, 2026-12-06: yosys peaks; OpenROAD runs in docker
# outside ramq's accounting and is counted into these): the default, then the large blocks
GB = {'recon_top': 50, 'itx2d': 30, 'cdef_stream': 24, 'mc_filt': 16, 'tile_syntax': 16, 'ipred': 16,
      'lr_stream': 16, 'lf_stream': 12}
out_lines = []


def say(s):
    print(s, flush=True)
    out_lines.append(s)


def git(*a, cwd=ROOT):
    return subprocess.run(['git', *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def abort(why):
    say(f"CHIP_CHECK_ABORT {why}")
    finish(1)


def finish(rc):
    if ARGS.out:
        os.makedirs(os.path.dirname(ARGS.out), exist_ok=True)
        open(ARGS.out, 'w').write('\n'.join(out_lines) + '\n')
    sys.exit(rc)


def modules_in(commit, path):
    try:
        src = git('show', f'{commit}:{path}')
    except subprocess.CalledProcessError:
        return [], []
    src = re.sub(r'//[^\n]*', '', src)
    return re.findall(r'^\s*module\s+(?:automatic\s+)?(\w+)', src, re.M), re.findall(r'^\s*package\s+(\w+)', src, re.M)


def record():
    rec = {}
    if os.path.exists(REC):
        for line in open(REC):
            p = line.rstrip('\n').split('\t')
            if p[0] == 'module' or len(p) != len(FIELDS):
                continue
            r = dict(zip(FIELDS, p))
            rec[(r['module'], r['rtl_tree'], r['lib'])] = r
    return rec


def figures(run):
    """needed ns (all endpoints), register-to-register needed ns, NAND2-eq (k), flip-flops of one chip_synth run"""
    cfg = open(os.path.join(run, 'config.txt')).readline().split()
    cfg = dict(zip(cfg[0::2], cfg[1::2]))
    period = int(cfg['clock_ps']) / 1000.0
    s = open(os.path.join(run, 'sta_summary.txt')).read()
    m = re.search(r'wns_ns (-?[0-9.]+)', s)
    if not m:
        raise ValueError(f"{run}/sta_summary.txt: no wns_ns line")
    needed = period - float(m.group(1))
    r2r = None
    for line in open(os.path.join(run, 'sta_reg2reg.txt')):
        m2 = re.match(r'\s*(-?[0-9.]+)\s+slack', line)
        if m2:
            r2r = period - float(m2.group(1))
    p = subprocess.run([sys.executable, os.path.join(ROOT, 'tools', 'chip_figures.py'), run, '--depth', '0'],
                       capture_output=True, text=True)
    m3 = re.search(r'total: logic \d+ um2 = ([0-9.]+) M NAND2-eq, (\d+) flip-flops', p.stdout)
    if p.returncode or not m3:
        raise ValueError(f"tools/chip_figures.py {run}: no total line (rc {p.returncode})")
    return needed, r2r, float(m3.group(1)) * 1e3, int(m3.group(2))


def checkout(commit):
    """a detached checkout of <commit> with THIS checkout's flow (bin/chip_synth.sh, synth/chip/) laid over it, so
    that both sides are synthesised by the same flow; the side's own fpga/u200/build.sh --sources lists its files"""
    wt = os.path.join(CHK, f'wt-{commit}')
    if not os.path.exists(os.path.join(wt, '.git')):
        git('worktree', 'add', '-q', '--detach', wt, commit)
    if '--sources' not in open(os.path.join(wt, 'fpga', 'u200', 'build.sh')).read():
        abort(f"{commit}: its fpga/u200/build.sh has no --sources (older than 53f3035): bin/chip_synth.sh cannot list its files")
    shutil.copy2(os.path.join(ROOT, 'bin', 'chip_synth.sh'), os.path.join(wt, 'bin', 'chip_synth.sh'))
    shutil.copytree(os.path.join(ROOT, 'synth', 'chip'), os.path.join(wt, 'synth', 'chip'), dirs_exist_ok=True)
    return wt


def main():
    global ARGS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('ref'); ap.add_argument('--base'); ap.add_argument('--modules')
    ap.add_argument('--name-prefix', default='cc-', help='ramq job names start with this (a fork uses its own)')
    ap.add_argument('--tol', type=float, default=0.01); ap.add_argument('--out')
    ap.add_argument('--lib', default='nangate45')
    ARGS = a = ap.parse_args()
    try:
        sha = git('rev-parse', '--short=7', a.ref + '^{commit}')
        base = git('rev-parse', '--short=7', (a.base or git('merge-base', 'main', a.ref)) + '^{commit}')
    except subprocess.CalledProcessError as e:
        a.out = a.out or os.path.join(CHK, f'{a.ref.replace("/", "_")}.txt')
        abort(f"cannot resolve {a.ref} / {a.base or 'merge-base with main'}: {e.stderr.strip()}")
    a.out = a.out or os.path.join(CHK, f'{sha}.txt')
    os.makedirs(CHK, exist_ok=True)
    # one check at a time: two checks share the base checkout (wt-<base>, removed at the end) and the ramq job names
    # of the base side, so `batch.sh add a b` would have the first to finish pull the checkout from under the other
    lock = open(os.path.join(CHK, ".lock"), "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    say(f"chip check of {a.ref} ({sha}) against {base}, {a.lib}, {datetime.datetime.now().astimezone():%Y-%m-%d %H:%M %Z}")
    files = [f for f in git('diff', '--name-only', base, sha, '--', 'rtl').split() if f.endswith(('.sv', '.v'))]
    srcs = {os.path.basename(x) for x in subprocess.run([os.path.join(ROOT, 'fpga', 'u200', 'build.sh'), '--sources'],
                                                         check=True, capture_output=True, text=True).stdout.split()}
    bench = [f for f in files if os.path.basename(f) not in srcs]
    mods, pkgs, have = [], [], {base: set(), sha: set()}
    for f in files:
        if f in bench:
            continue
        for side in (sha, base):
            mn, pn = modules_in(side, f)
            have[side].update(mn)
            mods += [m for m in mn if m not in mods]; pkgs += [p for p in pn if p not in pkgs]
    if a.modules:
        mods = a.modules.split(',')
    say(f"files changed under rtl/: {len(files)} ({' '.join(files) or 'none'})")
    if bench:
        say(f"not among the decoder's sources (fpga/u200/build.sh --sources), not synthesised: {' '.join(bench)}")
    if pkgs:
        say(f"packages changed (their users are not synthesised by this check): {' '.join(pkgs)}")
    whole = [m for m in mods if m in WHOLE]
    if whole:
        say(f"whole-decoder modules, not run here (one whole-decoder run a batch, tools/chip_scoreboard.py): {' '.join(whole)}")
    mods = [m for m in mods if m not in WHOLE]
    if not mods:
        say(f"CHIP_CHECK {sha}: 0 modules, 0 slower")
        finish(0)
    rec = record()
    trees = {s: git('rev-parse', f'{s}:rtl') for s in (base, sha)}
    ramq = shutil.which('ramq') or os.path.expanduser('~/ramq/bin/ramq')
    jobs = {}
    for side in (base, sha):
        for m in mods:
            if (m, trees[side], a.lib) in rec:
                continue
            if a.modules is None and m not in have[side]:
                continue                     # the module does not exist on this side (new or deleted)
            wt = checkout(side)
            run = os.path.join(CHK, f'{m}-{a.lib}-{side}')
            name = f'{a.name_prefix}{m}-{side}'
            cmd = [ramq, 'run', '-', '--base-gb', str(GB.get(m, 8)), '--per-worker-gb', '0', '--max-width', '1',
                   '--label', 'chip-synth', '--name', name, '--detach', '--log', run + '.log', '--',
                   os.path.join(wt, 'bin', 'chip_synth.sh'), m, '--lib', a.lib, '--out', run]
            p = subprocess.run(cmd, cwd=wt, capture_output=True, text=True)
            if p.returncode:
                abort(f"ramq refused {name}: {p.stderr.strip()[-200:]}")
            jobs[(m, side)] = (name, run)
            say(f"launched {name} -> {run}")
    for (m, side), (name, run) in jobs.items():
        p = subprocess.run([ramq, 'wait', name], capture_output=True, text=True)
        line = (p.stdout.strip().splitlines() or ['?'])[-1]
        say(f"  {line}")
        if p.returncode:
            # the job's own reason, where bin/chip_synth.sh gave one (its repair_timing time limit, a tool's failure)
            why = ''
            try:
                with open(run + '.log') as f:
                    why = ([l.strip() for l in f if l.startswith('chip_synth.sh: ')] or [''])[0]
            except OSError:
                pass
            abort(f"{name} failed (rc {p.returncode}): {why[:300] + ': ' if why else ''}see {run}.log")
        try:
            n, r2r, k, ff = figures(run)
        except (OSError, ValueError, KeyError) as e:
            abort(f"{name}: {e}")
        r = {'module': m, 'rtl_tree': trees[side], 'commit': side, 'lib': a.lib, 'needed_ns': f'{n:.3f}',
             'r2r_ns': '' if r2r is None else f'{r2r:.3f}', 'nand2_k': f'{k:.1f}', 'ff': str(ff), 'run': run,
             'written': f'{datetime.datetime.now().astimezone():%Y-%m-%d %H:%M}'}
        new = not os.path.exists(REC)
        with open(REC, 'a') as f:
            if new:
                f.write('\t'.join(FIELDS) + '\n')
            f.write('\t'.join(r[x] for x in FIELDS) + '\n')
        rec[(m, trees[side], a.lib)] = r
    say('')
    say(f"| module | needed ns {base} | needed ns {sha} | MHz before / after | reg2reg ns before / after | "
        f"kNAND2-eq before / after | flip-flops before / after | verdict |")
    say('|---|---:|---:|---|---|---|---|---|')
    slower = []
    for m in mods:
        b, n = rec.get((m, trees[base], a.lib)), rec.get((m, trees[sha], a.lib))
        if not b or not n:
            say(f"| {m} | {b['needed_ns'] if b else 'none'} | {n['needed_ns'] if n else 'none'} | | | | | "
                f"{'NEW' if not b else 'GONE'} |")
            continue
        bn, nn = float(b['needed_ns']), float(n['needed_ns'])
        v = 'SLOWER' if nn > bn * (1 + a.tol) else 'FASTER' if nn < bn * (1 - a.tol) else 'SAME'
        if float(n['nand2_k']) > float(b['nand2_k']) * 1.05:
            v += ', BIGGER'
        if v.startswith('SLOWER'):
            slower.append(f"{m} {bn:.3f} -> {nn:.3f} ns ({1000 / bn:.0f} -> {1000 / nn:.0f} MHz)")
        say(f"| {m} | {bn:.3f} | {nn:.3f} | {1000 / bn:.0f} / {1000 / nn:.0f} | {b['r2r_ns']} / {n['r2r_ns']} | "
            f"{b['nand2_k']} / {n['nand2_k']} | {b['ff']} / {n['ff']} | {v} |")
    say('')
    say(f"CHIP_CHECK {sha}: {len(mods)} modules, {len(slower)} slower" + (': ' + '; '.join(slower) if slower else ''))
    for side in (base, sha):
        wt = os.path.join(CHK, f'wt-{side}')
        if os.path.exists(wt):
            subprocess.run(['git', 'worktree', 'remove', '--force', wt], cwd=ROOT, capture_output=True)
    finish(3 if slower else 0)


if __name__ == '__main__':
    main()
