#!/usr/bin/env python3
"""chip_memories.py <as-written run> <async-macros run> [--notes notes.tsv] [--min-bits N]

The census of docs/chip-memories.md (K60-184): every array the RTL reads asynchronously (the FPGA's LUT RAM idiom),
from two whole-decoder runs of bin/chip_synth.sh on the same commit, one as written and one with --async-macros.
Per array: shape, read and write ports, instances under the top, total bits (as written each bit is a flip-flop),
and the NAND2 equivalents it costs as written. That cost is measured per MODULE (the module's own logic area in the
as-written run less the same in the --async-macros run, times its instances) and shared among the module's arrays in
proportion to their bits: the column is exact per module and apportioned per array.
--notes: a tab-separated file `module<TAB>array<TAB>kind<TAB>class<TAB>status` whose last three columns are appended
(array `*` matches every array of the module that has no line of its own)."""
import argparse, collections, csv, json, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_figures as cf


def load(out):
    cfg = cf.config(out); seq, area = cf.lib_info(out); nand = area[cfg['nand2']]
    mods = json.load(open(os.path.join(out, 'stat.json')))['modules']
    own = {}
    for m, d in mods.items():
        a = ff = 0
        for ct, k in d['num_cells_by_type'].items():
            if ct in area and ct not in mods and ('\\' + ct) not in mods:
                a += area[ct] * k
                if ct in seq: ff += k
        own[m.lstrip('\\')] = (a / nand, ff)
    count = collections.defaultdict(int)

    def cnt(m, n):
        count[m.lstrip('\\')] += n
        for ct, k in mods[m]['num_cells_by_type'].items():
            kk = ct if ct in mods else ('\\' + ct if '\\' + ct in mods else None)
            if kk: cnt(kk, n * k)
    cnt([m for m in mods if m.lstrip('\\') == cfg['target'] or m.lstrip('\\') == 'dec_host'][0], 1)
    return own, count


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('written'); ap.add_argument('macros'); ap.add_argument('--notes'); ap.add_argument('--min-bits', type=int, default=0)
    a = ap.parse_args()
    wa, ca = load(a.written); wb, _ = load(a.macros)
    gap = collections.defaultdict(float); gff = collections.defaultdict(int)
    for m, (ar, ff) in wa.items():
        if m in wb:
            gap[m.split('$')[0]] += ca.get(m, 0) * (ar - wb[m][0]); gff[m.split('$')[0]] += ca.get(m, 0) * (ff - wb[m][1])
    arr = collections.OrderedDict(); mbits = collections.defaultdict(int)
    for r in csv.DictReader(open(os.path.join(a.written, 'mems.tsv')), delimiter='\t'):
        if r['kind'] != 'flops-async': continue
        mod = r['module'].split('$')[0]; n = ca.get(r['module'], 0)
        k = (mod, re.sub(r'\[\d+\]', '[*]', r['memid']), int(r['width']), int(r['depth']), r['rd_async'], r['wr'])
        e = arr.setdefault(k, [0, 0]); e[0] += n; e[1] += n * int(r['bits']); mbits[mod] += n * int(r['bits'])
    notes = {}
    if a.notes:
        for line in open(a.notes):
            f = line.rstrip('\n').split('\t')
            if len(f) >= 5 and not line.startswith('#'): notes[(f[0], f[1])] = f[2:5]
    tg = sum(gap.values()); tb = sum(mbits.values())
    rows = sorted(arr.items(), key=lambda kv: -gap[kv[0][0]] * kv[1][1] / mbits[kv[0][0]])
    hdr = '| module | array | width x depth | reads / writes | instances | bits = flip-flops as written | kNAND2-eq as written | % of gap | cumulative % |'
    sep = '|---|---|---|---|---:|---:|---:|---:|---:|'
    if notes: hdr += ' kind | class | status |'; sep += '---|---|---|'
    print(hdr); print(sep)
    cum = 0.0; rest = [0, 0, 0.0]
    for (mod, mem, w, d, ra, wr), (n, bits) in rows:
        g = gap[mod] * bits / mbits[mod]; cum += g
        if bits < a.min_bits:
            rest[0] += 1; rest[1] += bits; rest[2] += g; continue
        line = f"| {mod} | {mem} | {w} x {d} | {ra}a / {wr} | {n} | {bits:,} | {g / 1000:,.1f} | {100 * g / tg:.1f} | {100 * cum / tg:.1f} |"
        if notes:
            nt = notes.get((mod, mem)) or notes.get((mod, '*')) or ['', '', '']
            line += ' ' + ' | '.join(nt) + ' |'
        print(line)
    if rest[0]:
        print(f"| ({rest[0]} arrays under {a.min_bits} bits in total) | | | | | {rest[1]:,} | {rest[2] / 1000:,.1f} | {100 * rest[2] / tg:.1f} | |")
    print(f"\ntotals: {len(rows)} arrays, {tb:,} bits read asynchronously; the gap between the two runs is {tg / 1e6:.2f} M NAND2-eq and "
          f"{sum(gff.values()):,} flip-flops (the modules' own logic, summed over instances).")
    print('\nper module (measured, not apportioned):\n\n| module | instances | async bits | flip-flops in the gap | kNAND2-eq in the gap | NAND2-eq a bit |\n|---|---:|---:|---:|---:|---:|')
    for m in sorted(mbits, key=lambda m: -gap[m]):
        print(f"| {m} | {sum(ca[k] for k in ca if k.split('$')[0] == m)} | {mbits[m]:,} | {gff[m]:,} | {gap[m] / 1000:,.1f} | {gap[m] / mbits[m]:.1f} |")


if __name__ == '__main__':
    main()
