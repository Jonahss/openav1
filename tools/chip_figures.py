#!/usr/bin/env python3
"""chip_figures.py <out> [--depth N] [--min-kge K] [--blocks] [--mems] [--paths]

The tables of docs/chip-figures.md from one run of bin/chip_synth.sh (its --out directory):
  census   the hierarchy from the top, by instance, down to --depth levels or until a block is under --min-kge
           thousand NAND2 equivalents: logic area (um2), NAND2 equivalents (area / the library's NAND2 cell, the
           config's nand2), flip-flops, memory-macro bits (SRAM, ROM) below it, and the worst setup slack of an
           endpoint inside it (sta_ends.txt: the repaired netlist, no wires) with the clock it implies
  mems     every array of mems.tsv with its instance count under the top: macros (SRAM / ROM) and the arrays left as
           logic (flops: small; flops-async: read asynchronously, the FPGA's LUT RAM idiom)
  paths    the ten worst paths of sta_paths.txt: start, end, logic depth (cells on the path), arrival
Areas are the yosys netlist's (before OpenROAD's buffering; repair_summary.txt has the area after it). Macros have
no area here: they are counted in bits."""
import argparse
import json
import os
import re
from collections import defaultdict


def lib_info(out):
    """flip-flop / latch cell names and cell areas from the run's liberty files"""
    seq, area = set(), {}
    for f in os.listdir(os.path.join(out, 'lib')):
        if not f.endswith('.lib'):
            continue
        cell = None
        for line in open(os.path.join(out, 'lib', f), errors='replace'):
            m = re.match(r'\s*cell\s*\(\s*"?([^")\s]+)"?\s*\)', line)
            if m:
                cell = m.group(1); continue
            if cell and re.match(r'\s*(ff|latch|ff_bank)\s*\(', line):
                seq.add(cell)
            m = re.match(r'\s*area\s*:\s*([0-9.eE+-]+)', line)
            if cell and m and cell not in area:
                area[cell] = float(m.group(1))
    return seq, area


def config(out):
    c = {}
    for line in open(os.path.join(out, 'config.txt')):
        parts = line.split()
        if parts and parts[0] == 'target':
            it = iter(parts)
            for k in it:
                c[k] = next(it, '')
    return c


