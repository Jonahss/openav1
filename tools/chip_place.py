#!/usr/bin/env python3
"""chip_place.py <out> [<out> ...] [--paths]

The tables of docs/chip-layout.md from runs of bin/chip_synth.sh <module> --place [--cts] [--route] (their --out
directories): one row a module with its size, the clock of its worst internal path (neither end at a port; flip-flops
and memory macros) as synthesised, before layout after the retargeted repair (--retarget) and after each layout
stage that was run, the ratios to the repaired figure before layout, the utilisation and core area, and whether the
worst path after placement is the one from before, with the buffers on it.

Needed ns = the target period - the slack of place_summary.txt (internal_slack_ns). The path columns come from
place_path_<stage>.txt: start and end instance with the net the flip-flop drives (looked up in the repaired netlist,
where a register keeps its RTL name on its Q net), cells on the path, and the part of the path's delay that is wire
(the delay to each input pin). --paths prints the second table (the paths) too; its last column is the worst of all
paths, those from and to the module's ports included (inputs arrive at the clock edge, outputs are due at the next;
the ports sit on the die edge; meaningless once the clock is propagated, when the ports still have the ideal one)."""
import argparse
import os
import re
import subprocess
import sys

STAGES = [('unplaced', 'unplaced (pin loads only)'), ('retarget', 'unplaced, retargeted, after repair_timing'), ('placed', 'placed, after repair_design + repair_timing'),
          ('cts', 'clock tree, after repair_timing'), ('route', 'global route, after repair_timing')]
ROW = re.compile(r'^\s*(\d+)?\s+(-?\d+\.\d+)\s+(-?\d+\.\d+)\s+[\^v]\s+(\S+)\s+\((\S+)\)')


def summary(out):
    s = {}
    for line in open(os.path.join(out, 'place_summary.txt')):
        what, _, rest = line.partition(': ')
        t = rest.split()
        s[what] = dict(zip(t[0::2], t[1::2]))
    return s


def path(out, tag):
    """start, end, cells on the path, wire delay ns, data arrival less the launch clock's arrival"""
    f = os.path.join(out, f'place_path_{tag}.txt')
    if not os.path.exists(f):
        return None
    start = end = None
    cells, wire, first, arrival, bufs, bufd, pend = 0, 0.0, None, None, 0, 0.0, 0.0
    for line in open(f):
        if line.startswith('Startpoint:'):
            start = line.split()[1]
        elif line.startswith('Endpoint:'):
            end = line.split()[1]
        elif 'data arrival time' in line and arrival is None:
            arrival = float(line.split()[0])
        elif arrival is None:
            m = ROW.match(line)
            if not m:
                continue
            if first is None:
                first = float(m.group(3))            # the launching clock pin: the clock's arrival there
            elif m.group(1) is not None:
                cells += 1                           # a row with a fanout is a cell's output
                if re.match(r'(CLK)?BUF_', m.group(5)):
                    bufs += 1; bufd += float(m.group(2)) + pend   # a buffer: its delay and its input wire's
                pend = 0.0
            else:
                wire += float(m.group(2))            # a row without is an input pin: the wire up to it
                pend = float(m.group(2))
    if arrival is None:
        return None
    return {'start': start, 'end': end, 'cells': cells, 'wire': wire, 'bufs': bufs, 'bufd': bufd, 'delay': arrival - (first or 0.0)}


def names(out, wanted):
    """instance -> 'cell type, the net on its Q (or the macro's array)' from the repaired netlist"""
    nl = os.path.join(out, 'netlist_rt.v')
    if not os.path.exists(nl):
        nl = os.path.join(out, 'netlist_rd.v')
    if not os.path.exists(nl):
        return {}
    arrays = {}
    for l in open(os.path.join(out, 'mems.tsv')):
        t = l.rstrip('\n').split('\t')
        if t[0] in ('SRAM', 'ROM'):
            arrays[t[1]] = f"{t[0]} {t[2].split('$')[0]} {t[3] if not t[3].startswith('$') else ''} {t[4]}x{t[5]}".replace('  ', ' ')
    found, cur, typ, buf = {}, None, None, ''
    head = re.compile(r'^\s*(\S+)\s+(\\?\S+)\s+\(')
    for line in open(nl):
        if cur is None:
            m = head.match(line)
            if m and m.group(2).lstrip('\\') in wanted:
                typ, cur, buf = m.group(1), m.group(2).lstrip('\\'), line
        else:
            buf += line
        if cur is not None and ');' in line:
            if typ in arrays:
                found[cur] = arrays[typ]
            else:
                q = re.search(r'\.QN?\(\s*(\\?[^)]*?)\s*\)', buf)
                found[cur] = f"{typ} {q.group(1).lstrip(chr(92)) if q else '?'}"
            cur = None
            if len(found) == len(wanted):
                break
    return found


