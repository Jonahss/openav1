#!/usr/bin/env python3
"""ent_profile.py <prof.csv> [--against <base.csv>] [--rows] [--tag SUBSTR] [--states N]

A tile engine's entropy profile (K60-186, docs/entropy-floor.md) from tb/test_tile_syntax.py's TS_PROF file: tile_syntax
alone in simulation, one line per (tile, counter). Per tile and summed over the tiles of each frame:
  - the engine's own clocks (every clock but the waits for reconstruction, the CDF copy and the tile's end) by class;
  - symbols by kind, the own clocks from the symbol before to each (their sum is the own clocks), clocks a symbol, and
    how many came 2, 3, 4, 5, 6+ clocks after the symbol before;
  - the commonest pairs of kinds, and the adaptive symbols that read the row the symbol before adapted;
  - the block FSM's and the coefficient reader's states with the most clocks (--states N, default 12).
--against: the same file from another build of the RTL; prints the own clocks of both and the difference per kind.
--rows: what one 64-line superblock row of a tile holds (the stream's content, from the bench's row_* lines): per tile
  the mean and the largest row, in block records, transform records, transform blocks with coefficients, scan positions
  (the eob sum) and non-zero coefficients: what an engine would have to keep to run a whole row ahead of reconstruction.
"""
import argparse
import collections
import csv

OWN = ["symbol", "stage2_next_read", "stage2_no_read", "req_waits_msac", "row_read_coef", "row_read_ctl", "coef_no_symbol", "ctl_no_symbol"]
NOT_OWN = ["wait_recon", "cdf_copy", "sb_hold", "tile_end"]
KINDS = ["all_zero", "eob_pt", "eob_extra", "eob_bit", "base_eob", "base", "range", "dc_sign", "sign", "golomb_len", "golomb_data",
         "blk_adaptive", "blk_bool", "partition", "lr_unit"]
COEF = KINDS[:11]
ROWS = ["events", "blk", "tx", "txnz", "eob", "nz"]        # events = block records + transform records


def load(path, sub):
    d = collections.defaultdict(lambda: collections.defaultdict(int))
    for r in csv.DictReader(open(path)):
        if sub and sub not in r["tag"]:
            continue
        frame = r["tag"].rsplit(" tile ", 1)[0]
        for key in (r["tag"], frame + " all tiles"):
            d[key][(r["fsm"], r["state"])] += int(r["clocks"])
    return d


def own(s):
    return sum(s.get(("prof_clk", n), 0) for n in OWN)


