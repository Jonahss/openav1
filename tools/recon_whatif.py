#!/usr/bin/env python3
"""recon_whatif.py: the reconstruction stage's clocks, frame by frame, for today's design and for candidate designs,
from a per-block census of whole clips (K60-136, docs/recon-whatif.md).

Inputs
  <prefix>.bin / <prefix>.jsonl   tools/tx_census.py blocks <clip.ivf> <prefix>: one record per transform block in the
                                  order the reconstruction FSM (rtl/recon_top.sv) takes them
  recon_<clip>_<image>.csv        the card's per-frame state counters (decode.py --perf-recon), for the baseline check
  candidate files                 tools/recon_candidates/*.json (format below)

  recon_whatif.py check  <prefix>... --recon-csv-dir DIR [--image TAG] [--base FILE]     baseline vs card, per state
  recon_whatif.py whatif <prefix>... --recon-csv-dir DIR [--image TAG] [--base FILE] --cand FILE... [--cand-dir DIR]
                        [--frames-csv FILE]   (each frame's stage clocks per candidate, for tools/host/perf_budget.py --stage)
  tools/recon_whatif.py frame <census prefix> <frame> --cand FILE [--sim-csv recon.csv]
                        one frame state by state: the model with the candidate's rules, and beside it the counters of
                        a simulation of that frame (bin/whatif_frame.sh --card leaves logs/whatif-<tag>-recon.csv)

--base FILE: the candidate file that describes the design of image TAG (the card's counters are compared with it and
the candidates are ranked against it); without it the baseline is the design of u200-k4rb80-3bc7c9a, before any
candidate landed. For u200-k4b490-5e4978b and later: tools/recon_candidates/T_landed.json.

<prefix> ends in the clip name (census_<clip> or <clip>): the card csv is recon_<clip>_<image>.csv.

Cost rules of today's design (each read from the RTL; the check subcommand compares every one with the card):
  R_SETUP 1 a transform block; R_RESID 1 (every block but inter-intra predictions)
  R_PAL w*h, R_PAL_LAST 1 (palette blocks)
  R_EDGE (w+h)/4 + (w+h) + 4 (intra blocks but palette: above row in groups of 4, left column + corner one a clock,
         3 clocks of pipeline drain)
  R_IP_W 6 + setup + w*h/4 (ipred.sv: start register, S_SETUP, S_PIX four pixels a clock, S_DRAIN, S_DONE, done seen),
         filter-intra adds w*h/8 (a patch clock on even rows); DC with an edge adds ceil(n/8) + 1 (n = edge samples
         summed); a directional mode with enable_intra_edge_filter and an angle other than 90 / 180 adds S_CORNER 1,
         S_EF_PRE 1 (an edge exists), per existing side numPx clocks if its filter strength > 0 (else 1), the
         upsampling steps (above: up_n + 1 or 1, left: up_n + 2 or 1)
  R_CFL_L (h << ssy) * (w << ssx) + 1, R_CFL_D w*h + 1, R_CFL_D2 1, R_CFL_W 2*w*h + 3 (cfl.sv: load + emit)
  R_DQ eob + 2, R_DQ_LAST / R_DQ_LAST2 / R_ITX_START 1 each, R_ITX_W itx2d + 2,
  R_ADD w*h/4, R_ADD_LAST..R_ADD_LAST4 1 each (blocks with a residual)
  R_FIN h/4 (one row of 4x4 units a clock)
  R_MIW max(1, A_prev - W + 1): the mode-info writer (mi_store.sv) takes the previous transform block's area in 4x4
         units (A_prev) one a clock, starting the clock after that block left R_MIW; this block reaches R_MIW W clocks
         after it (W = its clocks from R_SETUP to R_FIN, plus R_IDLE clocks beyond the one every block spends, taken
         as 0 here: an upper bound, see the check)
  R_IDLE not modelled: the stage waits for something outside it (a block record, the prediction of an inter block,
         MC drain); the card's clocks are carried through unchanged.
  itx2d (fits all 120 sizes x 1D-class combinations of test_itx2d exactly): 1 + row pass + column pass; a pass of
  count vectors of length N, real of them transformed (rows >= 32 are zero), is
    stream (identity, ADST4, WHT): count + 5
    engine: ceil(real / g) * (2 + L) + 2 * real + ceil((count - real) / g) + (count - real), g = 64 / N,
            L = DCT4..64 3/5/7/9/11, ADST8 6, ADST16 8 (itx_lvl levels)

Candidate file (JSON): {"name": "...", "desc": "...", "include": ["other.json", ...], "rules": {...}}; included files
are applied first, then the rules (later ones override). Rules, each optional (default = today's design):
  "ip_px":       pixels a clock in S_PIX for every intra mode (4 today; ceil(w / px) clocks a row)
  "ip_const_px": pixels a clock for modes whose output is constant along a row (DC incl. CfL's DC, H_PRED at
                 angle 180); an integer, or "row" (a whole row a clock)
  K60-172 (docs/intra-throughput.md), all optional:
  "ip_fi_px":    pixels a clock of a filter-intra block (default: ip_px; the built predictor keeps 4, a patch a clock)
  "ip_v_px":     pixels a clock of V_PRED at angle 90 (two edge reads a lane, both on the above row)
  "ip_fixed":    clocks of R_IP_W outside setup and pixels (6 today)
  "ip_dc_setup": clocks of the DC edge sum when an edge exists (today ceil(n / 8) + 1; 1 = the sum is formed while
                 the edges are loaded and only the division is left)
  "itx_rows":    "all" (today) or "extent": the row pass transforms only rows 0..rext-1 (rext = last row a scan
                 position < eob touches), rows below it are masked as zero, not stored (today rows >= 32 are stored
                 as zeros at one clock a row); the column pass is unchanged (spec order: the row pass output is dense)
  "itx_pass_scale": {"32": f, "64": f}: a pass whose vectors have length N costs f times today's
  "itx_overlap": k (rows a clock in and out of the engine, 1 or more): the engine pass as a three-stage pipeline, a
                 group loading while the one before is in the engine and the one before that is stored: a group
                 every max(ceil(G / k), 2 + L) clocks after the first (G rows a group), not G + 2 + L + G
  "itx_dc_only": clocks of R_ITX_W for blocks with eob = 1 (a fixed cost; today itx2d + 2)
  "edge_need":   1 = K60-173: only the edge samples the prediction reads are loaded (above w, + h for a directional
                 mode below 90 degrees; left h, + w above 180 degrees): R_EDGE = above / 4 + left + 4
  "cfl_el":      K60-174's CfL with this many pixels a clock out (4 or 8): the luma read in runs of 16 and subsampled
                 as it arrives, R_CFL_L = h * max(1, (w << ssx) / 16) * (1 + ssy) + 3; the DC taken from the
                 predictor as a value (no R_CFL_D / R_CFL_D2, and the block's R_IP_W has no pixel clocks);
                 R_CFL_W = h * ceil(w / el) + 5
  K60-135 (docs/itx-fast.md), all optional:
  "itx_pipe":    true: the engine pass with the loader, the engine and the store side by side: a pass of m groups
                 (sizes s_0 .. s_m-1, all but the last 64 / N) costs
                 s_0 + 3 + (m - 1) * max(64 / N, Lv) + Lv + s_m-1, Lv = the engine's levels (L - 1: DCT4..64
                 2/4/6/8/10, ADST8 5, ADST16 7). One group: 2 s + Lv + 3, the same as today.
  "itx_engines": E (with itx_pipe): E level engines take the groups in turn, the group period becomes
                 max(64 / N, Lv / E) (load and store still one vector a clock); "itx_engines_maxn": the largest N the
                 extra engines serve (a small second engine: 16)
  "itx_load_k" / "itx_store_k": vectors a clock into / out of the engine (with itx_pipe; 1 today)
  "itx_unrolled": {"stage": 1 or 2, "adst": true or false, "maxn": N}: DCT passes (and ADST8 / ADST16 with "adst")
                 through an unrolled network, one vector a clock like today's stream passes: count + 4 + ceil(Lv / stage);
                 with "maxn" only passes of vectors up to N points (the others stay on the level engine: 32 = the
                 64-point transform left folded). rtl/itx2d.sv with ITX_UNROLL = 1 is {"stage": 1, "adst": true}
  "itx_col_flat": clocks of the column pass of a block whose coefficients are all in row 0 (rext = 1) with a DCT
                 column transform and w <= 32: every column is Round2(2896 x, 12) of its one input, the same for all
                 rows (the 32 pre-scale multipliers of the row load do it)
  "itx_dc":      clocks of both passes together for a block with eob = 1 and DCT in both directions (one value for
                 the whole block); "itx_dc_rect": the same for a rectangular 2:1 block, which has a pre-scale
                 (default: as itx_dc)
  "itx_row_hidden": true: the row pass costs nothing (a bound for a design with a second engine and transpose memory
                 that runs block n + 1's dequantisation and row pass under block n's column pass and add)
  "itx_fixed":   clocks of R_ITX_W outside the two passes (3 today: start seen, S_DONE, done seen)
  "dq_tail":     how many of the one-clock states R_DQ_LAST2 and R_ITX_START remain (2 today)
  "edge_scale":  factor on R_EDGE
  "cfl_scale":   factor on R_CFL_L, R_CFL_D and R_CFL_W (a sensitivity, like edge_scale: CfL's load, DC and emit
                 at 1 / f of today's clocks)
  "add_px":      pixels a clock in R_ADD (4 today)
  "miw":         "unit" (today, one 4x4 unit a clock), "row" (one row of units a clock) or "free"
"""
import argparse
import csv
import json
import math
import sys
from pathlib import Path