def total(out):
    here = os.path.dirname(os.path.abspath(__file__))
    if not os.path.exists(os.path.join(out, 'stat.json')):      # a copy of the placement files alone
        return float('nan'), 0, 0, 0
    t = subprocess.run([sys.executable, os.path.join(here, 'chip_figures.py'), out, '--blocks', '--depth', '0'],
                       capture_output=True, text=True, check=True).stdout
    m = re.search(r'total: logic (\d+) um2 = ([0-9.]+) M NAND2-eq, (\d+) flip-flops, SRAM macros (\d+) bits \(\d+ kB\), ROM macros (\d+) bits, (\d+) macro', t)
    return float(m.group(2)) * 1000, int(m.group(3)), int(m.group(4)) + int(m.group(5)), int(m.group(6))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('out', nargs='+'); ap.add_argument('--paths', action='store_true')
    a = ap.parse_args()
    rows = []
    for out in a.out:
        cfg = dict(zip(*[iter(open(os.path.join(out, 'config.txt')).readline().split())] * 2))
        period = float(cfg['clock_ps']) / 1000
        s = summary(out)
        need = {tag: float(s[what].get('period_ns', period)) - float(s[what]['internal_slack_ns']) for tag, what in STAGES if what in s}
        r2r = {tag: float(s[what].get('period_ns', period)) - float(s[what]['reg2reg_slack_ns']) for tag, what in STAGES if what in s}
        allp = {tag: float(s[what].get('period_ns', period)) - float(s[what]['wns_ns']) for tag, what in STAGES if what in s}
        last = [what for _, what in STAGES if what in s][-1]
        pl = s.get('placed, after repair_design + repair_timing', {})
        ps = {tag: path(out, tag) for tag, _ in STAGES}
        wanted = {p[k] for p in ps.values() if p for k in ('start', 'end')}
        rows.append({'m': cfg['top'], 'tot': total(out), 'need': need, 'r2r': r2r, 'all': allp, 'pl': pl, 'last': s[last], 'ps': ps,
                     'nm': names(out, wanted), 'hold': s.get('clock tree, after repair_timing', {}).get('hold_reg2reg_slack_ns')})

    def c(need, tag):
        return f"{need[tag]:.3f} / {1000 / need[tag]:.0f}" if tag in need else ''

    def ratio(need, tag):
        return f"{need[tag] / need.get('retarget', need['unplaced']):.3f}" if tag in need else ''

    print('| module | kNAND2-eq | flip-flops | memory bits (macros) | as synthesised ns / MHz | before layout, repaired ns / MHz | placed ns / MHz | placed / before | + clock tree ns / MHz | + global route ns / MHz | routed / before | utilisation | core area mm2 | worst path after placement |')
    print('|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|')
    for r in rows:
        k, ff, bits, nm = r['tot']
        pu, pp = r['ps'].get('retarget') or r['ps']['unplaced'], r['ps']['placed']
        same = 'the same' if pp and pu and (pu['start'], pu['end']) == (pp['start'], pp['end']) else \
            ('same end, other start' if pp and pu and pu['end'] == pp['end'] else 'another')
        wire = f"{same}; {pp['bufs']} of {pp['cells']} cells buffers ({pp['bufd']:.2f} ns of {pp['delay']:.2f})" if pp else ''
        print(f"| {r['m']} | {k:.0f} | {ff} | {bits} ({nm}) | {c(r['need'], 'unplaced')} | {c(r['need'], 'retarget')} | {c(r['need'], 'placed')} | {ratio(r['need'], 'placed')} | "
              f"{c(r['need'], 'cts')} | {c(r['need'], 'route')} | {ratio(r['need'], 'route')} | {r['pl'].get('utilisation', '')} | "
              f"{(float(r['pl']['core_um2']) / 1e6) if 'core_um2' in r['pl'] else float('nan'):.3f} | {wire} |")
    if a.paths:
        print('\n| module | stage | needed ns | start | end | cells | of them buffers | buffers and their wires ns | wire ns | flip-flop to flip-flop only ns | with the port paths ns |')
        print('|---|---|---:|---|---|---:|---:|---:|---:|---:|---:|')
        for r in rows:
            for tag, _ in STAGES:
                p = r['ps'][tag]
                if not p or tag not in r['need']:
                    continue
                port = f"{r['all'][tag]:.3f}" if tag == 'unplaced' else ''   # afterwards the ports are out of the analysis
                print(f"| {r['m']} | {tag} | {r['need'][tag]:.3f} | `{p['start']}` ({r['nm'].get(p['start'], '?')}) | "
                      f"`{p['end']}` ({r['nm'].get(p['end'], '?')}) | {p['cells']} | {p['bufs']} | {p['bufd']:.3f} | {p['wire']:.3f} | {r['r2r'][tag]:.3f} | {port} |")


if __name__ == '__main__':
    main()
