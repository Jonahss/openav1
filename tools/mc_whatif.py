#!/usr/bin/env python3
"""mc_whatif.py: the inter-prediction path's clocks, frame by frame, for today's design and for candidates, from a
per-block census of the stream (tools/mc_census.py) (K60-175, docs/mc-floor.md).

  mc_whatif.py shares <prefix>...                      whole-sample motion vector census (K60-145), per clip
  mc_whatif.py check  <prefix>... --recon-csv-dir DIR --image TAG
                      the model's counters of today's design against the card's, frame by frame
  mc_whatif.py whatif <prefix>... [--eta F] [--frames-csv FILE] [--cand NAME,...] [--frames LIST]
                      each candidate's chain clocks (see ESTIMATE below) per frame of the clip, and its saving
                      against today; --frames-csv: clip, frame, candidate, stage_clocks rows for
                      tools/chip_buffer.py --stage (stage_clocks = eta x chain clocks)

<prefix> ends in the clip name: the card csv is recon_<clip>_<image>.csv.

A block's runs (rtl/recon_top.sv B_MC_PL .. B_MC_NEXT; one run = one fetch request and one pass through a filter):
per plane (chroma only when the block has chroma), per unit (the plane block; a 4:2:0 chroma block of a 4-wide or
4-high luma block is one unit per luma 4x4 unless one of them is intra), per strip of at most 64 x 64, per list (two
of a compound block). Luma runs and the chroma runs of blocks with a blend outside the filter (OBMC, inter-intra,
masked compound) or an intra block copy go to recon_top's own lane (lane A: u_rf, u_mc); the other chroma runs to
the chroma lane (u_lb). OBMC neighbour predictions, warped blocks (8 x 8 runs) and scaled references are NOT
modelled: `check` prints how many blocks have them and the counters then differ.

A run of w x h samples, unscaled, ngrp = ceil(w / 4) (rtl/mc_filt.sv, rtl/ref_fetch.sv), today:
  rows     R = h + 7                       patch rows fetched, written, filtered horizontally and read vertically
  writer   R * Qh, Qh = ceil((ngrp + 2) / 4)   word quads a row (ref_fetch's writer: four words a clock)
  H        R * Qh + 5                      the horizontal pass, a quad a clock behind the writer, 5 clocks of drain
  V        R * Qv + 9, Qv = ceil(ngrp / 4)     the vertical pass, a strip quad a clock, 9 clocks of drain
  out      h * ceil(ngrp / 2) direct (two words a clock into the frame memory; ngrp = 1: h), h * ngrp otherwise;
           none for list 0 of a compound block (parked)
Candidates change R, Qh, Qv, the drains and the output rule (CANDS below).

ESTIMATE. A block's chain is what it costs from the block FSM taking it to its last prediction sample written:
  fixed    54 + 2 bh4 (x 2 when wider than 64): the mode-info writes and the strip set-up states
  chain    per lane, the horizontal passes of its runs one after another (H + 1 each), then the tail of the last
           run with output: max(V, 12 + out) + 3; the block's chain is the longer lane's
The frame's chain clocks are the sum over its blocks. They are NOT the frame's clocks: chains of neighbouring
blocks overlap (one block ahead), and the transform side has its own time. A candidate's saving in frame clocks is
taken as eta x (chain clocks today - chain clocks of the candidate); eta is measured, by simulating the same frame
with and without the change (docs/mc-floor.md section 5 gives the frames and the spread), and a figure made with
it is the model's, not a measurement.
"""
import argparse, csv, json, sys
import numpy as np

BW = [4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64, 128, 128, 4, 16, 8, 32, 16, 64]
BH = [4, 8, 4, 8, 16, 8, 16, 32, 16, 32, 64, 32, 64, 128, 64, 128, 16, 4, 32, 8, 64, 16]
F_COMP, F_OBMC, F_LWARP, F_GWARP, F_II, F_MASK, F_CHROMA, F_IBC, F_SKIP, F_CMV, F_DIST = (1 << i for i in range(11))

# candidate rules (docs/mc-floor.md section 4). Keys:
#   skip_y   a run whose vertical phase is 0 fetches and filters h rows, not h + 7
#   skip_x   a run whose horizontal phase is 0 fetches the unit's own columns: Qh = ceil(ngrp / 4)
#   hw8      eight patch words a clock (HW8 = 1): Qh = ceil((ngrp + 2) / 8) (with skip_x: ceil(ngrp / 8))
#   out4     four words a clock out of a direct run
#   hdrain / vdrain   drain clocks of the two passes
ROW_CLOCKS = 2.45        # clocks a patch row when the fetch, not the writer, is the pace (measured, tb/test_mc_rate.py)
CANDS = {
    "today": {},
    "wy": dict(skip_y=1),
    "wx": dict(skip_x=1),
    "wxy": dict(skip_y=1, skip_x=1),
    "hw8": dict(hw8=1),
    "hw8_wxy": dict(hw8=1, skip_y=1, skip_x=1),
    "out4": dict(out4=1),
    "wxy_out4": dict(skip_y=1, skip_x=1, out4=1),
}