import numpy as np

TX_W = np.array([4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64])
TX_H = np.array([4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16])
# 1D class per direction as rtl/itx2d.sv decodes tx_type: 0 DCT, 1 ADST, 2 identity; 16 = WHT (lossless)
ROW_CLS = np.full(17, 2); COL_CLS = np.full(17, 2)
for _t in (0, 1, 4, 11): ROW_CLS[_t] = 0
for _t in (2, 3, 5, 6, 7, 8, 13, 15): ROW_CLS[_t] = 1
for _t in (0, 2, 5, 10): COL_CLS[_t] = 0
for _t in (1, 3, 4, 6, 7, 8, 12, 14): COL_CLS[_t] = 1
ROW_CLS[16] = COL_CLS[16] = 3
LAT = {(0, 4): 3, (0, 8): 5, (0, 16): 7, (0, 32): 9, (0, 64): 11, (1, 8): 6, (1, 16): 8}

STATES = ["R_SETUP", "R_PAL", "R_PAL_LAST", "R_EDGE", "R_IP_START", "R_IP_W", "R_CFL_L", "R_CFL_D", "R_CFL_D2",
          "R_CFL_START", "R_CFL_W", "R_RESID", "R_DQ", "R_DQ_LAST", "R_DQ_LAST2", "R_ITX_START", "R_ITX_W", "R_ADD",
          "R_ADD_LAST", "R_ADD_LAST2", "R_ADD_LAST3", "R_ADD_LAST4", "R_FIN", "R_MIW"]
