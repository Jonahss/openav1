#!/usr/bin/env python3
"""busysum.py <syntax.csv>...: per window of TS_PERF_SYN snapshots, each engine's busy share (sb + tree + blk work,
syn_engines.py's definition) and their sum. A sum near 100 % with every engine mostly in emit = one engine at work
at a time: the engines take turns rather than decode side by side."""
import collections, csv, sys

BLK_EMIT, BLK_HOLD = "S_TX_EMIT", "S_HOLD"
for path in sys.argv[1:]:
    d = collections.defaultdict(lambda: collections.defaultdict(int))
    for r in csv.DictReader(open(path)):
        d[(r["tag"], int(r["engine"]))][(r["fsm"], r["state"])] += int(r["clocks"])
    def at(tag):
        row, _, n = tag.rpartition(" @")
        return int(n) if row and n.isdigit() else float("inf")
    tags = sorted({t for t, _ in d}, key=at)
    engs = sorted({e for _, e in d})
    def busy(tag, e):
        s = d[(tag, e)]
        tot = sum(v for (f, st), v in s.items() if f == "tile")
        done = sum(v for (f, st), v in s.items() if f == "tile" and st in ("T_IDLE", "T_DONE"))
        blk = sum(v for (f, st), v in s.items() if f == "tile" and st == "T_BLK_W")
        emit = sum(v for (f, st), v in s.items() if f == "blk" and st in (BLK_EMIT, BLK_HOLD))
        return tot, tot - done - emit if blk else tot - done, emit
    print(path)
    prev = {e: (0, 0, 0) for e in engs}
    for t in tags:
        cur = {e: busy(t, e) for e in engs}
        win = {e: tuple(a - b for a, b in zip(cur[e], prev[e])) for e in engs}
        tot = win[engs[0]][0]
        if tot <= 0:
            continue
        sh = [100.0 * win[e][1] / tot for e in engs]
        em = [100.0 * win[e][2] / tot for e in engs]
        lab = f"@{at(t) / 1e6:.1f} M" if at(t) != float("inf") else "row end"
        print(f"  window to {lab:>8} ({tot:>9,} clk): busy " + " ".join(f"{x:5.1f}" for x in sh) + f" | sum {sum(sh):5.1f} % | emit " + " ".join(f"{x:5.1f}" for x in em))
        prev = cur
