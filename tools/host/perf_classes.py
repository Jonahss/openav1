#!/usr/bin/env python3
"""perf_classes.py <perf.csv> <recon.csv> [--clock MHZ] [--bins 500,5000,20000,50000,100000]

The card's per-frame counters (decode.py --perf-tiles perf.csv --perf-recon recon.csv) by frame size class: how many
frames of each size a clip has, what share of the clip's time they take, and what the reconstruction stage does in
them. Written 2026-11-29 after nine days of tuning against a 4K clip whose median frame is 181 bytes: a clip's mean
fps says nothing about which regime it measures. Read this table for every clip before using it as a scoreboard, and
before ranking a design lever from one of its frames.

Columns: frames, share of the clip's tile time, tile ms and host push ms a frame, block-FSM clocks a frame, then
shares of those clocks: the transform FSM at work (not R_IDLE, not R_MIW), R_MIW, B_MC_FETCH, the outside holds
(frame-state writer, fb2 ring), no block record with the MC pipeline empty, a transform block waiting for prediction.
The shares overlap (they are separate counters, not a partition).
"""
import argparse
import csv
import sys


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("perf"); ap.add_argument("recon")
    ap.add_argument("--clock", type=float, default=80.0, help="decoder clock in MHz, for the fps a class alone would give")
    ap.add_argument("--bins", default="500,5000,20000,50000,100000", help="frame size class edges in bytes")
    args = ap.parse_args()
    p = list(csv.DictReader(open(args.perf))); r = list(csv.DictReader(open(args.recon)))
    if len(p) != len(r) or not p:
        sys.exit(f"perf_classes: {args.perf} has {len(p)} rows, {args.recon} has {len(r)}: not one run")
    need = ["R_IDLE", "R_MIW", "B_MC_FETCH", "H_frame_state", "H_fb2_ring", "M_idle_pipeline_empty", "W_tx_waits_prediction"]
    miss = [c for c in need if c not in r[0]]
    if miss:
        sys.exit(f"perf_classes: {args.recon} lacks {miss}")
    size = [int(x["bytes"]) for x in p]; tile = [float(x["tile_ms"]) for x in p]; push = [float(x["push_ms"]) for x in p]
    bclk = [sum(int(v) for k, v in x.items() if k.startswith("B_")) for x in r]
    n = len(p); total = sum(tile)
    print(f"{args.perf}: {n} frames, {sum(size):,} bytes, mean {sum(size) // n:,}, median {sorted(size)[n // 2]:,}; "
          f"tile time {total:.0f} ms, {total / n:.1f} ms a frame, shortest {min(tile):.1f}")
    # frame times from the card's own clocks (K60-130, Jonah 2026-11-29: a mean fps hides the frames that miss the
    # budget; every frame has to fit 1/60 s). Block-FSM clocks run from the frame's reset to its last tile's end.
    ms = [c / args.clock / 1000 for c in bclk]; srt = sorted(ms); worst = max(range(n), key=lambda i: ms[i])
    print(f"frame time on the card at {args.clock:g} MHz: mean {sum(ms) / n:.1f} ms, median {srt[n // 2]:.1f}, 95th percentile {srt[min(n - 1, int(n * 0.95))]:.1f}, "
          f"worst {ms[worst]:.1f} ({p[worst]['tag']}, {size[worst]:,} bytes); over 16.7 ms: {sum(x > 16.7 for x in ms)} of {n}, over 33.3 ms: {sum(x > 33.3 for x in ms)}, "
          f"over 100 ms: {sum(x > 100 for x in ms)}")
    edges = [0] + [int(e) for e in args.bins.split(",")] + [10 ** 12]
    print(f"{'class':>14} {'frames':>6} {'time %':>6} {'tile ms':>8} {'push ms':>8} {'clocks':>10} {'fps':>5} | {'tx work':>7} {'R_MIW':>6} {'MC fetch':>8} "
          f"{'fs hold':>7} {'fb2 hold':>8} {'no blk':>6} {'tx waits':>8}")
    for lo, hi in zip(edges, edges[1:]):
        idx = [i for i in range(n) if lo <= size[i] < hi]
        if not idx:
            continue
        m = len(idx); clk = sum(bclk[i] for i in idx)
        col = lambda c: 100.0 * sum(int(r[i][c]) for i in idx) / clk
        work = 100.0 - col("R_IDLE") - col("R_MIW")
        name = f"< {hi:,}" if lo == 0 else (f">= {lo:,}" if hi == 10 ** 12 else f"{lo:,}-{hi:,}")
        print(f"{name:>14} {m:>6} {100 * sum(tile[i] for i in idx) / total:>6.1f} {sum(tile[i] for i in idx) / m:>8.1f} {sum(push[i] for i in idx) / m:>8.1f} "
              f"{clk // m:>10,} {args.clock * 1e6 * m / clk:>5.1f} | {work:>7.1f} {col('R_MIW'):>6.1f} {col('B_MC_FETCH'):>8.1f} {col('H_frame_state'):>7.1f} "
              f"{col('H_fb2_ring'):>8.1f} {col('M_idle_pipeline_empty'):>6.1f} {col('W_tx_waits_prediction'):>8.1f}")


if __name__ == "__main__":
    main()
