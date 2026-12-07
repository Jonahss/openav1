#!/usr/bin/env python3
"""chip_budget.py --image u200-<tag>-<sha> [--clips A,B] [--k 0,2,4,8]

Which limit sets the chip clock a clip needs (K60-28, K60-197; the chip-terms form of perf_budget.py --whatif). Each
frame's clocks are partitioned into perf_budget.py's buckets (work, miw, pred, syn, hold, tail, rest) from the card's
counters of the image (~/measure4k/perf_<clip>_<image>.csv and recon_<clip>_<image>.csv); the clock needed with k
pictures of head start is chip_buffer.py's. For each bucket: the clock needed if that bucket's clocks were gone from
every frame, and if they were halved. A BOUND, as in perf_budget.py: it assumes no other wait grows in its place.
Also the frame at which the need at each k is set (the largest cum_clocks(i) / ((i + 1 + k) T)), and the bucket
shares of the frames up to it, which is what a lever has to shorten: frames after it do not count."""
import argparse
import os
import re
import sys

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here)
sys.path.insert(0, os.path.join(here, 'host'))
from chip_buffer import need            # noqa: E402
from chip_scoreboard import clip_summary, M4K  # noqa: E402
from perf_budget import frames, BUCKETS  # noqa: E402


def setter(c, T, k):
    """(need, index of the frame that sets it)"""
    cum, best, at = 0, 0.0, 0
    for i, x in enumerate(c):
        cum += x
        n = cum / ((i + 1 + k) * T)
        if n > best:
            best, at = n, i
    return best, at


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--image', required=True)
    ap.add_argument('--clips', default='4thTTlsnjFo,taras-YGehldC-PA')
    ap.add_argument('--k', default='0,2,4,8')
    a = ap.parse_args()
    if not re.fullmatch(r'u\d+-[A-Za-z0-9]+-[0-9a-f]{7,40}', a.image):
        sys.exit(f"chip_budget.py: --image {a.image}: not u200-<tag>-<sha>")
    ks = [int(x) for x in a.k.split(',')]
    for clip in a.clips.split(','):
        shown, ident, coded = clip_summary(a.image, clip)
        fr = frames(os.path.join(M4K, f'perf_{clip}_{a.image}.csv'), os.path.join(M4K, f'recon_{clip}_{a.image}.csv'))
        if len(fr) != coded:
            sys.exit(f"chip_budget.py: {clip}: {len(fr)} counter rows, {coded} coded frames")
        T = shown / len(fr) / 60.0
        c = [f['C'] for f in fr]
        print(f"== {clip} on {a.image}: {coded} coded frames, {shown} shown ({ident} identical on the card), "
              f"{sum(c) / 1e6:.1f} M clocks, mean {sum(c) / len(c) / 1e6:.2f} M, worst {max(c) / 1e6:.2f} M")
        print("clock needed, MHz" + ''.join(f"{'k=' + str(k):>9}" for k in ks) + "    share of the clip's clocks")
        print(f"{'today':<17}" + ''.join(f"{need(c, T, k) / 1e6:9.0f}" for k in ks))
        for b in BUCKETS:
            tot = sum(f[b] for f in fr)
            for label, part in (('gone', 1.0), ('halved', 0.5)):
                cc = [f['C'] - part * f[b] for f in fr]
                print(f"{b + ' ' + label:<17}" + ''.join(f"{need(cc, T, k) / 1e6:9.0f}" for k in ks)
                      + (f"    {100 * tot / sum(c):5.1f} %" if part == 1.0 else ''))
        for k in ks:
            n, at = setter(c, T, k)
            head = fr[:at + 1]
            hc = sum(f['C'] for f in head)
            print(f"k={k}: {n / 1e6:.0f} MHz is set at coded frame {at} ({fr[at]['tag']}): the first {at + 1} frames "
                  f"take {hc / 1e6:.1f} M clocks; of those " +
                  ', '.join(f"{b} {100 * sum(f[b] for f in head) / hc:.0f} %" for b in BUCKETS
                            if sum(f[b] for f in head) / hc >= 0.005))
        print()


if __name__ == '__main__':
    main()