def show(tag, s, nstates):
    o = own(s) or 1
    nsym = sum(s.get(("prof_sym", k), 0) for k in KINDS)
    print(f"\n== {tag}: own clocks {o:,}; symbols {nsym:,}; {o / max(nsym, 1):.2f} clocks a symbol; a symbol decoded in {100 * nsym / o:.1f} % of the own clocks")
    print("   not own: " + ", ".join(f"{n} {s.get(('prof_clk', n), 0):,}" for n in NOT_OWN))
    print("   own clocks by class: " + ", ".join(f"{n} {s.get(('prof_clk', n), 0):,} ({100 * s.get(('prof_clk', n), 0) / o:.1f} %)" for n in OWN))
    print(f"   {'kind':>12} {'symbols':>10} {'clocks':>11} {'% own':>6} {'clk/sym':>7} | {'2':>6} {'3':>6} {'4':>6} {'5':>6} {'6+':>6} (% of the kind's symbols by clocks since the symbol before) | same row")
    for grp, kinds in (("coefficients", COEF), ("block syntax", KINDS[11:])):
        gs = gc = 0
        for k in kinds:
            n = s.get(("prof_sym", k), 0); c = s.get(("prof_gsum", k), 0)
            gs += n; gc += c
            if not n:
                continue
            h = [s.get(("prof_gap", f"{k}:{j}"), 0) for j in range(16)]
            hh = [h[2], h[3], h[4], h[5], sum(h[6:])]
            print(f"   {k:>12} {n:>10,} {c:>11,} {100 * c / o:>6.1f} {c / n:>7.2f} | " + " ".join(f"{100 * x / n:>6.1f}" for x in hh)
                  + f" | {100 * s.get(('prof_same', k), 0) / n:5.1f} %")
        print(f"   {grp:>12} {gs:>10,} {gc:>11,} {100 * gc / o:>6.1f} {gc / max(gs, 1):>7.2f}")
    pairs = sorted(((v, k[1]) for k, v in s.items() if k[0] == "prof_pair"), reverse=True)[:10]
    print("   pairs (kind before > kind): " + ", ".join(f"{p} {v:,} ({100 * v / max(nsym, 1):.1f} %)" for v, p in pairs))
    for fsm in ("blk", "coef"):
        st = sorted(((v, k[1]) for k, v in s.items() if k[0] == fsm and k[1] not in ("S_IDLE", "S_TX_EMIT", "S_HOLD")), reverse=True)[:nstates]
        print(f"   {fsm} states: " + ", ".join(f"{n} {v:,} ({100 * v / o:.1f} %)" for v, n in st))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv"); ap.add_argument("--against"); ap.add_argument("--rows", action="store_true"); ap.add_argument("--tag", default=""); ap.add_argument("--states", type=int, default=12)
    a = ap.parse_args()
    d = load(a.csv, a.tag)
    if a.rows:
        print(f"{'tile':>40} {'rows':>4} | " + " | ".join(f"{n + ' mean / max':>24}" for n in ROWS))
        allmax = collections.Counter()
        for tag in sorted(t for t in d if not t.endswith("all tiles")):
            cells = []
            for n in ROWS:
                if n == "events":
                    keys = sorted({k[1] for k in d[tag] if k[0] == "row_blk"}, key=int)
                    v = [d[tag].get(("row_blk", k), 0) + d[tag].get(("row_tx", k), 0) for k in keys]
                else:
                    v = [x for k, x in d[tag].items() if k[0] == "row_" + n]
                if not v:
                    break
                allmax[n] = max(allmax[n], max(v))
                cells.append(f"{sum(v) / len(v):>12,.0f} / {max(v):>9,}")
            else:
                print(f"{tag[-40:]:>40} {len(v):>4} | " + " | ".join(cells))
        print(f"{'largest row of any tile':>40} {'':>4} | " + " | ".join(f"{allmax[n]:>24,}" for n in ROWS))
        return
    if not a.against:
        for tag in sorted(d):
            show(tag, d[tag], a.states)
        return
    b = load(a.against, a.tag)
    print(f"{'tile':>46} {'own, ' + a.against[-24:]:>30} {'own, ' + a.csv[-24:]:>30} {'saved':>10} {'%':>6}")
    for tag in sorted(d):
        if tag in b:
            x, y = own(b[tag]), own(d[tag])
            print(f"{tag[-46:]:>46} {x:>30,} {y:>30,} {x - y:>10,} {100 * (x - y) / max(x, 1):>6.2f}")
    for tag in sorted(t for t in d if t.endswith("all tiles") and t in b):
        print(f"\n{tag}: clocks by kind (the own clocks from the symbol before to each symbol)")
        print(f"   {'kind':>12} {'symbols':>10} {'before':>11} {'clk/sym':>7} {'after':>11} {'clk/sym':>7} {'saved':>10}")
        for k in KINDS:
            n = b[tag].get(("prof_sym", k), 0)
            assert n == d[tag].get(("prof_sym", k), 0), f"{tag}: {k}: the two files count different symbols"
            if n:
                x, y = b[tag].get(("prof_gsum", k), 0), d[tag].get(("prof_gsum", k), 0)
                print(f"   {k:>12} {n:>10,} {x:>11,} {x / n:>7.2f} {y:>11,} {y / n:>7.2f} {x - y:>10,}")


if __name__ == "__main__":
    main()
