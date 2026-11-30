#!/usr/bin/env python3
"""perf_worst.py <perf.csv> <recon.csv> [--ivf clip.ivf] [--clock MHZ] [--worst N] [--frames 0,18,...]

Where the clocks of a clip's slowest frames go, from the card's own counters (decode.py --perf-tiles perf.csv
--perf-recon recon.csv). Written 2026-11-30 for K60-130: a clip's mean fps hides the frames that miss 1/60 s, and on the
standing image the key frames run 4 to 7 times the median. Companion of perf_classes.py (which groups by frame size).

Frames shown: the N slowest by block-FSM clocks, plus every intra frame (KEY / INTRA_ONLY) when --ivf is given (the
frame type and each tile's bytes come from the host's own parser, tb/obu_parser.py), plus --frames.

The transform FSM's states partition the frame's clocks (R_* sums to the frame), so its columns are a partition:
  tx work   = every R_ state but R_IDLE and R_MIW (the transform FSM doing a block: edge, intra prediction, CFL,
              dequant, inverse transform, add), split below into ITX_W, IP_W, EDGE, ADD, DQ, CFL (R_CFL_*), rest;
  R_MIW     = waiting for the mode-info write of a block;   R_IDLE = nothing for the transform FSM to do.
R_IDLE's causes are separate counters (they overlap each other and R_IDLE, read them as "at least"):
  syn       = PERF_REC (dec_top: tile busy, nothing queued, reconstruction not busy = waiting for the syntax decoders,
              which includes their waiting for host bytes);
  pred      = W_tx_waits_prediction + W_tx_waits_mc_drain (a transform block waits for its block's inter prediction);
  hold      = H_frame_state + H_fb0_window + H_row_store (dec_top holds reconstruction's next superblock from outside:
              the frame-state sideband writer, fb0's window not yet flushed, the chain's row store).
Beside them, not part of the partition:
  fb2       = H_fb2_ring (dec_top hold_fc: the filter chain, not reconstruction, held because fb2's ring has not been
              flushed; it reaches reconstruction only through the row store, i.e. through "hold");
  tail      = the frame's clocks outside T_tile_busy, in %, and outms the same in ms: the counters run from the host's
              reset of the decoder before the frame to their reading right after tile done, so this is what the host
              does between the reset and the tile row's start (registers; on a frame with default CDFs the 13,509
              register writes of the default rows, tb/host_regs.py run_tile_row) plus the reading itself;
  stall     = PERF_SYN (the syntax decoders held a finished transform block because reconstruction had not taken the
              last one: syntax waiting for reconstruction);
  push      = the host's push time as a share of the tile time (push_ms / tile_ms; the push ends when the last byte
              enters the tile FIFOs, so with the FIFOs full it measures the decoder's consumption, not the host);
  maxtile   = the largest tile's share of the frame's bytes (--ivf): the four tile engines split a frame by columns;
  half      = the larger of (first half of the tile columns, second half)'s share of the bytes: what each of two
              reconstruction stages would be fed by bytes (docs/recon-split.md on branch recon-split: stage s serves
              engines [s*TE/RS, (s+1)*TE/RS)). Bytes, not clocks: a flat frame's work follows area, not bytes.
"""
import argparse
import csv
import os
import statistics
import sys

TX_COLS = [("ITX_W", ["R_ITX_W", "R_ITX_START"]), ("IP_W", ["R_IP_W", "R_IP_START"]), ("EDGE", ["R_EDGE"]),
           ("ADD", ["R_ADD", "R_ADD_LAST", "R_ADD_LAST2", "R_ADD_LAST3", "R_ADD_LAST4"]),
           ("DQ", ["R_DQ", "R_DQ_LAST", "R_DQ_LAST2"]), ("CFL", ["R_CFL_L", "R_CFL_D", "R_CFL_D2", "R_CFL_START", "R_CFL_W"])]
FIFO_BYTES = 4 * 1024           # one engine's tile FIFO: 2^FIFO_LW = 1024 words of 4 bytes (rtl/dec_host.sv)


