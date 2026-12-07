#!/usr/bin/env python3
"""ends_by_block.py <sta_ends.txt> <period_ns> [--group clk] [--top N]

The endpoints of one path group of bin/chip_synth.sh's sta_ends.txt that miss each target clock, by block (the
instance path less the cell, generate indices merged as [*]), with each block's worst needed period (period - slack:
the path delay plus setup, ideal clock, no wires). Output is a markdown table for docs/chip-figures.md."""
import argparse
import re
from collections import defaultdict

TARGETS = [200, 250, 300, 400, 500]


def by_block(ends, period, group='clk'):
    """[(worst needed ns, block, [endpoints missing each of TARGETS], endpoints)] of one path group, worst first
    (also used by tools/chip_scoreboard.py)"""
    grp = None
    need = defaultdict(list)
    pat = re.compile(r'^(\S+)\s+\(\S+\)\s+(-?[0-9.]+)\s+(-?[0-9.]+)\s+(-?[0-9.]+)')
    for line in open(ends):
        if line.startswith('max_delay/setup group'):
            grp = line.split()[-1]
            continue
        if grp != group:
            continue
        m = pat.match(line)
        if not m:
            continue
        path = m.group(1).split('/')
        blk = '/'.join(re.sub(r'\[\d+\]', '[*]', x) for x in path[:-2] if not x.startswith('_')) or '(top)'
        need[blk].append(period - float(m.group(4)))
    return sorted(((max(v), b, [sum(1 for x in v if x > 1000.0 / t) for t in TARGETS], len(v)) for b, v in need.items()),
                  reverse=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('ends'); ap.add_argument('period', type=float)
    ap.add_argument('--group', default='clk'); ap.add_argument('--top', type=int, default=30)
    a = ap.parse_args()
    rows = by_block(a.ends, a.period, a.group)
    tot = [sum(r[2][i] for r in rows) for i in range(len(TARGETS))]
    print(f"group {a.group}: {sum(r[3] for r in rows)} endpoints listed; missing " +
          ', '.join(f"{t} MHz: {n}" for t, n in zip(TARGETS, tot)))
    print('\n| block (generate copies merged) | worst needed ns | MHz | ' + ' | '.join(f'miss {t}' for t in TARGETS) + ' | endpoints |')
    print('|---|---:|---:|' + '---:|' * len(TARGETS) + '---:|')
    for w, b, c, n in rows[:a.top]:
        print(f"| {b} | {w:.3f} | {1000 / w:.0f} | " + ' | '.join(str(x) for x in c) + f" | {n} |")


if __name__ == '__main__':
    main()