GROUPS = [("SETUP+RESID", ["R_SETUP", "R_RESID"]), ("PAL", ["R_PAL", "R_PAL_LAST"]), ("EDGE", ["R_EDGE"]),
          ("IP_W", ["R_IP_START", "R_IP_W"]), ("CFL", ["R_CFL_L", "R_CFL_D", "R_CFL_D2", "R_CFL_START", "R_CFL_W"]),
          ("DQ", ["R_DQ", "R_DQ_LAST", "R_DQ_LAST2", "R_ITX_START"]), ("ITX_W", ["R_ITX_W"]),
          ("ADD", ["R_ADD", "R_ADD_LAST", "R_ADD_LAST2", "R_ADD_LAST3", "R_ADD_LAST4"]), ("FIN", ["R_FIN"]),
          ("MIW", ["R_MIW"])]


# ------------------------------------------------------------------------------------------------- census input
def load_census(prefix):
    frames = [json.loads(ln) for ln in open(prefix + ".jsonl")]
    fields = frames[0]["fields"]
    raw = np.fromfile(prefix + ".bin", dtype=np.int16).reshape(-1, len(fields)).astype(np.int64)
    blk = {f: raw[:, i] for i, f in enumerate(fields)}
    n = sum(f["n"] for f in frames)
    if n != raw.shape[0]:
        sys.exit(f"recon_whatif: {prefix}: index says {n} records, .bin holds {raw.shape[0]}")
    return frames, blk


def clip_name(prefix):
    name = Path(prefix).name
    return name[len("census_"):] if name.startswith("census_") else name


def read_card(path):
    rows = {}
    for r in csv.DictReader(open(path)):
        rows[int(r["frame"].rsplit(" ", 1)[1])] = {k: int(v) for k, v in r.items() if k != "frame"}
    return rows


# ------------------------------------------------------------------------------------------------- candidates
def load_candidate(path, seen=None):
    path = Path(path)
    seen = seen or set()
    if path in seen:
        sys.exit(f"recon_whatif: include loop at {path}")
    seen.add(path)
    c = json.load(open(path))
    rules = {}
    for inc in c.get("include", []):
        rules.update(load_candidate(path.parent / inc, seen)["rules"])
    rules.update(c.get("rules", {}))
    known = {"ip_px", "ip_const_px", "itx_rows", "itx_pass_scale", "itx_dc_only", "itx_overlap", "edge_scale", "add_px", "miw",
             "itx_pipe", "itx_engines", "itx_engines_maxn", "itx_load_k", "itx_store_k", "itx_unrolled", "itx_col_flat",
             "itx_dc", "itx_dc_rect", "itx_fixed", "dq_tail", "itx_row_hidden", "cfl_scale", "ip_fi_px", "ip_v_px", "ip_fixed", "ip_dc_setup", "cfl_el", "edge_need"}
    bad = set(rules) - known
    if bad:
        sys.exit(f"recon_whatif: {path}: unknown rules {sorted(bad)}")
    return dict(name=c.get("name", path.stem), desc=c.get("desc", ""), rules=rules, file=str(path))


BASELINE = dict(name="today", desc="today's design (u200-k4rb80-3bc7c9a)", rules={}, file="")