def load(prefix):
    J = [json.loads(l) for l in open(prefix + ".jsonl")]
    A = np.fromfile(prefix + ".bin", dtype=np.int16).reshape(-1, len(J[0]["fields"])).astype(np.int64)
    return J, A


def runs_of_frame(a, ssx=1, ssy=1):
    """The frame's runs as arrays: lane (0 = A, 1 = chroma lane), plane class (0 luma, 1 chroma), w, h, list, comp,
    out (the run has output words), direct, fx, fy (fractional phase in x / y), blk (index of the block)."""
    out = {k: [] for k in ("lane", "pl", "w", "h", "lst", "comp", "out", "direct", "fx", "fy", "blk", "n")}
    if not len(a):
        return {k: np.zeros(0, dtype=np.int64) for k in out}
    bw = np.array(BW)[a[:, 2]]; bh = np.array(BH)[a[:, 2]]
    fl = a[:, 3]
    comp = (fl & F_COMP) != 0
    blend_out = (fl & (F_OBMC | F_II | F_MASK)) != 0          # blends outside the filter: not direct, and the block stays on lane A
    ibc = (fl & F_IBC) != 0
    idx = np.arange(len(a))
    for pl in (0, 1):
        if pl == 0:
            sel = np.ones(len(a), dtype=bool); uw, uh = bw, bh; nun = np.ones(len(a), dtype=np.int64); mult = 1
            fx = [(a[:, 7] & 7) != 0, (a[:, 9] & 7) != 0]; fy = [(a[:, 6] & 7) != 0, (a[:, 8] & 7) != 0]
        else:
            sel = (fl & F_CHROMA) != 0
            # the plane block (a 4-wide luma block with chroma covers 8 luma columns: subsampled_size is 4 wide at least)
            pw = np.maximum(bw >> ssx, 4); ph = np.maximum(bh >> ssy, 4)
            cm = (fl & F_CMV) != 0
            uw = np.where(cm, bw >> ssx, pw); uh = np.where(cm, bh >> ssy, ph)
            nun = np.where(cm, a[:, 13], 1); mult = 2          # two chroma planes
            sh = 15 if ssx else 7
            fx = [(a[:, 7] & sh) != 0, (a[:, 9] & sh) != 0]
            sh = 15 if ssy else 7
            fy = [(a[:, 6] & sh) != 0, (a[:, 8] & sh) != 0]
            # per-4x4 chroma units take the neighbours' motion (not recorded): counted as fractional
            fx = [f | cm for f in fx]; fy = [f | cm for f in fy]
        # strips of at most 64 x 64: full ones and the remainders (sizes are powers of two, so every strip is min(u, 64))
        sw = np.minimum(uw, 64); sh_ = np.minimum(uh, 64)
        nst = ((uw + 63) // 64) * ((uh + 63) // 64) * nun * mult
        for l in (0, 1):
            s = sel & (comp if l else np.ones(len(a), dtype=bool))
            out["lane"].append(np.where((pl == 1) & ~blend_out[s] & ~ibc[s], 1, 0))
            out["pl"].append(np.full(s.sum(), pl)); out["w"].append(sw[s]); out["h"].append(sh_[s]); out["lst"].append(np.full(s.sum(), l))
            out["comp"].append(comp[s].astype(np.int64))
            out["out"].append((~comp[s] | (l == 1)).astype(np.int64))
            out["direct"].append((~blend_out[s] & (sw[s] != 2)).astype(np.int64))
            out["fx"].append(fx[l][s].astype(np.int64)); out["fy"].append(fy[l][s].astype(np.int64))
            out["blk"].append(idx[s]); out["n"].append(nst[s])
    return {k: np.concatenate(v) for k, v in out.items()}


def costs(r, cand):
    """Per-run clocks under a candidate's rules (arrays, one entry per run class; multiply by r['n'])."""
    w, h = r["w"], r["h"]
    ngrp = (w + 3) // 4
    wy = (r["fy"] == 0) & bool(cand.get("skip_y")); wx = (r["fx"] == 0) & bool(cand.get("skip_x"))
    R = np.where(wy, h, h + 7)
    nw = np.where(wx, ngrp, ngrp + 2)
    per = 8 if cand.get("hw8") else 4
    Qh = (nw + per - 1) // per
    Qv = (ngrp + 3) // 4
    wr = R * Qh
    # the horizontal pass follows the writer, and the writer the rows as the memory delivers them: RING rows in
    # flight, each back ROW_LAT clocks after its address (tb/test_mc_rate.py: 2.45 clocks a row at RING 16, latency 32)
    H = np.ceil(R * np.maximum(Qh, cand.get("row_clocks", ROW_CLOCKS))).astype(np.int64) + cand.get("hdrain", 5)
    V = R * Qv + cand.get("vdrain", 9)
    per_o = 4 if cand.get("out4") else 2
    o = np.where(r["direct"] == 1, h * ((ngrp + per_o - 1) // per_o), h * ngrp) * r["out"]
    return dict(rows=R, wr=wr, H=H, V=V, out=o)


def frame_work(a, cand):
    r = runs_of_frame(a)
    c = costs(r, cand)
    res = {}
    for lane, nm in ((0, "A"), (1, "C")):
        m = r["lane"] == lane
        for k, v in c.items():
            res[f"{nm}_{k}"] = int((v[m] * r["n"][m]).sum())
        res[f"{nm}_runs"] = int(r["n"][m].sum())
    res["blocks"] = len(a)
    return res


def chain_clocks(a, cand):
    """(fixed, chain) of a frame: the per-block fixed clocks and the chain clocks (ESTIMATE in the header), summed."""
    if not len(a):
        return 0, 0
    r = runs_of_frame(a); c = costs(r, cand)
    nb = len(a)
    Hs = np.zeros((2, nb)); tail = np.zeros((2, nb))
    for lane in (0, 1):
        mk = r["lane"] == lane
        np.add.at(Hs[lane], r["blk"][mk], (c["H"][mk] + 1) * r["n"][mk])
        np.maximum.at(tail[lane], r["blk"][mk], np.where(r["out"][mk] == 1, np.maximum(c["V"][mk], 12 + c["out"][mk]) + 3, 0))
    bh4 = np.array(BH)[a[:, 2]] // 4; bw4 = np.array(BW)[a[:, 2]] // 4
    f = 54 + 2 * bh4 * np.where(bw4 > 16, 2, 1)
    return int(f.sum()), int(np.maximum(Hs[0] + tail[0], Hs[1] + tail[1]).sum())


def cmd_whatif(a):
    names = a.cand.split(",") if a.cand else list(CANDS)
    only = [int(x) for x in a.frames.split(",")] if a.frames else None
    rows = []
    for prefix in a.prefix:
        J, A = load(prefix)
        clip = clip_of(prefix)
        tot = {n: 0 for n in names}; fx = 0
        for j in J:
            x = A[j["first"]:j["first"] + j["n"]]
            per = {}
            for n in names:
                f, ch = chain_clocks(x, CANDS[n])
                per[n] = ch; tot[n] += ch
                rows.append((clip, j["frame"], n, int(round(a.eta * ch))))
            fx += f
            if only and j["frame"] in only:
                print(f"{clip} frame {j['frame']}: {len(x)} inter blocks, fixed {f:,}; chain clocks " + ", ".join(f"{n} {per[n]:,}" for n in names))
        nf = len(J)
        print(f"{clip}: {nf} frames; per frame: fixed {fx / nf:,.0f}, chain clocks today {tot[names[0]] / nf:,.0f}; eta {a.eta}")
        for n in names:
            d = tot[names[0]] - tot[n]
            print(f"  {n:10s} chain {tot[n] / nf:12,.0f} ({100 * tot[n] / max(tot[names[0]], 1):5.1f} %)   chain cut {d / nf:10,.0f}   model: frame clocks saved {a.eta * d / nf:10,.0f} a frame")
    if a.frames_csv:
        with open(a.frames_csv, "w") as f:
            f.write("clip,frame,candidate,stage_clocks\n")
            for r in rows:
                f.write(",".join(str(v) for v in r) + "\n")


def clip_of(prefix):
    return prefix.rstrip("/").split("/")[-1].replace("census_", "")


def card_rows(a, prefix):
    rows = list(csv.DictReader(open(f"{a.recon_csv_dir}/recon_{clip_of(prefix)}_{a.image}.csv")))
    return [{k: int(v) for k, v in x.items() if k != "frame"} for x in rows]


def cmd_shares(a):
    for prefix in a.prefix:
        J, A = load(prefix)
        T = {}
        def add(k, v): T[k] = T.get(k, 0) + int(v)
        for j in J:
            x = A[j["first"]:j["first"] + j["n"]]
            add("picture", j["w"] * j["h"])
            if not len(x):
                continue
            area = np.array(BW)[x[:, 2]] * np.array(BH)[x[:, 2]]
            fl = x[:, 3]
            comp = (fl & F_COMP) != 0; oth = (fl & (F_OBMC | F_LWARP | F_GWARP | F_II | F_MASK | F_IBC)) != 0
            x0 = (x[:, 7] & 7) == 0; y0 = (x[:, 6] & 7) == 0; x1 = (x[:, 9] & 7) == 0; y1 = (x[:, 8] & 7) == 0
            c0 = ((x[:, 7] & 15) == 0) & ((x[:, 6] & 15) == 0)
            s = ~comp & ~oth; c = comp & ~oth
            add("inter", area.sum()); add("single", area[s].sum()); add("other (OBMC, warp, inter-intra, masked, block copy)", area[oth].sum())
            add("single, x whole", area[s & x0].sum()); add("single, y whole", area[s & y0].sum()); add("single, both whole", area[s & x0 & y0].sum())
            add("single, both whole in chroma too", area[s & c0].sum()); add("single, zero vector", area[s & (x[:, 6] == 0) & (x[:, 7] == 0)].sum())
            add("compound", area[c].sum()); add("compound, both lists whole", area[c & x0 & y0 & x1 & y1].sum())
            # per list (a compound block's two predictions counted apart): predicted samples by the phase of their run
            for l, (xx, yy) in enumerate(((x0, y0), (x1, y1))):
                m = ~oth & (comp if l else np.ones(len(x), dtype=bool))
                add("predictions (luma samples per list)", area[m].sum())
                add("predictions, x whole", area[m & xx].sum()); add("predictions, y whole", area[m & yy].sum())
                add("predictions, both whole", area[m & xx & yy].sum()); add("predictions, neither whole", area[m & ~xx & ~yy].sum())
        print(f"{clip_of(prefix)}: {len(J)} frames")
        for k, v in T.items():
            base = T["predictions (luma samples per list)"] if k.startswith("predictions") else T["picture"]
            print(f"  {k:52s} {100 * v / base:6.1f} % of {'the predictions' if k.startswith('predictions') else 'the picture samples'}")


CHECKS = (("blocks", "B_MC_INIT"), ("A_wr", "M_patch_writes"), ("A_V", "M_filt_v_busy"), ("C_V", "M_lb_v_busy"), ("A_out", "M_filt_out_clocks"))


def cmd_check(a):
    for prefix in a.prefix:
        J, A = load(prefix)
        card = card_rows(a, prefix)
        tot = {k: [0, 0, 0, 0] for k, _ in CHECKS}                 # model, card, frames equal, worst relative difference
        unm = 0
        for j in J:
            x = A[j["first"]:j["first"] + j["n"]]
            unm += int(((x[:, 3] & (F_OBMC | F_LWARP | F_GWARP | F_IBC)) != 0).sum()) if len(x) else 0
            w = frame_work(x, CANDS["today"]); c = card[j["frame"]]
            w["strips"] = w["A_runs"] + w["C_runs"]
            for k, ck in CHECKS:
                t = tot[k]; t[0] += w[k]; t[1] += c[ck]; t[2] += (w[k] == c[ck])
                if c[ck]:
                    t[3] = max(t[3], abs(w[k] - c[ck]) / c[ck])
            if a.verbose:
                print(j["frame"], {k: (w[k], c[ck]) for k, ck in CHECKS})
        print(f"{clip_of(prefix)}: {len(J)} frames; blocks with OBMC / warp / block copy (not modelled): {unm}")
        for k, ck in CHECKS:
            t = tot[k]
            print(f"  {k:7s} vs {ck:20s} model {t[0]:14,d} card {t[1]:14,d} ratio {t[0] / max(t[1], 1):.5f}  equal on {t[2]} of {len(J)} frames, worst frame off by {100 * t[3]:.2f} %")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("shares", "check", "whatif")); ap.add_argument("prefix", nargs="+")
    ap.add_argument("--recon-csv-dir"); ap.add_argument("--image"); ap.add_argument("--frames-csv"); ap.add_argument("--cand")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--eta", type=float, default=1.0, help="frame clocks saved per chain clock cut (measured; see ESTIMATE)")
    ap.add_argument("--frames", help="whatif: also print these frames' chain clocks (comma list)")
    a = ap.parse_args()
    {"shares": cmd_shares, "check": cmd_check, "whatif": cmd_whatif}[a.cmd](a)


if __name__ == "__main__":
    main()
