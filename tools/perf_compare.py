#!/usr/bin/env python3
"""perf_compare.py <sim prefix> <card recon.csv> <frame> [--tol 15] [--floor 1000] [--clock MHZ]

A simulated frame beside the card's same frame, counter by counter. Written 2026-11-29 (Ossipago run 11, WF-33) after
a day of RTL was sized from a simulated frame that resembled no frame the card decodes: a frame earns a what-if only
when this prints its counters within tolerance of the card's.

<sim prefix>: what tb/test_dec_host_inter.py wrote with TS_PERF_CSV=<prefix> (<prefix>recon.csv, <prefix>perf.csv).
<card recon.csv>: decode.py --perf-recon's file for the same clip (bin/clips4k.sh writes
~/measure4k/recon_<clip>_<image>.csv); its perf_ file beside it (recon_ -> perf_) gives the card's tile time.
<frame>: the decoded frame's index (the "frame N" of both files' tags).

Printed: the frame's block-FSM clocks first (the sum of the B_ states: every clock from the frame's reset to the
reading after its last tile row), then the tile time (sim: clocks from the tile row's start to tile done; card: the
host's tile_ms at --clock MHz, which includes the PCIe register traffic), then every counter either side has, with its
share of that side's clocks and the ratio sim / card. Counters below --floor on both sides are listed but not judged.
Last line: VERDICT, the counters within --tol percent and the ones that are not.
The names are tb/host_regs.py's (RECON_RS, RECON_BST, RECON_WHY, RECON_MC), which tools/check_perf_names.py keeps in
step with the RTL and which decode.py writes: a name on one side only is reported as such.
"""
import argparse
import csv
import os
import sys


def row_of(path, frame, col):
    rows = [r for r in csv.DictReader(open(path)) if r[col].rsplit(" tile row", 1)[0].endswith(f" frame {frame}")]
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("sim"); ap.add_argument("card"); ap.add_argument("frame", type=int)
    ap.add_argument("--tol", type=float, default=15.0, help="percent: a counter is within when |sim / card - 1| <= tol")
    ap.add_argument("--floor", type=int, default=1000, help="counters below this on both sides are not judged")
    ap.add_argument("--clock", type=float, default=80.0, help="the card image's decoder clock, MHz (u200-k4rb80: 80)")
    a = ap.parse_args()
    sr = row_of(a.sim + "recon.csv", a.frame, "frame"); cr = row_of(a.card, a.frame, "frame")
    if len(sr) != 1 or len(cr) != 1:
        sys.exit(f"perf_compare: frame {a.frame}: {len(sr)} rows in {a.sim}recon.csv, {len(cr)} in {a.card} (need one each)")
    s, c = sr[0], cr[0]
    if s["frame"].split(" frame ")[0] != c["frame"].split(" frame ")[0]:
        sys.exit(f"perf_compare: not the same clip: sim '{s['frame']}', card '{c['frame']}'")
    names = [n for n in c if n != "frame"] + [n for n in s if n != "frame" and n not in c]
    only = [n for n in names if (n in s) != (n in c)]
    sv = {n: int(s[n]) for n in s if n != "frame"}; cv = {n: int(c[n]) for n in c if n != "frame"}
    stot = sum(v for n, v in sv.items() if n.startswith("B_")); ctot = sum(v for n, v in cv.items() if n.startswith("B_"))

    def ratio(x, y):
        return (x / y) if y else (float("inf") if x else 1.0)

    def ok(x, y):
        return abs(ratio(x, y) - 1.0) * 100 <= a.tol

    print(f"frame {a.frame} ({c['frame']}): sim {a.sim}recon.csv, card {a.card}")
    print(f"{'counter':<28} {'sim':>12} {'sim %':>6} {'card':>12} {'card %':>6} {'sim/card':>8}")
    print(f"{'frame clocks (sum B_)':<28} {stot:>12,} {'':>6} {ctot:>12,} {'':>6} {ratio(stot, ctot):>8.3f}{'' if ok(stot, ctot) else '  OFF'}")
    sp = row_of(a.sim + "perf.csv", a.frame, "tag") if os.path.exists(a.sim + "perf.csv") else []
    cpath = os.path.join(os.path.dirname(a.card), os.path.basename(a.card).replace("recon_", "perf_", 1))
    cp = row_of(cpath, a.frame, "tag") if os.path.exists(cpath) and cpath != a.card else []
    if sp and cp:
        st_clk = sum(int(r["tile_clocks"]) for r in sp); ct_clk = int(round(sum(float(r["tile_ms"]) for r in cp) * a.clock * 1000))
        print(f"{'tile time, clocks':<28} {st_clk:>12,} {'':>6} {ct_clk:>12,} {'':>6} {ratio(st_clk, ct_clk):>8.3f}   (card: tile_ms x {a.clock:g} MHz, host PCIe time included)")
        print(f"{'bytes':<28} {sum(int(r['bytes']) for r in sp):>12,} {'':>6} {sum(int(r['bytes']) for r in cp):>12,}")
        for k, lab in (("syn_stall_cycles", "PERF_SYN"), ("rec_idle_cycles", "PERF_REC")):
            x = sum(int(r[k]) for r in sp); y = sum(int(r[k]) for r in cp)
            print(f"{lab:<28} {x:>12,} {100 * x / max(1, stot):>6.1f} {y:>12,} {100 * y / max(1, ctot):>6.1f} {ratio(x, y):>8.3f}")
    within, off, small = [], [], []
    for n in names:
        if n in only:
            continue
        x, y = sv[n], cv[n]
        if not x and not y:
            continue
        judged = max(x, y) >= a.floor
        mark = "" if not judged else ("" if ok(x, y) else "  OFF")
        print(f"{n:<28} {x:>12,} {100 * x / max(1, stot):>6.1f} {y:>12,} {100 * y / max(1, ctot):>6.1f} {ratio(x, y):>8.3f}{mark}{'' if judged else '  (small)'}")
        (within if judged and ok(x, y) else off if judged else small).append((n, ratio(x, y)))
    if only:
        print(f"names on one side only: {only}")
    tot = "total within" if ok(stot, ctot) else f"total OFF ({ratio(stot, ctot):.3f})"
    print(f"VERDICT frame {a.frame}: {tot}; {len(within)} of {len(within) + len(off)} judged counters within {a.tol:g} %; "
          f"off: {', '.join(f'{n} {r:.2f}' for n, r in off) or 'none'}" + (f"; {len(small)} small not judged" if small else ""))


if __name__ == "__main__":
    main()
