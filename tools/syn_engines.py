#!/usr/bin/env python3
"""syn_engines.py <syntax.csv> [--clock MHZ]

Each tile engine's syntax FSMs over a tile row, from a simulation's TS_PERF_SYN file (tb/test_dec_host_inter.py:
tag, engine, fsm, state, clocks as deltas from the row's start to its tile done). The card has one counter for all
engines (PERF_SYN, "syntax held a transform block for reconstruction"); this splits the row per engine.

Per engine, the tile FSM's states partition the row's clocks:
  done      = T_IDLE + T_DONE (the engine has finished its tile, or not started);
  sb        = T_SB (a superblock start, including sb_hold: its band of the motion field / segment map not in);
  blk       = T_BLK_W (the block FSM runs a block), split by the block FSM's states into
      emit  = S_TX_EMIT (a transform block's record offered, waiting for reconstruction's tx_ack: the engine waiting
              for reconstruction),
      hold  = S_HOLD (a palette block waiting for blk_ack),
      work  = every other block state (symbol decoding through msac, contexts, neighbour reads; the byte FIFO running
              dry would also show here, inside the symbol waits);
  tree      = the partition states (T_NODE, T_NB_W, T_PART_W, T_PEEK_W, T_BOOL_W, T_CHILD, T_PUSH_ROOT, T_LR_W, ...).
busy = sb + tree + blk work: what the engine needs with reconstruction never in its way (an upper bound of its own
work: the symbol waits also hold any time the bytes ran dry).
"""
import argparse
import collections
import csv


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv"); ap.add_argument("--clock", type=float, default=80.0)
    args = ap.parse_args()
    d = collections.defaultdict(lambda: collections.defaultdict(int))
    for r in csv.DictReader(open(args.csv)):
        d[(r["tag"], int(r["engine"]))][(r["fsm"], r["state"])] += int(r["clocks"])
    print(f"{'tag':>40} {'eng':>3} {'row clocks':>11} {'done':>6} {'sb':>6} {'tree':>6} {'blk work':>8} {'emit':>6} {'hold':>6} "
          f"{'busy':>6} {'busy ms':>8} | top block states")
    for (tag, e), s in sorted(d.items()):
        tile = {k[1]: v for k, v in s.items() if k[0] == "tile"}; blk = {k[1]: v for k, v in s.items() if k[0] == "blk"}
        tot = sum(tile.values()) or 1
        done = tile.get("T_IDLE", 0) + tile.get("T_DONE", 0); sb = tile.get("T_SB", 0); bw = tile.get("T_BLK_W", 0)
        tree = tot - done - sb - bw
        emit = blk.get("S_TX_EMIT", 0); hold = blk.get("S_HOLD", 0)
        work = max(0, bw - emit - hold)
        busy = sb + tree + work
        pc = lambda v: f"{100 * v / tot:5.1f}%"
        top = sorted(((k, v) for k, v in blk.items() if k not in ("S_IDLE", "S_TX_EMIT", "S_HOLD")), key=lambda kv: -kv[1])[:5]
        print(f"{tag[-40:]:>40} {e:>3} {tot:>11,} {pc(done)} {pc(sb)} {pc(tree)} {pc(work):>8} {pc(emit)} {pc(hold)} {pc(busy)} "
              f"{busy / args.clock / 1000:>8.1f} | " + ", ".join(f"{k} {100 * v / tot:.1f}%" for k, v in top))


if __name__ == "__main__":
    main()
