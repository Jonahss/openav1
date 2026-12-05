#!/usr/bin/env python3
"""perf_budget.py <perf.csv> <recon.csv> [--clock MHZ] [--bins ...] [--worst N] [--whatif]

Where a clip's frame time goes, as a PARTITION of each frame's clocks as far as the card's counters allow (decode.py
--perf-tiles perf.csv --perf-recon recon.csv). Written 2026-12-04 for the batch-8 ranking (task 622): perf_classes.py
prints separate counters that overlap; this one assigns every clock of a frame to one bucket.

Frame clocks C = the block FSM's states summed (B_*), from the host's reset before the frame to the counters' reading
after tile done; the transform FSM's states (R_*) sum to the same clocks within one readout (checked per frame here:
the script stops if they differ by more than 20,000 clocks). The buckets:
  work  = the transform FSM in any state but R_IDLE and R_MIW (edge, intra prediction, CfL, palette, dequant, inverse
          transform, add: reconstruction's own work)
  miw   = R_MIW (the transform FSM waiting for the mode-info writer)
  and R_IDLE split by recon_top's and dec_top's wait counters, each of which counts only clocks of R_IDLE or (tail)
  outside the tile:
  pred  = W_tx_waits_prediction + W_tx_waits_mc_drain (R_IDLE with a transform block at the head whose block's inter
          prediction has not landed, or whose MC output has not drained)
  syn   = PERF_REC (dec_top: tile busy, the current engine's event queue empty, reconstruction not busy: waiting for
          the syntax engine the arbiter is on, including any wait of that engine for bytes)
  hold  = H_frame_state + H_fb0_window + H_row_store (reconstruction held from outside)
  tail  = C - T_tile_busy (the host's register writes before the tile row starts, the reading after)
  rest  = R_IDLE - pred - syn - hold - tail: idle clocks no counter names (queue empty while the block FSM is busy,
          i.e. a block's prediction running with none of its transform blocks offered yet; a superblock start at the
          head; the clock-late registration of the counters). The script stops if rest is negative on any frame
          (the buckets would overlap).
Beside the partition: nothing = W_nothing_offered - tail (the event queue empty in the tile, whatever the FSMs do: an
upper bound of the syntax wait including the clocks in "rest" where the block FSM was busy), stall = PERF_SYN (the
syntax engine holding a finished transform block because reconstruction has not taken the last one).

--whatif: for each bucket, the clip's fps and worst frame if that bucket's clocks were removed from every frame, and
if they were halved. This is a BOUND (the most removing it can give): it assumes no other wait grows in its place,
which is false wherever two limits interleave (the per-engine simulation says how much).
--stage FILE: the same kind of bound for reconstruction designs priced by tools/recon_whatif.py (--frames-csv FILE):
each frame less the stage clocks the candidate saves; it stops unless the model's "today" equals the card's work + miw.
"""
import argparse
import csv
import sys

BUCKETS = ["work", "miw", "pred", "syn", "hold", "tail", "rest"]


