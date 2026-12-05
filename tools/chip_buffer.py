#!/usr/bin/env python3
"""chip_buffer.py <recon.csv> --shown N [--buffers 0,1,2,4,8] [--mhz F,...] [--stage FILE --clip NAME]

The chip clock a clip needs for 4K60 when the display has k pictures of head start (docs/chip-figures.md, K60-178;
from Claw's ~/logs/buf.py of 2026-12-04). A frame's clocks are the card's counters (recon.csv: the block FSM's
states summed, the frame clocks of tools/host/perf_budget.py), assumed to carry over to a chip unchanged (see the
doc for what that ignores). The decoder runs flat out; coded frame i (0-based) must be finished by (i + 1 + k) x T
after the start, T = (shown pictures / coded frames) / 60 s (hidden frames spread evenly over the shown ones). The
clock needed is the largest cum_clocks(i) / ((i + 1 + k) T) over the clip.
  --shown    pictures the clip shows (4thTTlsnjFo 240, taras-YGehldC-PA 250 on 2026-12-04)
  --mhz      also print, at each of these chip clocks, the smallest buffer with no late picture and the clip's fps
  --stage    tools/recon_whatif.py --frames-csv file: the same for each candidate (frame clocks less the stage clocks
             the candidate saves against "today"; a bound, waits assumed not to grow)"""
import argparse
import csv


def need(c, T, k):
    cum, n = 0, 0.0
    for i, x in enumerate(c):
        cum += x
        n = max(n, cum / ((i + 1 + k) * T))
    return n


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('recon'); ap.add_argument('--shown', type=int, required=True)
    ap.add_argument('--buffers', default='0,1,2,4,8'); ap.add_argument('--mhz', default='')
    ap.add_argument('--stage'); ap.add_argument('--clip')
    a = ap.parse_args()
    r = list(csv.DictReader(open(a.recon)))
    c = [sum(int(v) for k, v in x.items() if k.startswith('B_')) for x in r]
    n = len(c); T = a.shown / n / 60.0
    ks = [int(x) for x in a.buffers.split(',')]
    sets = [('today', c)]
    if a.stage:
        st = {}
        for x in csv.DictReader(open(a.stage)):
            if x['clip'] == a.clip:
                st.setdefault(x['candidate'], {})[int(x['frame'])] = int(x['stage_clocks'])
        for cand, f in st.items():
            if cand != 'today':
                sets.append((cand, [ci - (st['today'][i] - f[i]) for i, ci in enumerate(c)]))
    print(f"{a.recon}: {n} coded frames, {a.shown} shown, T = {1000 * T:.2f} ms a coded frame; clocks mean {sum(c) // n:,}, worst {max(c):,}")
    print('chip MHz so that no picture is late, by pictures of head start: ' + ', '.join(f'k={k}' for k in ks) + ', average rate alone')
    for name, cc in sets:
        print(f"  {name:>24}: " + '  '.join(f"{need(cc, T, k) / 1e6:6.0f}" for k in ks) + f"   avg {sum(cc) / (n * T) / 1e6:5.0f}")
    for f in [float(x) for x in a.mhz.split(',') if x]:
        for name, cc in sets:
            kmin = next((k for k in range(0, 61) if need(cc, T, k) <= f * 1e6), None)
            fps = a.shown / (sum(cc) / (f * 1e6))
            print(f"  at {f:.0f} MHz {name:>24}: shown fps flat out {fps:6.1f}, worst frame {max(cc) / f / 1e3:6.1f} ms, "
                  f"smallest buffer with no late picture: {kmin if kmin is not None else '> 60'} pictures")


if __name__ == '__main__':
    main()