def frame_info(ivf):
    """{coded frame index: (type name, [bytes per tile])} from the host's parser."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tb"))
    import obu_parser as op
    d = op.Decoder(); d.feed_ivf(open(ivf, "rb").read())
    hs = [h for h in d.frame_headers if not h.show_existing_frame]
    names = {0: "KEY", 1: "INTER", 2: "INTRA_ONLY", 3: "SWITCH"}
    return {fi: (names.get(hs[fi].frame_type, str(hs[fi].frame_type)), [len(d.tiles[t][1]) for t in d.frames[fi]])
            for fi in range(len(d.frames))}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("perf"); ap.add_argument("recon")
    ap.add_argument("--ivf", help="the clip: frame types and bytes per tile from tb/obu_parser.py")
    ap.add_argument("--clock", type=float, default=80.0, help="decoder clock in MHz")
    ap.add_argument("--worst", type=int, default=10, help="how many of the slowest frames to show")
    ap.add_argument("--frames", default="", help="more frames to show, comma separated")
    ap.add_argument("--engines", type=int, default=4, help="tile engines (for the FIFO capacity)")
    args = ap.parse_args()
    p = list(csv.DictReader(open(args.perf))); r = list(csv.DictReader(open(args.recon)))
    if len(p) != len(r) or not p:
        sys.exit(f"perf_worst: {args.perf} has {len(p)} rows, {args.recon} has {len(r)}: not one run")
    for x, y in zip(p, r):
        if not x["tag"].startswith(y["frame"] + " "):
            sys.exit(f"perf_worst: rows out of step: '{x['tag']}' against '{y['frame']}'")
    n = len(p)
    info = frame_info(args.ivf) if args.ivf else {}
    if info and len(info) != n:
        sys.exit(f"perf_worst: {args.ivf} has {len(info)} coded frames, the csv {n}")
    g = lambda i, c: int(r[i].get(c) or 0)
    clk = [sum(int(v) for k, v in r[i].items() if k.startswith("B_")) for i in range(n)]
    rsum = [sum(int(v) for k, v in r[i].items() if k.startswith("R_")) for i in range(n)]
    size = [int(x["bytes"]) for x in p]; push = [float(x["push_ms"]) for x in p]; tile = [float(x["tile_ms"]) for x in p]
    ms = lambda c: c / args.clock / 1000

    # the host's push rate where it cannot be the decoder's: frames whose every tile fits its engine's FIFO
    fit = [i for i in range(n) if push[i] > 0 and (max(info[i][1]) if info else size[i] / args.engines) <= FIFO_BYTES]
    big = [i for i in range(n) if size[i] > args.engines * FIFO_BYTES * 4 and push[i] > 0]
    print(f"{os.path.basename(args.perf)}: {n} frames at {args.clock:g} MHz; frame time = block-FSM clocks; budget 16.7 ms")
    if fit:
        rate = [size[i] / push[i] for i in fit]
        print(f"host push, {len(fit)} frames whose tiles fit the {FIFO_BYTES // 1024} KB FIFOs: median {statistics.median(rate):,.0f} "
              f"bytes/ms, best {max(rate):,.0f} (frame bytes {statistics.median(size[i] for i in fit):,.0f} median); "
              f"at the median rate 16.7 ms carries {16.7 * statistics.median(rate) / 1000:,.0f} kB")
    if big:
        rate = [size[i] / push[i] for i in big]
        print(f"host push, {len(big)} frames over {args.engines * FIFO_BYTES * 4 // 1024} kB: median {statistics.median(rate):,.0f} bytes/ms, "
              f"best {max(rate):,.0f}")

    show = sorted(range(n), key=lambda i: -clk[i])[:args.worst]
    intra = [i for i in range(n) if info and info[i][0] in ("KEY", "INTRA_ONLY")]
    extra = [int(f) for f in args.frames.split(",") if f.strip()]
    rows = sorted(set(show) | set(intra) | set(extra), key=lambda i: -clk[i])

    def shares(idx):
        c = sum(clk[i] for i in idx); rs = sum(rsum[i] for i in idx)
        s = lambda cols: 100.0 * sum(g(i, k) for i in idx for k in cols) / rs
        d = {name: s(cols) for name, cols in TX_COLS}
        d["IDLE"] = s(["R_IDLE"]); d["MIW"] = s(["R_MIW"])
        d["work"] = 100.0 - d["IDLE"] - d["MIW"]
        d["rest"] = d["work"] - sum(d[name] for name, _ in TX_COLS)
        d["syn"] = 100.0 * sum(int(p[i]["rec_idle_cycles"] or 0) for i in idx) / c
        d["stall"] = 100.0 * sum(int(p[i]["syn_stall_cycles"] or 0) for i in idx) / c
        d["pred"] = 100.0 * sum(g(i, "W_tx_waits_prediction") + g(i, "W_tx_waits_mc_drain") for i in idx) / c
        d["hold"] = 100.0 * sum(g(i, k) for i in idx for k in ("H_frame_state", "H_fb0_window", "H_row_store")) / c
        d["fb2"] = 100.0 * sum(g(i, "H_fb2_ring") for i in idx) / c
        d["tail"] = 100.0 - 100.0 * sum(g(i, "T_tile_busy") for i in idx) / c
        d["mcf"] = 100.0 * sum(g(i, "B_MC_FETCH") for i in idx) / c
        d["push"] = 100.0 * sum(push[i] for i in idx) / max(1e-9, sum(tile[i] for i in idx))
        return d

    def bound(d):
        parts = {"reconstruction (tx work)": d["work"], "syntax/bytes (recon starved)": d["syn"],
                 "inter prediction": d["pred"], "reconstruction held from outside": d["hold"]}
        k = max(parts, key=parts.get)
        return f"{k} {parts[k]:.0f} %"

    hdr = (f"{'frame':>5} {'type':>6} {'bytes':>8} {'maxtile':>7} {'half':>5} {'ms':>6} {'push':>5} | {'work':>5} {'ITX_W':>5} {'IP_W':>5} "
           f"{'EDGE':>5} {'ADD':>5} {'DQ':>5} {'CFL':>5} {'rest':>5} {'MIW':>5} {'IDLE':>5} | {'syn':>5} {'pred':>5} {'hold':>5} "
           f"{'fb2':>5} {'tail':>5} {'outms':>5} {'stall':>5} {'mcf':>5} | bound")
    print(hdr)

    def line(label, typ, nbytes, maxt, half, t, d):
        print(f"{label:>5} {typ:>6} {nbytes:>8} {maxt:>7} {half:>5} {t:>6.1f} {d['push']:>5.0f} | {d['work']:>5.1f} {d['ITX_W']:>5.1f} {d['IP_W']:>5.1f} "
              f"{d['EDGE']:>5.1f} {d['ADD']:>5.1f} {d['DQ']:>5.1f} {d['CFL']:>5.1f} {d['rest']:>5.1f} {d['MIW']:>5.1f} {d['IDLE']:>5.1f} | "
              f"{d['syn']:>5.1f} {d['pred']:>5.1f} {d['hold']:>5.1f} {d['fb2']:>5.1f} {d['tail']:>5.1f} {d['tail'] * t / 100:>5.1f} {d['stall']:>5.1f} {d['mcf']:>5.1f} | {bound(d)}")

    for i in rows:
        typ, tb = info.get(i, ("?", []))
        maxt = f"{100 * max(tb) / max(1, sum(tb)):.0f} %" if tb else "?"
        h = len(tb) // 2
        half = f"{100 * max(sum(tb[:h]), sum(tb[h:])) / max(1, sum(tb)):.0f}" if len(tb) > 1 else "?"
        line(str(i), typ[:6], f"{size[i]:,}", maxt, half, ms(clk[i]), shares([i]))
    for label, idx in (("worst", show), ("intra", intra), ("all", list(range(n)))):
        if not idx:
            continue
        line(label, f"n={len(idx)}", f"{sum(size[i] for i in idx) // len(idx):,}", "", "", ms(sum(clk[i] for i in idx)) / len(idx), shares(idx))
    # per transform block: how long each step takes on the frames shown (R_SETUP counts one clock a transform block,
    # R_ITX_START one a block with residual)
    print("clocks per transform block (R_SETUP = blocks, R_ITX_START = blocks with a residual):")
    print(f"{'frame':>5} {'blocks':>8} {'w/resid':>8} {'EDGE/b':>6} {'IP_W/b':>6} {'DQ/r':>6} {'ITX_W/r':>7} {'ADD/r':>6} {'work/b':>6} {'bytes/b':>7}")
    for i in rows:
        b = g(i, "R_SETUP"); rr = g(i, "R_ITX_START")
        if not b:
            continue
        work = rsum[i] - g(i, "R_IDLE") - g(i, "R_MIW")
        per = lambda c, k: f"{g(i, c) / k:.1f}" if k else "-"
        print(f"{i:>5} {b:>8,} {rr:>8,} {per('R_EDGE', b):>6} {per('R_IP_W', b):>6} {per('R_DQ', rr):>6} {per('R_ITX_W', rr):>7} "
              f"{per('R_ADD', rr):>6} {work / b:>6.1f} {size[i] / b:>7.2f}")


if __name__ == "__main__":
    main()