def frames(perf, recon):
    p = list(csv.DictReader(open(perf))); r = list(csv.DictReader(open(recon)))
    if len(p) != len(r) or not p:
        sys.exit(f"perf_budget: {perf} has {len(p)} rows, {recon} has {len(r)}: not one run")
    out = []
    for x, y in zip(p, r):
        if not x["tag"].startswith(y["frame"] + " "):
            sys.exit(f"perf_budget: rows out of step: '{x['tag']}' against '{y['frame']}'")
        g = lambda k: int(y.get(k) or 0)
        c = sum(int(v) for k, v in y.items() if k.startswith("B_"))
        rs = sum(int(v) for k, v in y.items() if k.startswith("R_"))
        if abs(c - rs) > 20000:
            sys.exit(f"perf_budget: {y['frame']}: block FSM {c} clocks, transform FSM {rs}: not one frame's clocks")
        d = {"tag": y["frame"], "bytes": int(x["bytes"]), "C": c}
        d["work"] = rs - g("R_IDLE") - g("R_MIW"); d["miw"] = g("R_MIW")
        d["pred"] = g("W_tx_waits_prediction") + g("W_tx_waits_mc_drain")
        d["syn"] = int(x["rec_idle_cycles"] or 0)
        d["hold"] = g("H_frame_state") + g("H_fb0_window") + g("H_row_store")
        d["tail"] = c - g("T_tile_busy")
        d["rest"] = g("R_IDLE") - d["pred"] - d["syn"] - d["hold"] - d["tail"]
        if d["rest"] < 0:
            sys.exit(f"perf_budget: {y['frame']}: the idle buckets sum past R_IDLE by {-d['rest']}: they overlap")
        # the partition is of rs; put the readout difference into rest so the buckets sum to C exactly
        d["rest"] += c - rs
        d["nothing"] = g("W_nothing_offered") - d["tail"]
        d["stall"] = int(x["syn_stall_cycles"] or 0)
        d["ip"] = g("R_IP_W") + g("R_IP_START") + g("R_EDGE") + sum(g(k) for k in ("R_CFL_L", "R_CFL_D", "R_CFL_D2", "R_CFL_START", "R_CFL_W", "R_PAL", "R_PAL_LAST"))
        d["itx"] = g("R_ITX_W") + g("R_ITX_START") + sum(g(k) for k in ("R_DQ", "R_DQ_LAST", "R_DQ_LAST2"))
        out.append(d)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("perf"); ap.add_argument("recon")
    ap.add_argument("--clock", type=float, required=True, help="decoder clock in MHz (the image's build log, MMCM line)")
    ap.add_argument("--bins", default="500,5000,20000,50000,100000")
    ap.add_argument("--worst", type=int, default=20)
    ap.add_argument("--whatif", action="store_true")
    ap.add_argument("--stage", help="tools/recon_whatif.py whatif --frames-csv output: frame times under each candidate")
    a = ap.parse_args()
    fr = frames(a.perf, a.recon); n = len(fr)
    ms = lambda c: c / a.clock / 1000
    total = sum(d["C"] for d in fr)
    print(f"{a.perf}: {n} frames at {a.clock:g} MHz: {n / (ms(total) / 1000):.1f} fps from the block-FSM clocks, "
          f"mean {ms(total) / n:.1f} ms, worst {ms(max(d['C'] for d in fr)):.1f} ms; over 16.7 ms: {sum(ms(d['C']) > 16.7 for d in fr)}")
    hdr = (f"{'class':>16} {'frames':>6} {'time%':>6} {'ms':>6} | " + " ".join(f"{b:>5}" for b in BUCKETS) +
           f" | {'ip':>5} {'itx':>5} | {'nothg':>5} {'stall':>5}")

    def row(name, idx):
        c = sum(fr[i]["C"] for i in idx)
        s = lambda k: 100.0 * sum(fr[i][k] for i in idx) / c
        print(f"{name:>16} {len(idx):>6} {100.0 * c / total:>6.1f} {ms(c) / len(idx):>6.1f} | " + " ".join(f"{s(b):>5.1f}" for b in BUCKETS) +
              f" | {s('ip'):>5.1f} {s('itx'):>5.1f} | {s('nothing'):>5.1f} {s('stall'):>5.1f}")

    print("shares of the clocks in %; the seven buckets sum to 100; ip / itx are parts of work; nothg / stall are beside the partition")
    print(hdr)
    edges = [0] + [int(e) for e in a.bins.split(",")] + [10 ** 12]
    for lo, hi in zip(edges, edges[1:]):
        idx = [i for i in range(n) if lo <= fr[i]["bytes"] < hi]
        if idx:
            row(f"< {hi:,}" if lo == 0 else (f">= {lo:,}" if hi == 10 ** 12 else f"{lo:,}-{hi:,}"), idx)
    worst = sorted(range(n), key=lambda i: -fr[i]["C"])[:a.worst]
    row(f"worst {a.worst}", worst)
    row("all", list(range(n)))
    print(f"the {a.worst} worst frames:")
    print(hdr.replace("  class", "  frame"))
    for i in worst:
        row(fr[i]["tag"].split()[-1] + f" {fr[i]['bytes'] // 1000}k", [i])
    if a.stage:
        # candidates of tools/recon_whatif.py (--frames-csv): each frame shortened by the stage clocks the candidate
        # saves against "today"; today's modelled stage must equal the card's work + miw per frame, or this stops
        clip = a.perf.rsplit("/", 1)[-1][len("perf_"):].rsplit("_u200", 1)[0]
        st = {}
        for x in csv.DictReader(open(a.stage)):
            if x["clip"] == clip:
                st.setdefault(x["candidate"], {})[int(x["frame"])] = int(x["stage_clocks"])
        if "today" not in st:
            sys.exit(f"perf_budget: {a.stage} has no 'today' rows for {clip}")
        num = [int(d["tag"].split()[-1]) for d in fr]
        dev = [abs(st["today"][k] - (d["work"] + d["miw"])) / max(1, d["work"] + d["miw"]) for k, d in zip(num, fr)]
        print(f"stage candidates ({a.stage}): today's model against the card's work + miw: largest deviation {100 * max(dev):.2f} % of a frame's stage clocks")
        if max(dev) > 0.03:
            sys.exit("perf_budget: the stage model does not reproduce the card (over 3 % on a frame): no ranking from it")
        print("what-if BOUNDS (frame clocks less the stage clocks the candidate saves; waits assumed not to grow): clip fps, worst frame ms, frames over 16.7 ms")
        for name, v in sorted(st.items(), key=lambda kv: kv[0] != "today"):
            t = [d["C"] - (st["today"][k] - v[k]) for k, d in zip(num, fr)]
            saved = 100.0 * (1 - sum(v[k] for k in num) / sum(st["today"][k] for k in num))
            print(f"  {name:>24}: stage {saved:5.1f} % fewer clocks; {n / (ms(sum(t)) / 1000):5.1f} fps, worst {ms(max(t)):6.1f} ms, "
                  f"over 16.7 ms {sum(ms(x) > 16.7 for x in t):>3} of {n}")
    if a.whatif:
        print("what-if BOUNDS (bucket removed / halved on every frame, nothing else changing): clip fps, worst frame ms, frames over 16.7 ms")
        for b in BUCKETS:
            for f, lab in ((1.0, "gone"), (0.5, "halved")):
                t = [d["C"] - f * d[b] for d in fr]
                print(f"  {b:>5} {lab:>6}: {n / (ms(sum(t)) / 1000):5.1f} fps, worst {ms(max(t)):6.1f} ms, over 16.7 ms {sum(ms(x) > 16.7 for x in t):>3} of {n}")


if __name__ == "__main__":
    main()
