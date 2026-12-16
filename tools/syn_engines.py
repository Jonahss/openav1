#!/usr/bin/env python3
"""syn_engines.py <syntax.csv> [--clock MHZ] [--windows]

Each tile engine's syntax FSMs over a tile row, from a simulation's TS_PERF_SYN file (tb/test_dec_host_inter.py:
tag, engine, fsm, state, clocks as deltas from the row's start to its tile done). The card has one counter for all
engines (PERF_SYN, "syntax held a transform block for reconstruction"); this splits the row per engine.

Per engine, the tile FSM's states partition the row's clocks:
  done      = T_IDLE + T_DONE (the engine has finished its tile, or not started);
  sb        = T_SB (a superblock start, including sb_hold: its band of the motion field / segment map not in);
  blk       = T_BLK_W (the block FSM runs a block), split by the block FSM's states into
      emit  = S_TX_EMIT (a transform block's record offered, waiting for reconstruction's tx_ack) + S_TX_B (a
              transform block waiting for room in the coefficient store): the engine waiting for reconstruction,
      hold  = S_HOLD (a palette block waiting for blk_ack),
      work  = every other block state (symbol decoding through msac, contexts, neighbour reads; the byte FIFO running
              dry would also show here, inside the symbol waits);
  tree      = the partition states (T_NODE, T_NB_W, T_PART_W, T_PEEK_W, T_BOOL_W, T_CHILD, T_PUSH_ROOT, T_LR_W, ...).
busy = sb + tree + blk work: what the engine needs with reconstruction never in its way (an upper bound of its own
work: the symbol waits also hold any time the bytes ran dry).

Snapshots ("<row tag> @<clocks>", TS_PERF_SYN_EVERY) are cumulative from the row's start; they print as rows of their
own. --windows prints instead the difference between successive snapshots of each row (the row's end line last), so a
frame's start, middle and end can be told apart, and a run stopped before the row's end still reads.
"""
import argparse
import collections
import csv


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv"); ap.add_argument("--clock", type=float, default=80.0)
    ap.add_argument("--windows", action="store_true")
    args = ap.parse_args()
    d = collections.defaultdict(lambda: collections.defaultdict(int))
    for r in csv.DictReader(open(args.csv)):
        d[(r["tag"], int(r["engine"]))][(r["fsm"], r["state"])] += int(r["clocks"])
    if args.windows:
        def at(tag):                                     # (row tag, clocks of the snapshot; the row's end sorts last)
            row, _, n = tag.rpartition(" @")
            return (row, int(n)) if row and n.isdigit() else (tag, float("inf"))
        w, order = {}, {}
        for e in sorted({e for _, e in d}):
            prev = {}
            for tag in sorted({t for t, ee in d if ee == e}, key=at):
                row, n = at(tag)
                if prev.get("row") != row:
                    prev = {"row": row, "s": collections.defaultdict(int), "n": 0}
                cur = d[(tag, e)]
                lo = prev["n"]
                name = f"{row[-24:]} {lo / 1e6:.1f}-" + ("end" if n == float("inf") else f"{n / 1e6:.1f}") + " Mclk"
                order[(name, e)] = (row, lo, e)
                w[(name, e)] = {k: cur.get(k, 0) - prev["s"].get(k, 0) for k in set(cur) | set(prev["s"])}
                prev = {"row": row, "s": cur, "n": n}
        d = {k: w[k] for k in sorted(w, key=order.get)}
    print(f"{'tag':>40} {'eng':>3} {'row clocks':>11} {'done':>6} {'sb':>6} {'tree':>6} {'blk work':>8} {'emit':>6} {'hold':>6} "
          f"{'busy':>6} {'busy ms':>8} | top block states")
    for (tag, e), s in (d.items() if args.windows else sorted(d.items())):
        tile = {k[1]: v for k, v in s.items() if k[0] == "tile"}; blk = {k[1]: v for k, v in s.items() if k[0] == "blk"}
        tot = sum(tile.values()) or 1
        done = tile.get("T_IDLE", 0) + tile.get("T_DONE", 0); sb = tile.get("T_SB", 0); bw = tile.get("T_BLK_W", 0)
        tree = tot - done - sb - bw
        emit = blk.get("S_TX_EMIT", 0) + blk.get("S_TX_B", 0); hold = blk.get("S_HOLD", 0)
        work = max(0, bw - emit - hold)
        busy = sb + tree + work
        pc = lambda v: f"{100 * v / tot:5.1f}%"
        top = sorted(((k, v) for k, v in blk.items() if k not in ("S_IDLE", "S_TX_EMIT", "S_TX_B", "S_HOLD")), key=lambda kv: -kv[1])[:5]
        print(f"{tag[-40:]:>40} {e:>3} {tot:>11,} {pc(done)} {pc(sb)} {pc(tree)} {pc(work):>8} {pc(emit)} {pc(hold)} {pc(busy)} "
              f"{busy / args.clock / 1000:>8.1f} | " + ", ".join(f"{k} {100 * v / tot:.1f}%" for k, v in top))


if __name__ == "__main__":
    main()