def instances(out, modules):
    """module -> [(instance name, module)] from the hierarchical netlist (yosys write_verilog)"""
    inst = defaultdict(list)
    cur = None
    pat = re.compile(r'^\s+(\\?\S+)\s+(\\?\S+)\s+\($')
    for line in open(os.path.join(out, 'netlist.v')):
        if line.startswith('module '):
            cur = '\\' + line[7:].split('(')[0].strip().lstrip('\\'); continue
        m = pat.match(line)
        if m and cur:
            t = '\\' + m.group(1).lstrip('\\')
            if t in modules:
                inst[cur].append((m.group(2).lstrip('\\'), t))
    return inst


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('out')
    ap.add_argument('--depth', type=int, default=4)
    ap.add_argument('--min-kge', type=float, default=50.0)
    ap.add_argument('--blocks', action='store_true'); ap.add_argument('--mems', action='store_true'); ap.add_argument('--paths', action='store_true')
    a = ap.parse_args()
    every = not (a.blocks or a.mems or a.paths)
    out = a.out
    cfg = config(out)
    seq, area = lib_info(out)
    nand = area[cfg['nand2']]
    st = json.load(open(os.path.join(out, 'stat.json')))
    mods = st['modules']
    top = '\\' + cfg['top']
    mems = [l.rstrip('\n').split('\t') for l in open(os.path.join(out, 'mems.tsv'))]
    hdr, mems = mems[0], [dict(zip(mems[0], r)) for r in mems[1:]]
    macro_bits = {('\\' + m['name']): (m['kind'], int(m['bits'])) for m in mems if m['kind'] in ('SRAM', 'ROM')}
    memo = {}

    def roll(m):
        """totals of module m with everything below it: area, flops, cells, sram bits, rom bits, macro instances"""
        if m in memo:
            return memo[m]
        d = mods[m]
        t = {'area': 0.0, 'ff': 0, 'sram': 0, 'rom': 0, 'macros': defaultdict(int)}
        # the module's own cells at their liberty areas: stat -json's "area" of a module with submodules already
        # includes them (dec_host 6,679,767 um2 there against 89,624 of its own cells in stat.txt)
        t['area'] = sum(n * area[ct.lstrip('\\')] for ct, n in d['num_cells_by_type'].items() if ct.lstrip('\\') in area)
        for ct, n in d['num_cells_by_type'].items():
            k = '\\' + ct if not ct.startswith('\\') else ct
            if k in mods:
                s = roll(k)
                t['area'] += n * s['area']; t['ff'] += n * s['ff']; t['sram'] += n * s['sram']; t['rom'] += n * s['rom']
                for mm, c in s['macros'].items():
                    t['macros'][mm] += n * c
            elif k in macro_bits:
                kind, bits = macro_bits[k]
                t['sram' if kind == 'SRAM' else 'rom'] += n * bits; t['macros'][k] += n
            elif ct in seq:
                t['ff'] += n
        memo[m] = t
        return t

    # endpoint slack by instance path (flat names of the repaired netlist: a/b/c/_123_/D)
    ends = []
    ef = os.path.join(out, 'sta_ends.txt')
    if os.path.exists(ef):
        grp = None
        for line in open(ef):
            m = re.match(r'max_delay/setup group (\S+)', line)
            if m:
                grp = m.group(1); continue
            m = re.match(r'^(\S+)\s.*\s(-?[0-9.]+)\s+-?[0-9.]+\s+(-?[0-9.]+)', line)
            if m and grp:
                ends.append((m.group(1), grp, float(m.group(3)), float(m.group(2))))
    period = float(cfg['clock_ps']) / 1000

    def worst(prefix):
        best = None
        for name, grp, slack, req in ends:
            if grp == 'clk' and (prefix == '' or name.startswith(prefix + '/')):
                if best is None or slack < best[0]:
                    best = (slack, name)
        return best

    if every or a.blocks:
        tt = roll(top)
        ys = st.get('design', {}).get('area')
        if ys is not None and abs(ys - tt['area']) > 1e-3 * ys:
            raise SystemExit(f"area roll-up {tt['area']:.0f} um2 differs from yosys's design total {ys:.0f}: stop")
        print(f"# {cfg['target']} ({cfg['top']}) on {cfg['lib']}, commit {cfg['commit']}, clock target {cfg['clock_ps']} ps, "
              f"async macros {cfg.get('async_macros', 'no')}; NAND2 = {cfg['nand2']} {nand} um2")
        print(f"total: logic {tt['area']:.0f} um2 = {tt['area'] / nand / 1e6:.3f} M NAND2-eq, {tt['ff']} flip-flops, "
              f"SRAM macros {tt['sram']} bits ({tt['sram'] / 8192:.0f} kB), ROM macros {tt['rom']} bits, "
              f"{sum(tt['macros'].values())} macro instances")
        print('\n| block | module | logic um2 | kNAND2-eq | % | flip-flops | SRAM bits | ROM bits | worst clk slack ns | clock MHz |')
        print('|---|---|---:|---:|---:|---:|---:|---:|---:|---:|')
        inst = instances(out, mods)

        def walk(m, path, depth):
            t = roll(m)
            w = worst(path)
            ws = f"{w[0]:.3f}" if w else ''
            mhz = f"{1000 / (period - w[0]):.0f}" if w else ''
            name = path.split('/')[-1] if path else cfg['top']
            ind = '&nbsp;&nbsp;' * depth
            print(f"| {ind}{name} | {m.lstrip(chr(92)).split('$')[0][:40]} | {t['area']:.0f} | {t['area'] / nand / 1e3:.1f} | "
                  f"{100 * t['area'] / tt['area']:.1f} | {t['ff']} | {t['sram']} | {t['rom']} | {ws} | {mhz} |")
            if depth >= a.depth:
                return
            kids = sorted(inst.get(m, []), key=lambda x: -roll(x[1])['area'])
            small = [k for k in kids if roll(k[1])['area'] / nand / 1e3 < a.min_kge]
            for iname, km in kids:
                if (iname, km) not in small:
                    walk(km, (path + '/' if path else '') + iname, depth + 1)
            if small:
                sa = sum(roll(k[1])['area'] for k in small)
                print(f"| {ind}&nbsp;&nbsp;({len(small)} more under {a.min_kge:.0f} k) | | {sa:.0f} | {sa / nand / 1e3:.1f} | {100 * sa / tt['area']:.1f} | | | | | |")
        walk(top, '', 0)

    if every or a.mems:
        tt = roll(top)
        print('\n| kind | module | array | width x depth | bits | instances | total bits | read ports (s sync, a async) | write ports |')
        print('|---|---|---|---|---:|---:|---:|---|---:|')
        # instance count of each module under the top
        count = defaultdict(int)

        def cnt(m, n):
            count[m] += n
            for ct, k in mods[m]['num_cells_by_type'].items():
                kk = '\\' + ct if not ct.startswith('\\') else ct
                if kk in mods:
                    cnt(kk, n * k)
        cnt(top, 1)
        rows = []
        for m in mems:
            n = count.get('\\' + m['module'], 0)
            rows.append((m['kind'], m['module'].split('$')[0], m['memid'], f"{m['width']} x {m['depth']}", int(m['bits']), n, n * int(m['bits']),
                         f"{m['rd_sync']}s {m['rd_async']}a", m['wr']))
        tot = defaultdict(int)
        for r in sorted(rows, key=lambda r: (r[0], -r[6])):
            tot[r[0]] += r[6]
            if r[6] >= 1024 or r[0] in ('SRAM', 'ROM'):
                print('| ' + ' | '.join(str(x) for x in r) + ' |')
        print('\ntotal bits by kind: ' + ', '.join(f"{k} {v} ({v / 8192:.1f} kB)" for k, v in sorted(tot.items())) + ' (rows under 1024 total bits not listed)')

    if every or a.paths:
        pf = os.path.join(out, 'sta_paths.txt')
        if os.path.exists(pf):
            print('\n| # | group | startpoint | endpoint | cells on path | arrival ns | slack ns |')
            print('|---:|---|---|---|---:|---:|---:|')
            n = 0
            for blk in open(pf).read().split('Startpoint: ')[1:]:
                sp = blk.split('\n')[0]
                ep = re.search(r'Endpoint: (.*)', blk).group(1)
                g = re.search(r'Path Group: (\S+)', blk).group(1)
                arr = re.search(r'(-?[0-9.]+)\s+data arrival time', blk).group(1)
                sl = re.search(r'(-?[0-9.]+)\s+slack', blk).group(1)
                cells = len(re.findall(r'^\s+\d+\s+-?[0-9.]+\s+-?[0-9.]+ [v^] \S+/\S+ \(', blk, re.M))
                n += 1
                print(f"| {n} | {g} | {sp} | {ep} | {cells} | {arr} | {sl} |")


if __name__ == '__main__':
    main()