# ------------------------------------------------------------------------------------------------- cost model
def itx_pass(n_pts, cls, count, real, scale, overlap=None, rules=None, parts=False):
    """clocks of one itx2d pass (vectors of length n_pts), arrays in, array out; parts=True: a dict of arrays
    (load, levels, store, fixed) that sum to it, for the breakdown tables"""
    rules = rules or {}
    stream = (cls >= 2) | ((cls == 1) & (n_pts == 4))
    g = 64 // n_pts
    lat = np.zeros_like(n_pts)
    for (c, n), v in LAT.items():
        lat[(cls == c) & (n_pts == n)] = v
    lv = np.maximum(lat - 1, 0)
    zero = count - real
    ng = -(-real // g)
    zcost = (-(-zero // g)) + zero
    p_load = real; p_lvl = ng * lv; p_store = real; p_fix = 3 * ng + zcost
    if overlap:
        io = -(-np.minimum(g, np.maximum(real, 1)) // int(overlap))       # clocks to load (or store) a group
        eng = np.where(real > 0, (ng - 1) * np.maximum(io, 2 + lat) + io + (2 + lat) + io, 0) + zcost
        p_load = io; p_store = io; p_lvl = ng * lv; p_fix = eng - 2 * io - p_lvl
    if rules.get("itx_pipe"):
        kl = int(rules.get("itx_load_k", 1)); ks = int(rules.get("itx_store_k", 1))
        e = np.where(n_pts <= int(rules.get("itx_engines_maxn", 64)), int(rules.get("itx_engines", 1)), 1)
        s0 = np.minimum(g, real); sl = real - (ng - 1) * g
        io = np.maximum(-(-g // kl), -(-g // ks))                         # a full group in and out
        between = np.maximum((ng - 1) * io, -(-((ng - 1) * lv) // e))     # first engine start to the last one
        p_load = -(-s0 // kl); p_store = -(-sl // ks); p_lvl = lv + between; p_fix = 3 + zcost
    un = rules.get("itx_unrolled")
    if un:
        d = -(-lv // int(un.get("stage", 1)))
        m = ~stream & ((cls == 0) | bool(un.get("adst"))) & (n_pts <= int(un.get("maxn", 64)))
        p_load = np.where(m, real, p_load); p_store = np.where(m, 0, p_store)
        p_lvl = np.where(m, d, p_lvl); p_fix = np.where(m, 4 + zcost, p_fix)
    p_load = np.where(stream, count, p_load); p_lvl = np.where(stream, 0, p_lvl)
    p_store = np.where(stream, 0, p_store); p_fix = np.where(stream, 5, p_fix)
    f = np.ones(len(n_pts))
    if scale:
        for n, x in scale.items():
            f = np.where(n_pts == int(n), x, f)
    pp = dict(load=p_load * f, levels=p_lvl * f, store=p_store * f, fixed=p_fix * f)
    return pp if parts else (pp["load"] + pp["levels"] + pp["store"] + pp["fixed"]).astype(np.float64)


def itx_block(blk, rules, parts=False):
    """clocks of R_ITX_W of every block (0 where there is no residual), or with parts=True a dict of arrays that sum to
    it: fixed (outside the passes), and load / levels / store / pfix of the row pass (r_) and the column pass (c_)"""
    sz = blk["txsz"]; w = TX_W[sz]; h = TX_H[sz]
    res = blk["resid"] == 1
    eob = blk["eob"]
    tt = np.where(res, blk["txtype"], 0)
    rcls = ROW_CLS[tt]; ccls = COL_CLS[tt]
    scale = rules.get("itx_pass_scale")
    real_r = np.minimum(h, 32)
    count_r = h.copy()
    if rules.get("itx_rows", "all") == "extent":
        real_r = np.minimum(real_r, np.maximum(blk["rext"], 1))
        count_r = real_r                       # rows below the extent are masked, not stored
    ovl = rules.get("itx_overlap")
    rp = itx_pass(w, rcls, count_r, real_r, scale, ovl, rules, parts=True)
    cp = itx_pass(h, ccls, w, w, scale, ovl, rules, parts=True)
    z = np.zeros(len(sz))
    p = {"fixed": z + float(rules.get("itx_fixed", 3))}
    for k in ("load", "levels", "store", "fixed"):
        p["r_" + ("pfix" if k == "fixed" else k)] = rp[k].astype(float)
        p["c_" + ("pfix" if k == "fixed" else k)] = cp[k].astype(float)
    if rules.get("itx_col_flat") is not None:                              # rows below 0 hold nothing, DCT columns
        m = (real_r == 1) & (ccls == 0) & (w <= 32)
        for k in ("c_load", "c_levels", "c_store"):
            p[k] = np.where(m, 0.0, p[k])
        p["c_pfix"] = np.where(m, float(rules["itx_col_flat"]), p["c_pfix"])
    if rules.get("itx_row_hidden"):
        for k in ("r_load", "r_levels", "r_store", "r_pfix"):
            p[k] = z
    whole = None
    if rules.get("itx_dc") is not None:
        rect21 = (w == 2 * h) | (h == 2 * w)
        whole = (eob == 1) & (rcls == 0) & (ccls == 0), np.where(rect21, float(rules.get("itx_dc_rect", rules["itx_dc"])), float(rules["itx_dc"]))
    if rules.get("itx_dc_only") is not None:                               # R_ITX_W as a whole, any type (K60-136's rule)
        whole = eob == 1, float(rules["itx_dc_only"]) - p["fixed"]
    if whole is not None:
        for k in p:
            if k != "fixed":
                p[k] = np.where(whole[0], 0.0, p[k])
        p["r_pfix"] = np.where(whole[0], whole[1], p["r_pfix"])
    for k in p:
        p[k] = np.where(res, p[k], 0.0)
    return p if parts else sum(p.values())


def ip_w_clocks(w, h, mode, fi, ha, hl, pang, ft, apx, lpx, efe, rules, dc_only=None):
    """R_IP_W of an intra-predicted transform block (arrays or scalars): the rule tb/test_ipred.py holds rtl/ipred.sv to"""
    w = np.asarray(w); h = np.asarray(h); mode = np.asarray(mode); fi = np.asarray(fi); ha = np.asarray(ha); hl = np.asarray(hl)
    pang = np.asarray(pang); ft = np.asarray(ft); apx = np.asarray(apx); lpx = np.asarray(lpx); efe = np.asarray(efe)
    n = w.shape[0] if w.ndim else 1
    isdir = (mode >= 1) & (mode <= 8) & ~fi
    isdc = (mode == 0) & ~fi
    setup = np.zeros(n)
    dc_n = np.where(hl, h, 0) + np.where(ha, w, 0)
    setup += np.where(isdc & (dc_n > 0), rules["ip_dc_setup"] if "ip_dc_setup" in rules else -(-dc_n // 8) + 1, 0)
    efp = isdir & efe & (pang != 90) & (pang != 180)
    wh = w + h
    d_a = np.abs(pang - 90); d_l = np.abs(pang - 180)
    s_a = edge_strength(wh, ft, d_a); s_l = edge_strength(wh, ft, d_l)
    ef_a = apx + np.where(pang < 90, h, 0) + 1
    ef_l = lpx + np.where(pang > 180, w, 0) + 1
    ef = 1 + np.where(ha | hl, 1, 0) + np.where(ha, np.where(s_a > 0, ef_a, 1), 0) + np.where(hl, np.where(s_l > 0, ef_l, 1), 0)
    up_a = use_upsample(wh, ft, d_a); up_l = use_upsample(wh, ft, d_l)
    up_na = w + np.where(pang < 90, h, 0); up_nl = h + np.where(pang > 180, w, 0)
    ef += np.where(up_a, up_na + 1, 1) + np.where(up_l, up_nl + 2, 1)
    setup += np.where(efp, ef, 0)
    px = rules.get("ip_px", 4)
    rowc = -(-w // px)
    firow = -(-w // rules.get("ip_fi_px", px))
    pix = np.where(fi, firow * h + (h // 2) * firow, rowc * h)
    if rules.get("ip_v_px") is not None:
        pix = np.where(isdir & (pang == 90), np.minimum(-(-w // int(rules["ip_v_px"])) * h, pix), pix)
    cpx = rules.get("ip_const_px")
    if cpx is not None:
        const = (isdc | (isdir & (pang == 180)))
        cpix = h if cpx == "row" else -(-w // int(cpx)) * h
        pix = np.where(const, np.minimum(cpix, pix), pix)
    if dc_only is not None:                               # a CfL block's DC: the value alone, no pixels (K60-174)
        pix = np.where(np.asarray(dc_only), 0, pix)
    return rules.get("ip_fixed", 6) + setup + pix


def edge_clocks(w, h, mode, fi, pang, rules):
    """R_EDGE of an intra transform block: the above row in groups of 4, the left column and the corner one a clock"""
    if not rules.get("edge_need"):
        return (w + h) // 4 + (w + h) + 4
    dirm = (mode >= 1) & (mode <= 8) & ~fi                # K60-173: only the samples the prediction reads
    na = w + np.where(dirm & (pang < 90), h, 0)
    nl = h + np.where(dirm & (pang > 180), w, 0)
    return na // 4 + nl + 4


def cfl_clocks(w, h, ssx, ssy, rules):
    """the CfL states of a chroma transform block (arrays or scalars): the rule tb/test_cfl.py holds rtl/cfl.sv to"""
    w = np.asarray(w); h = np.asarray(h); ssx = np.asarray(ssx); ssy = np.asarray(ssy)
    el = rules.get("cfl_el")
    if el is None:                                        # until K60-174: a sample a clock, four passes
        return {"R_CFL_L": (h << ssy) * (w << ssx) + 1, "R_CFL_D": w * h + 1, "R_CFL_D2": 0 * w + 1, "R_CFL_W": 2 * w * h + 3}
    lw = w << ssx
    return {"R_CFL_L": h * np.maximum(1, lw // 16) * (1 + ssy) + 3, "R_CFL_D": 0 * w, "R_CFL_D2": 0 * w,
            "R_CFL_W": h * -(-w // int(el)) + 5}


def block_costs(blk, meta, rules):
    """per-block clocks of every R_ state (float arrays), R_MIW from the in-order recurrence"""
    sz = blk["txsz"]; w = TX_W[sz]; h = TX_H[sz]
    n = len(sz)
    intra = blk["kind"] == 0
    pal = intra & (blk["pal"] == 1)
    pred = intra & ~pal                       # edge + ipred
    cfl = pred & (blk["cfl"] == 1)
    res = blk["resid"] == 1
    c = {s: np.zeros(n) for s in STATES}
    c["R_SETUP"][:] = 1
    c["R_RESID"][:] = 1
    c["R_PAL"] = np.where(pal, w * h, 0).astype(float)
    c["R_PAL_LAST"] = pal.astype(float)
    c["R_EDGE"] = np.where(pred, edge_clocks(w, h, blk["mode"], blk["fi"] == 1, blk["pang"], rules), 0) * rules.get("edge_scale", 1.0)

    # ---- ipred
    c["R_IP_W"] = np.where(pred, ip_w_clocks(w, h, blk["mode"], blk["fi"] == 1, blk["ha"] == 1, blk["hl"] == 1, blk["pang"],
                                             blk["ft"], blk["apx"], blk["lpx"], meta["efe_blk"] == 1, rules,
                                             dc_only=cfl if rules.get("cfl_el") is not None else None), 0).astype(float)
    ssx, ssy = meta["ssx_blk"], meta["ssy_blk"]
    for k, v in cfl_clocks(w, h, ssx, ssy, rules).items():
        c[k] = np.where(cfl, v, 0).astype(float)
    for k in ("R_CFL_L", "R_CFL_D", "R_CFL_W"):          # cfl_scale: a sensitivity, not a design (2026-12-04, task 622)
        c[k] = c[k] * rules.get("cfl_scale", 1.0)

    # ---- residual
    eob = blk["eob"]
    c["R_DQ"] = np.where(res, eob + 2, 0).astype(float)
    for s in ("R_DQ_LAST", "R_DQ_LAST2", "R_ITX_START", "R_ADD_LAST", "R_ADD_LAST2", "R_ADD_LAST3", "R_ADD_LAST4"):
        c[s] = res.astype(float)
    tail = int(rules.get("dq_tail", 2))
    if tail < 2:
        c["R_ITX_START"][:] = 0
    if tail < 1:
        c["R_DQ_LAST2"][:] = 0
    c["R_ITX_W"] = itx_block(blk, rules)
    apx_add = rules.get("add_px", 4)
    c["R_ADD"] = np.where(res, -(-w // apx_add) * h, 0).astype(float)
    c["R_FIN"] = (h // 4).astype(float)

    # ---- R_MIW: the writer's previous block against this block's own clocks (no idle gap: an upper bound)
    miw = rules.get("miw", "unit")
    area = (w // 4) * (h // 4) if miw == "unit" else (h // 4) if miw == "row" else np.zeros(n, dtype=np.int64)
    work = sum(c[s] for s in STATES if s != "R_MIW")
    prev = np.concatenate([[0], area[:-1]]).astype(float)
    first = meta["first_blk"]
    prev[first] = 0
    c["R_MIW"] = np.maximum(1.0, prev - work + 1)
    return c


def edge_strength(blk, ft, d):
    """ipred.sv edge_strength, vectorised"""
    s = np.zeros_like(d)
    n0 = ft == 0
    s = np.where(n0 & (blk <= 8) & (d >= 56), 1, s)
    s = np.where(n0 & (blk > 8) & (blk <= 16) & (d >= 40), 1, s)
    m = n0 & (blk > 16) & (blk <= 24)
    s = np.where(m, np.where(d >= 32, 3, np.where(d >= 16, 2, np.where(d >= 8, 1, 0))), s)
    m = n0 & (blk > 24) & (blk <= 32)
    s = np.where(m, np.where(d >= 32, 3, np.where(d >= 4, 2, 1)), s)
    s = np.where(n0 & (blk > 32), 3, s)
    n1 = ft != 0
    s = np.where(n1 & (blk <= 8), np.where(d >= 64, 2, np.where(d >= 40, 1, 0)), s)
    s = np.where(n1 & (blk > 8) & (blk <= 16), np.where(d >= 48, 2, np.where(d >= 20, 1, 0)), s)
    s = np.where(n1 & (blk > 16) & (blk <= 24), np.where(d >= 4, 3, 0), s)
    s = np.where(n1 & (blk > 24), 3, s)
    return s


def use_upsample(blk, ft, d):
    ok = (d != 0) & (d < 40)
    return ok & np.where(ft == 0, blk <= 16, blk <= 8)


def clip_frames(prefix, rules):
    """per-frame modelled clocks of every R_ state for one clip: (frames meta, {state: array over frames})"""
    frames, blk = load_census(prefix)
    nb = len(blk["txsz"])
    fid = np.zeros(nb, dtype=np.int64)
    first = np.zeros(nb, dtype=bool)
    efe = np.zeros(nb, dtype=np.int64); ssx = np.zeros(nb, dtype=np.int64); ssy = np.zeros(nb, dtype=np.int64)
    for k, f in enumerate(frames):
        sl = slice(f["off"], f["off"] + f["n"])
        fid[sl] = k; efe[sl] = f["efe"]; ssx[sl] = f["ssx"]; ssy[sl] = f["ssy"]
        if f["n"]:
            first[f["off"]] = True
        if f.get("ii"):
            sys.exit(f"recon_whatif: {prefix} frame {f['frame']} has inter-intra blocks; not costed")
    c = block_costs(blk, dict(efe_blk=efe, ssx_blk=ssx, ssy_blk=ssy, first_blk=first), rules)
    per = {s: np.bincount(fid, weights=v, minlength=len(frames)) for s, v in c.items()}
    return frames, per


# ------------------------------------------------------------------------------------------------- reports
def fmt(x):
    return f"{x:,.0f}"


def pct(a, b):
    return f"{100.0 * a / b:.1f}" if b else "-"


def grp(per, names, idx=None):
    v = sum(per[s] for s in names if s in per)
    return float(v[idx].sum()) if idx is not None else v


def base_rules(a):
    return load_candidate(a.base)["rules"] if a.base else {}


def cmd_check(a):
    out = []
    p = out.append
    worst_dev = 0.0
    p("| clip | frames | group | " + " | ".join(g for g, _ in GROUPS) + " | sum (no IDLE) | frames within 1 % / 3 % | worst frame dev. % |")
    p("|---|---:|---|" + "---:|" * len(GROUPS) + "---:|---:|---:|")
    for prefix in a.prefix:
        clip = clip_name(prefix)
        card = read_card(Path(a.recon_csv_dir) / f"recon_{clip}_{a.image}.csv")
        frames, per = clip_frames(prefix, base_rules(a))
        nums = [f["frame"] for f in frames]
        miss = [x for x in nums if x not in card]
        if miss:
            sys.exit(f"recon_whatif: {clip}: frames {miss[:5]} not in the card csv")
        cardper = {s: np.array([card[x][s] for x in nums], dtype=float) for s in STATES + ["R_IDLE"]}
        intra = np.array([f["intra"] for f in frames])
        for gname, sel in (("key", intra), ("other", ~intra), ("all", np.ones_like(intra))):
            idx = np.nonzero(sel)[0]
            if not len(idx):
                continue
            cells = []
            for g, names in GROUPS:
                m, k = grp(per, names, idx), grp(cardper, names, idx)
                cells.append(f"{pct(m, k)} ({fmt(k)})" if k else ("0 (0)" if not m else f"{fmt(m)} vs 0"))
            ms = sum(grp(per, n, idx) for _, n in GROUPS); ks = sum(grp(cardper, n, idx) for _, n in GROUPS)
            mf = sum(grp(per, n) for _, n in GROUPS)[idx]; kf = sum(grp(cardper, n) for _, n in GROUPS)[idx]
            dev = 100.0 * (mf - kf) / kf
            wd = float(dev[np.argmax(np.abs(dev))])
            worst_dev = max(worst_dev, abs(wd))
            p(f"| {clip} | {len(idx)} | {gname} | " + " | ".join(cells) +
              f" | {pct(ms, ks)} ({fmt(ks)}) | {int((np.abs(dev) <= 1).sum())} / {int((np.abs(dev) <= 3).sum())} | {wd:+.1f} (frame {nums[idx[np.argmax(np.abs(dev))]]}) |")
        # per-state exactness, every frame (states with an exact rule)
        exact = []
        for s in STATES:
            if s == "R_MIW":
                continue
            d = np.abs(per[s] - cardper[s])
            if d.max() == 0:
                exact.append(s)
            else:
                i = int(np.argmax(d))
                p(f"\n{clip}: {s} differs on {int((d > 0).sum())} of {len(nums)} frames; largest at frame {nums[i]}: model {fmt(per[s][i])}, card {fmt(cardper[s][i])}")
        p(f"\n{clip}: equal to the card on every frame: {', '.join(x[2:] for x in exact)}")
        # R_MIW: modelled with no idle gap, so it may only exceed the card, and by no more than the card's idle
        # clocks beyond the one every block spends in R_IDLE (an idle clock can hide at most one writer clock)
        nblk = np.array([f["n"] for f in frames], dtype=float)
        over = per["R_MIW"] - cardper["R_MIW"]
        spare = cardper["R_IDLE"] - nblk
        p(f"\n{clip}: R_MIW with no idle gap {fmt(per['R_MIW'].sum())} vs card {fmt(cardper['R_MIW'].sum())} "
          f"({pct(per['R_MIW'].sum(), cardper['R_MIW'].sum())} %); the excess {fmt(over.sum())} = "
          f"{pct(over.sum(), spare.sum())} % of the card's idle clocks beyond one a block ({fmt(spare.sum())}); "
          f"frames below the card: {int((over < 0).sum())}, frames whose excess exceeds that idle: {int((over > spare).sum())}")
    p("\n(cells: modelled / card in %, card clocks in brackets; R_IDLE is not modelled; R_MIW modelled with no idle gap)")
    print("\n".join(out))


def run_candidate(prefixes, rules, cards, overlap):
    """per clip (frames, per-frame clocks by state). R_MIW: the no-gap recurrence less the frame's overlap of idle
    clocks with writer clocks measured on today's design (card R_MIW vs the recurrence), at least one a block.
    overlap is None for today's design: it is computed here and returned."""
    res = {}
    first = overlap is None
    if first:
        overlap = {}
    for prefix in prefixes:
        clip = clip_name(prefix)
        frames, per = clip_frames(prefix, rules)
        nums = [f["frame"] for f in frames]
        nblk = np.array([f["n"] for f in frames], dtype=float)
        if first:
            card_miw = np.array([cards[clip][x]["R_MIW"] for x in nums], dtype=float)
            overlap[clip] = np.maximum(0.0, per["R_MIW"] - card_miw)
        per["R_MIW"] = np.maximum(nblk, per["R_MIW"] - overlap[clip])
        res[clip] = (frames, per)
    return res, overlap


def cmd_whatif(a):
    cands = [dict(BASELINE, rules=base_rules(a), desc=f"the design of {a.image}" + (f" ({a.base})" if a.base else ""))]
    files = list(a.cand or [])
    if a.cand_dir:
        files += sorted(str(x) for x in Path(a.cand_dir).glob("*.json"))
    cands += [load_candidate(f) for f in files]
    clips = [clip_name(x) for x in a.prefix]
    cards = {}
    for clip in clips:
        cards[clip] = read_card(Path(a.recon_csv_dir) / f"recon_{clip}_{a.image}.csv")
    results = {}
    overlap = None
    for cand in cands:
        results[cand["name"]], overlap = run_candidate(a.prefix, cand["rules"], cards, overlap)
        print(f"[whatif] {cand['name']} done", file=sys.stderr, flush=True)
    base = results["today"]
    if a.frames_csv:                     # per frame and candidate: the stage's clocks (every R_ state but R_IDLE)
        with open(a.frames_csv, "w") as fh:
            fh.write("clip,frame,candidate,stage_clocks\n")
            for cand in cands:
                for clip, (frames, per) in results[cand["name"]].items():
                    tot = sum(v for s_, v in per.items() if s_ != "R_IDLE")
                    for k, f in enumerate(frames):
                        fh.write(f"{clip},{f['frame']},{cand['name']},{int(round(tot[k]))}\n")
    out = []
    p = out.append
    p("## Candidates\n")
    p("| name | file | rules | what |")
    p("|---|---|---|---|")
    for cand in cands:
        p(f"| {cand['name']} | {Path(cand['file']).name if cand['file'] else '-'} | `{json.dumps(cand['rules'], sort_keys=True)}` | {cand['desc']} |")
    # time in the stage, from the card
    p(f"\n## What share of the frame the stage's own work is (card, {a.image})\n")
    p("Frame clocks = the sum of all R_ states of the frame (the transform FSM is in exactly one state a clock; equal to "
      "the block FSM's sum within 0.1 %). Stage work = every R_ state but R_IDLE; R_MIW shown apart.\n")
    p("| clip | group | frames | frame clocks | stage work % | of it R_MIW % of frame | R_IDLE % |")
    p("|---|---|---:|---:|---:|---:|---:|")
    for clip in clips:
        frames, _ = base[clip]
        nums = [f["frame"] for f in frames]
        intra = np.array([f["intra"] for f in frames])
        for gname, sel in (("key", intra), ("other", ~intra), ("all", np.ones_like(intra))):
            idx = [nums[i] for i in np.nonzero(sel)[0]]
            if not idx:
                continue
            tot = sum(sum(cards[clip][x][s] for s in STATES + ["R_IDLE"]) for x in idx)
            idle = sum(cards[clip][x]["R_IDLE"] for x in idx)
            miw = sum(cards[clip][x]["R_MIW"] for x in idx)
            p(f"| {clip} | {gname} | {len(idx)} | {fmt(tot)} | {pct(tot - idle, tot)} | {pct(miw, tot)} | {pct(idle, tot)} |")
    # tables per clip and over all clips
    def table(title, cliplist):
        p(f"\n## {title}\n")
        p("Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's "
          "modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its "
          "clocks over the same frame's today. Largest state after the change: over the group.\n")
        p("| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |")
        p("|---|---:|---:|---:|---:|---:|---|---:|---:|---|")
        for cand in cands:
            r = results[cand["name"]]
            tk = to = bk = bo = 0.0
            worst = (-1, None, None, 0.0, 0.0)
            gk = {g: 0.0 for g, _ in GROUPS}; go = {g: 0.0 for g, _ in GROUPS}
            for clip in cliplist:
                frames, per = r[clip]
                _, bper = base[clip]
                intra = np.array([f["intra"] for f in frames])
                fs = sum(grp(per, n) for _, n in GROUPS); bs = sum(grp(bper, n) for _, n in GROUPS)
                tk += fs[intra].sum(); to += fs[~intra].sum(); bk += bs[intra].sum(); bo += bs[~intra].sum()
                for g, n in GROUPS:
                    gk[g] += grp(per, n)[intra].sum(); go[g] += grp(per, n)[~intra].sum()
                i = int(np.argmax(fs))
                if fs[i] > worst[3]:
                    worst = (i, clip, frames[i]["frame"], float(fs[i]), float(bs[i]))
            lk = max(gk, key=gk.get) if tk else "-"; lo = max(go, key=go.get) if to else "-"
            wname = f"{worst[1]} f{worst[2]}" if len(cliplist) > 1 else f"f{worst[2]}"
            p(f"| {cand['name']} | {fmt(tk)} | {tk / bk if bk else 0:.3f} | {fmt(to)} | {to / bo if bo else 0:.3f} | "
              f"{(tk + to) / (bk + bo):.3f} | {wname} | {fmt(worst[3])} | {pct(worst[3], worst[4])} | "
              f"{lk} {pct(gk.get(lk, 0), tk)} % / {lo} {pct(go.get(lo, 0), to)} % |")
    for clip in clips:
        table(clip, [clip])
    table("All clips together", clips)
    # per-state breakdown, all clips, per candidate
    p("\n## Stage clocks by state, all clips (millions; key | other)\n")
    p("| candidate | " + " | ".join(g for g, _ in GROUPS) + " |")
    p("|---|" + "---:|" * len(GROUPS))
    for cand in cands:
        r = results[cand["name"]]
        cells = []
        for g, n in GROUPS:
            k = o = 0.0
            for clip in clips:
                frames, per = r[clip]
                intra = np.array([f["intra"] for f in frames])
                v = grp(per, n); k += v[intra].sum(); o += v[~intra].sum()
            cells.append(f"{k / 1e6:.2f} \\| {o / 1e6:.1f}")
        p(f"| {cand['name']} | " + " | ".join(cells) + " |")
    print("\n".join(out))


def cmd_frame(a):
    """one frame, state by state: the model with a candidate's rules beside a simulation's counters (the recon.csv
    bin/whatif_frame.sh --card leaves), so that a built design is held to its rules on a real frame"""
    cand = load_candidate(a.cand)
    frames, per = clip_frames(a.prefix, cand["rules"])
    k = [f["frame"] for f in frames].index(a.frame)
    sim = read_card(a.sim_csv)[a.frame] if a.sim_csv else None
    print(f"{clip_name(a.prefix)} frame {a.frame}, {cand['name']}" + (f", simulation {a.sim_csv}" if sim else ""))
    bad = 0
    for st in STATES:
        m = int(round(per[st][k]))
        if sim is None:
            print(f"  {st:12s} model {m:>10,}")
        else:
            d = sim[st] - m
            bad += (d != 0) and st != "R_MIW"
            print(f"  {st:12s} model {m:>10,}  simulation {sim[st]:>10,}  {'equal' if d == 0 else f'differs by {d:+,}'}")
    if sim is not None:
        print("FRAME VERDICT: " + ("every state but R_MIW equals the model" if not bad else f"{bad} states differ from the model (R_MIW not counted)"))
        sys.exit(1 if bad else 0)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    for name in ("check", "whatif"):
        s = sp.add_parser(name)
        s.add_argument("prefix", nargs="+")
        s.add_argument("--recon-csv-dir", required=True)
        s.add_argument("--image", default="u200-k4rb80-3bc7c9a")
        s.add_argument("--base", help="candidate file of the design on the card (default: the rules of u200-k4rb80-3bc7c9a)")
        if name == "whatif":
            s.add_argument("--cand", action="append")
            s.add_argument("--cand-dir")
            s.add_argument("--frames-csv", help="write each frame's modelled stage clocks per candidate here")
    s = sp.add_parser("frame")
    s.add_argument("prefix"); s.add_argument("frame", type=int)
    s.add_argument("--cand", required=True); s.add_argument("--sim-csv")
    a = ap.parse_args()
    {"check": cmd_check, "whatif": cmd_whatif, "frame": cmd_frame}[a.cmd](a)


if __name__ == "__main__":
    main()
