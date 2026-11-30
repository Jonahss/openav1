#!/usr/bin/env python3
"""Transform-block and intra-prediction census of a stream, from the syntax model (tb/tile_model.py), for sizing the
reconstruction stage (K60-135, docs/tx-census.md).

The model walks the spec's residual() exactly as the tile engines do: one record per transform_block() call that
passes the frame-edge check, in every plane. That is the unit the card's reconstruction FSM takes one at a time
(rtl/recon_top.sv: R_SETUP once per transform block, R_ITX_START once per block with skip = 0 and eob > 0), so the
counts here are checkable against the card's per-frame counters. Inter-intra blocks add one more R_SETUP per plane
(the ii_req path); they are counted apart. The dequantisation of the model is skipped (it only feeds the event log).

  count:  tx_census.py count <stream.ivf> <out.jsonl> [--first N] [--last M]
          one JSON line per decoded frame (decode order, show_existing headers skipped, the numbering of the card's
          perf/recon csv files): frame type, counters. Every frame is decoded (the CDFs and motion field of a frame
          come from the ones before it); --first only limits what is written.
  report: tx_census.py report <clip.jsonl>... [--itx-cycles itx2d_test.log ...] [--recon-csv-dir DIR --image TAG]
          Markdown tables on stdout: per clip, key frames / other frames apart. With --recon-csv-dir the counts are
          checked frame by frame against the card's R_SETUP / R_ITX_START, and the card's R_ITX_W / R_IP_W clocks are
          shared out over the size / type classes by an estimated cost per block (see the report's own notes).

Counter keys (strings, '|' separated):
  T|<plane 0/1/2>|<txSz>|<blk: intra / inter / ibc>|<resid 0/1>|<txType (0-15, 16 = WHT; -1 when no residual)>|<eob bin>
  P|<plane>|<txSz>|<mode class>     every transform block of an intra block (prediction happens per transform block)
  II|<plane>|<blocks>               inter-intra blocks (one extra prediction event per plane)
eob bins: 0 (none), 1 (DC only), 4 (2..4), 16 (5..16), 64 (17..64), 1024 (more).

  blocks: tx_census.py blocks <stream.ivf> <out-prefix> [--first N] [--last M]
          (K60-136, for tools/recon_whatif.py) one record per transform block, in the order the card's reconstruction
          FSM takes them: <out-prefix>.bin = int16 records of BLK_FIELDS, <out-prefix>.jsonl = one line per frame
          (frame meta, 'off' / 'n' = the frame's first record and record count, 'ii' = inter-intra events, 'efe' =
          enable_intra_edge_filter). Fields: see BLK_FIELDS below; rext/cext = rows/columns of the coefficient matrix
          (tw = min(32, w) wide) that scan positions 0..eob-1 touch, nzr/nzc = the same over non-zero coefficients
          only; mode = the ipred mode the RTL runs (0..12, CfL runs DC, -1: no intra prediction), cfl / pal / fi flags,
          pang = prediction angle (mode angle + 3 x angle delta, directional modes), ha / hl = have above / left
          (recon_top have_a / have_l), ft = intra filter type (directional modes), apx / lpx = above_px / left_px.
"""
import argparse, json, sys, time
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tb"))

TX_W = [4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64]
TX_H = [4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16]
TX_NAME = [f"{w}x{h}" for w, h in zip(TX_W, TX_H)]
EOB_BINS = [(1, "1"), (4, "<=4"), (16, "<=16"), (64, "<=64"), (1024, ">64")]
UV_CFL_PRED = 13


def eob_bin(e):
    if e <= 0:
        return 0
    for b, _ in EOB_BINS:
        if e <= b:
            return b
    return 1024


def mode_class(mode):
    """spec intra mode -> class (DC 0, directional 1..8, smooth 9..11, paeth 12)"""
    if mode == 0: return "dc"
    if 1 <= mode <= 8: return "directional"
    if 9 <= mode <= 11: return "smooth"
    if mode == 12: return "paeth"
    if mode == UV_CFL_PRED: return "cfl"
    return f"mode{mode}"


# ---------------------------------------------------------------------------------------------------------- count
def cmd_count(a):
    import tile_model as tm, seq_model as sm, obu_parser as op

    class Census(tm.TileDecoder):
        """The syntax model with its reconstruction hooks used for counting (and the dequantisation skipped)."""
        cnt = None

        def compute_prediction(self):
            if self.is_inter and getattr(self, "interintra", 0):
                for pl in range(1 + 2 * self.HasChroma):
                    self.cnt[f"II|{pl}|1"] += 1

        def predict_block(self, plane, startX, startY, txSz, x, y, subX, subY, sbMiRow, sbMiCol, stepX, stepY):
            self._tx = txSz
            self._eob = 0
            if self.use_intrabc or self.is_inter:
                return
            if plane == 0:
                m = ("palette" if self.PaletteSizeY else "filter" if self.use_filter_intra else mode_class(self.YMode))
            else:
                m = "palette" if self.PaletteSizeUV else mode_class(self.UVMode)
            self.cnt[f"P|{plane}|{txSz}|{m}"] += 1

        def coeffs(self, plane, startX, startY, txSz):
            e = super().coeffs(plane, startX, startY, txSz)
            self._eob = e
            return e

        def reconstruct_dequant(self, plane, x, y, txSz, eob):
            return None

        def after_transform_block(self, plane, row, col, subX, subY, stepX, stepY, sbMiRow, sbMiCol):
            blk = "ibc" if self.use_intrabc else "inter" if self.is_inter else "intra"
            res = int((not self.skip) and self._eob > 0)
            tt = (16 if self.Lossless else self.PlaneTxType) if res else -1
            self.cnt[f"T|{plane}|{self._tx}|{blk}|{res}|{tt}|{eob_bin(self._eob) if res else 0}"] += 1

    d = op.parse_file(a.stream)
    seq = sm.SequenceState()
    hdr_iter = iter(d.frame_headers)
    out = open(a.out, "w")
    t_all = time.monotonic()
    for fi, tl in enumerate(d.frames):
        h = None
        for h in hdr_iter:
            if h.show_existing_frame:
                seq.show_existing(h)
                continue
            break
        if h is None or (a.last is not None and fi > a.last):
            break
        ctx = seq.start_frame(h)
        t0 = time.monotonic()
        cnt = Counter()
        Census.cnt = cnt
        summaries = []
        nbytes = 0
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]
            nbytes += len(data)
            dec = Census(th, data, None, frame=ctx)
            dec.decode_tile()
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        if fi >= a.first:
            rec = dict(frame=fi, intra=bool(h.FrameIsIntra), frame_type=int(h.frame_type), show=int(h.show_frame),
                       width=int(h.UpscaledWidth), height=int(h.FrameHeight), bitdepth=int(h.BitDepth),
                       tiles=len(tl), tile_bytes=nbytes, secs=round(time.monotonic() - t0, 1), counts=dict(cnt))
            out.write(json.dumps(rec) + "\n")
            out.flush()
            ntx = sum(v for k, v in cnt.items() if k[0] == "T")
            nres = sum(v for k, v in cnt.items() if k[0] == "T" and k.split("|")[4] == "1")
            print(f"frame {fi} {'intra' if h.FrameIsIntra else 'inter'}: tx blocks {ntx} with residual {nres} "
                  f"({rec['secs']} s)", flush=True)
    print(f"done: {time.monotonic() - t_all:.0f} s", flush=True)


# ---------------------------------------------------------------------------------------------------------- blocks
BLK_FIELDS = ["plane", "txsz", "kind", "resid", "txtype", "eob", "rext", "cext", "nzr", "nzc",
              "mode", "cfl", "pal", "fi", "pang", "ha", "hl", "ft", "apx", "lpx"]
MODE_ANGLE = {1: 90, 2: 180, 3: 45, 4: 135, 5: 113, 6: 157, 7: 203, 8: 67}


def cmd_blocks(a):
    """Per-transform-block records (K60-136): everything the reconstruction FSM's clock count depends on."""
    import array
    import tile_model as tm, seq_model as sm, obu_parser as op, recon_model as rm

    class Blocks(tm.TileDecoder):
        rec = None
        ii = 0
        get_filter_type = rm.FrameRecon.get_filter_type      # spec 7.11.2.8 (reads YModes / UVModes of the neighbours)
        is_smooth = rm.FrameRecon.is_smooth

        def compute_prediction(self):
            if self.is_inter and getattr(self, "interintra", 0):
                Blocks.ii += 1 + 2 * self.HasChroma

        def predict_block(self, plane, startX, startY, txSz, x, y, subX, subY, sbMiRow, sbMiCol, stepX, stepY):
            self._tx = txSz
            self._eob = 0
            self._ext = (0, 0, 0, 0)
            self._p = (-1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            if self.use_intrabc or self.is_inter:
                return
            h = self.h
            w, hh = TX_W[txSz], TX_H[txSz]
            pal = (self.PaletteSizeY if plane == 0 else self.PaletteSizeUV) and 1 or 0
            cfl = int(plane > 0 and self.UVMode == UV_CFL_PRED)
            fi = int(plane == 0 and bool(self.use_filter_intra))
            mode = -1 if pal else (self.YMode if plane == 0 else (0 if cfl else self.UVMode))
            ha = int(bool((self.AvailU if plane == 0 else self.AvailUChroma) or y > 0))
            hl = int(bool((self.AvailL if plane == 0 else self.AvailLChroma) or x > 0))
            pang = ft = 0
            if mode in MODE_ANGLE and not fi:
                pang = MODE_ANGLE[mode] + 3 * (self.AngleDeltaY if plane == 0 else self.AngleDeltaUV)
                ft = self.get_filter_type(plane)
            maxX = ((h.MiCols * 4) >> subX) - 1
            maxY = ((h.MiRows * 4) >> subY) - 1
            self._p = (mode, cfl, pal, fi, pang, ha, hl, ft, min(w, maxX - startX + 1), min(hh, maxY - startY + 1))

        def coeffs(self, plane, startX, startY, txSz):
            e = super().coeffs(plane, startX, startY, txSz)
            self._eob = e
            if e > 0:
                tw = min(32, TX_W[txSz])
                scan = self.get_scan(txSz, self.PlaneTxType)
                rx = cx = nr = nc = 0
                Q = self.Quant
                for c in range(e):
                    pos = scan[c]
                    i, j = divmod(pos, tw)
                    if i >= rx: rx = i + 1
                    if j >= cx: cx = j + 1
                    if Q[pos]:
                        if i >= nr: nr = i + 1
                        if j >= nc: nc = j + 1
                self._ext = (rx, cx, nr, nc)
            return e

        def reconstruct_dequant(self, plane, x, y, txSz, eob):
            return None

        def after_transform_block(self, plane, row, col, subX, subY, stepX, stepY, sbMiRow, sbMiCol):
            kind = 2 if self.use_intrabc else 1 if self.is_inter else 0
            res = int((not self.skip) and self._eob > 0)
            tt = (16 if self.Lossless else self.PlaneTxType) if res else -1
            ext = self._ext if res else (0, 0, 0, 0)
            Blocks.rec.extend((plane, self._tx, kind, res, tt, self._eob if res else 0) + ext + self._p)

    d = op.parse_file(a.stream)
    seq = sm.SequenceState()
    hdr_iter = iter(d.frame_headers)
    fb = open(a.out + ".bin", "wb")
    fj = open(a.out + ".jsonl", "w")
    off = 0
    t_all = time.monotonic()
    for fi, tl in enumerate(d.frames):
        h = None
        for h in hdr_iter:
            if h.show_existing_frame:
                seq.show_existing(h)
                continue
            break
        if h is None or (a.last is not None and fi > a.last):
            break
        ctx = seq.start_frame(h)
        t0 = time.monotonic()
        Blocks.rec = array.array("h")
        Blocks.ii = 0
        summaries = []
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]
            dec = Blocks(th, data, None, frame=ctx)
            dec.decode_tile()
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        if fi >= a.first:
            n = len(Blocks.rec) // len(BLK_FIELDS)
            Blocks.rec.tofile(fb)
            fb.flush()
            rec = dict(frame=fi, intra=bool(h.FrameIsIntra), frame_type=int(h.frame_type), show=int(h.show_frame),
                       width=int(h.UpscaledWidth), height=int(h.FrameHeight), bitdepth=int(h.BitDepth),
                       ssx=int(getattr(h, "subsampling_x", 1)), ssy=int(getattr(h, "subsampling_y", 1)), efe=int(h.enable_intra_edge_filter),
                       tiles=len(tl), off=off, n=n, ii=Blocks.ii, secs=round(time.monotonic() - t0, 1),
                       fields=BLK_FIELDS)
            off += n
            fj.write(json.dumps(rec) + "\n")
            fj.flush()
            print(f"frame {fi} {'intra' if h.FrameIsIntra else 'inter'}: {n} tx blocks ({rec['secs']} s)", flush=True)
    print(f"done: {time.monotonic() - t_all:.0f} s", flush=True)


# ---------------------------------------------------------------------------------------------------------- report
TT_CLASS = {0: "dct", 16: "wht"}
for _t in range(1, 9):
    TT_CLASS[_t] = "adst"           # ADST_DCT .. FLIPADST_ADST: both directions transform, at least one (flip)ADST
for _t in range(9, 16):
    TT_CLASS[_t] = "identity"       # IDTX, V_DCT, H_DCT, V_ADST, H_ADST, V_FLIPADST, H_FLIPADST: one way is identity
# 1D class per direction, as rtl/itx2d.sv decodes tx_type (0 DCT, 1 ADST, 2 identity)
ROW_CLS = {t: 0 for t in (0, 1, 4, 11)}
ROW_CLS.update({t: 1 for t in (2, 3, 5, 6, 7, 8, 13, 15)})
COL_CLS = {t: 0 for t in (0, 2, 5, 10)}
COL_CLS.update({t: 1 for t in (1, 3, 4, 6, 7, 8, 12, 14)})


def row_col(tt):
    if tt == 16:
        return ("wht", "wht")
    return (ROW_CLS.get(tt, 2), COL_CLS.get(tt, 2))


def load_itx_cycles(paths):
    """test_itx2d.py lines 'tx_sz  3 32x32 type  0 bd 10 ll 0 ok in 123 cycles' -> {(txSz, row_cls, col_cls): cycles}"""
    import re
    rx = re.compile(r"tx_sz\s+(\d+)\s+\d+x\s*\d+ type\s+(\d+) bd \d+ ll (\d) ok in (\d+) cycles")
    seen = defaultdict(set)
    for line in (ln for path in paths for ln in open(path)):
        m = rx.search(line)
        if not m:
            continue
        sz, tt, ll, cyc = (int(g) for g in m.groups())
        key = (sz,) + (row_col(16) if ll else row_col(tt))
        seen[key].add(cyc)
    return seen


def read_recon_csv(path):
    rows = {}
    lines = open(path).read().splitlines()
    hdr = lines[0].split(",")
    for ln in lines[1:]:
        f = ln.split(",")
        fr = int(f[0].rsplit(" ", 1)[1])
        rows[fr] = {k: int(v) for k, v in zip(hdr[1:], f[1:])}
    return rows


def pct(a, b):
    return f"{100.0 * a / b:.1f}" if b else "-"


SMALL8 = {0, 1, 5, 6}                       # 4x4 8x8 4x8 8x4
SMALL16 = SMALL8 | {2, 7, 8, 13, 14}        # + 16x16 8x16 16x8 4x16 16x4: both sides <= 16
FAST = [("(a) 4x4..8x8", lambda f: int(f[2]) in SMALL8),
        ("(b) both sides <= 16", lambda f: int(f[2]) in SMALL16),
        ("(c) DC only (eob 1), any size", lambda f: f[6] == "1"),
        ("(b) or (c)", lambda f: int(f[2]) in SMALL16 or f[6] == "1"),
        ("(d) eob <= 16, any size", lambda f: f[6] in ("1", "4", "16"))]
MODES = ["dc", "directional", "smooth", "paeth", "filter", "cfl", "palette"]


def cmd_report(a):
    itx = load_itx_cycles(a.itx_cycles) if a.itx_cycles else None
    body, heads = [], []
    p = body.append
    clips, card = [], {}
    for path in a.census:
        recs = [json.loads(l) for l in open(path)]
        clip = Path(path).stem.replace("census_", "")
        for r in recs:
            r["clip"] = clip
        clips.append((clip, recs))
        if a.recon_csv_dir:
            cp = Path(a.recon_csv_dir) / f"recon_{clip}_{a.image}.csv"
            if cp.exists():
                for fr, row in read_recon_csv(cp).items():
                    card[(clip, fr)] = row
    for clip, recs in clips:
        p(f"\n## {clip}\n")
        key = [r for r in recs if r["intra"]]
        p(f"{len(recs)} frames decoded by the model (frames {recs[0]['frame']}..{recs[-1]['frame']}, decode order), "
          f"{len(key)} of them intra frames: {[r['frame'] for r in key]}; bit depth {recs[0]['bitdepth']}, "
          f"{recs[0]['width']}x{recs[0]['height']}, {recs[0]['tiles']} tiles a frame; model time {sum(r['secs'] for r in recs):.0f} s. "
          f"Card counters: `recon_{clip}_{a.image}.csv` ({sum(1 for r in recs if (clip, r['frame']) in card)} frames matched).")
        for gname, grp in (("key", key), ("other", [r for r in recs if not r["intra"]])):
            if grp:
                p(f"\n### {clip}: {'key frames' if gname == 'key' else 'other frames'} ({len(grp)})\n")
                heads.append((clip, gname, report_group(p, grp, itx, card)))
    for gname in ("key", "other"):
        grp = [r for _, recs in clips for r in recs if r["intra"] == (gname == "key")]
        if grp and len(clips) > 1:
            p(f"\n## All clips together: {'key frames' if gname == 'key' else 'other frames'} ({len(grp)})\n")
            heads.append(("all", gname, report_group(p, grp, itx, card)))
    out = ["<!-- generated by tools/tx_census.py report; edit the tool, not these tables -->"]
    if itx is not None:
        multi = {k: sorted(v) for k, v in itx.items() if len(v) > 1}
        out.append(f"\nitx2d clocks per block (start to done) read from {', '.join('`' + x + '`' for x in a.itx_cycles)}: "
                   f"{len(itx)} (size, row class, column class) combinations measured"
                   f"{', several values for ' + str(multi) if multi else ', one value each'}.")
    out.append("\n## Headline\n")
    out.append("Per clip and frame group: transform blocks (model), how they check against the card, the card's clocks, "
               "and what each fast path would cover (% of blocks with a residual / % of the estimated ITX_W clocks; "
               "prediction: % of the estimated IP_W clocks in blocks of that size).\n")
    out.append("| clip | frames | tx blocks | = R_SETUP | w/ resid | = R_ITX_START | card ITX_W | est. / card % (card - est. a blk) | card ITX_W per resid blk | "
               "(a) blk / clk | (b) blk / clk | (c) blk / clk | (b)or(c) blk / clk | (d) blk / clk | card IP_W | IP (a) / (b) / DC clk |")
    out.append("|---|---|---:|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for clip, gname, h in heads:
        fp = " | ".join(f"{h['fast'][n][0]} / {h['fast'][n][1]}" for n, _ in FAST)
        out.append(f"| {clip} | {gname} {h['frames']} | {h['ntx']:,} | {h['chk_setup']} | {h['nres']:,} | {h['chk_res']} | "
                   f"{h['card_itx']:,} | {h['est_pct']} | {h['card_per_res']} | {fp} | {h['card_ip']:,} | {h['ip_a']} / {h['ip_b']} / {h['ip_dc']} |")
    print("\n".join(out + body))


def report_group(p, grp, itx, card):
    c = Counter()
    for r in grp:
        c.update(r["counts"])
    T = [(k.split("|"), v) for k, v in c.items() if k.startswith("T|")]
    P = [(k.split("|"), v) for k, v in c.items() if k.startswith("P|")]
    ii = sum(v for k, v in c.items() if k.startswith("II|"))
    ntx = sum(v for _, v in T)
    nres = sum(v for f, v in T if f[4] == "1")
    samp = lambda f: TX_W[int(f[2])] * TX_H[int(f[2])]
    stot = sum(samp(f) * v for f, v in T)
    sres = sum(samp(f) * v for f, v in T if f[4] == "1")
    hd = dict(frames=len(grp), ntx=ntx, nres=nres, chk_setup="-", chk_res="-", card_itx=0, est_pct="-", card_per_res="-",
              fast={n: ("-", "-") for n, _ in FAST}, card_ip=0, ip_a="-", ip_b="-", ip_dc="-")
    p(f"Transform blocks {ntx:,} (with a residual {nres:,} = {pct(nres, ntx)} %), samples {stot:,} "
      f"(in blocks with a residual {pct(sres, stot)} %); inter-intra prediction events {ii:,}.")
    cg = [r for r in grp if (r["clip"], r["frame"]) in card]
    cs = lambda name: sum(card[(r["clip"], r["frame"])][name] for r in cg)
    if cg:
        bad = []
        for r in cg:
            cr = card[(r["clip"], r["frame"])]
            m_tx = sum(v for k, v in r["counts"].items() if k[0] in "TI")
            m_res = sum(v for k, v in r["counts"].items() if k.startswith("T|") and k.split("|")[4] == "1")
            if m_tx != cr["R_SETUP"] or m_res != cr["R_ITX_START"]:
                bad.append((r["clip"], r["frame"], m_tx, cr["R_SETUP"], m_res, cr["R_ITX_START"]))
        hd["chk_setup"] = "yes" if not bad else f"{len(bad)} frames differ"
        hd["chk_res"] = hd["chk_setup"]
        p(f"\nCheck against the card, frame by frame ({len(cg)} of {len(grp)} frames have card counters): model transform "
          f"blocks + inter-intra events {sum(v for k, v in c.items() if k[0] in 'TI'):,} vs R_SETUP {cs('R_SETUP'):,}; model "
          f"blocks with a residual {nres:,} vs R_ITX_START {cs('R_ITX_START'):,}; frames that differ: {len(bad)}"
          f"{' (clip, frame, model tx, R_SETUP, model resid, R_ITX_START) ' + str(bad[:8]) if bad else ''}.")
    # ---- sizes
    p("\n| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |")
    p("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for sz in range(19):
        row = [TX_NAME[sz]]
        for lc in ("Y", "C"):
            sel = [(f, v) for f, v in T if int(f[2]) == sz and ((f[1] == "0") == (lc == "Y"))]
            n = sum(v for _, v in sel)
            r = sum(v for f, v in sel if f[4] == "1")
            row += [f"{n:,}", pct(n, ntx), pct(n * TX_W[sz] * TX_H[sz], stot), f"{r:,}"]
        if row[1] == "0" and row[5] == "0":
            continue
        p("| " + " | ".join(row) + " |")
    p("\n(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 "
      "and eob > 0. Sizes absent from the table do not occur.)")
    # ---- residual blocks: type classes and eob per size
    if nres:
        p("\nBlocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's "
          "blocks with a residual.\n")
        p("| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |")
        p("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        tot = Counter()
        for sz in range(19):
            sel = [(f, v) for f, v in T if int(f[2]) == sz and f[4] == "1"]
            n = sum(v for _, v in sel)
            if not n:
                continue
            cls = Counter(); eb = Counter()
            for f, v in sel:
                cls[TT_CLASS[int(f[5])]] += v
                eb[int(f[6])] += v
            tot["n"] += n
            tot.update({"c_" + k: v for k, v in cls.items()}); tot.update({"e_" + str(k): v for k, v in eb.items()})
            p(f"| {TX_NAME[sz]} | {n:,} | " + " | ".join(pct(cls[k], n) for k in ("dct", "adst", "identity", "wht"))
              + " | " + " | ".join(pct(eb[b], n) for b, _ in EOB_BINS) + " |")
        n = tot["n"]
        p(f"| all | {n:,} | " + " | ".join(pct(tot['c_' + k], n) for k in ("dct", "adst", "identity", "wht")) + " | "
          + " | ".join(pct(tot['e_' + str(b)], n) for b, _ in EOB_BINS) + " |")
    # ---- intra prediction
    if P:
        npb = sum(v for _, v in P)
        sp = sum(TX_W[int(f[2])] * TX_H[int(f[2])] * v for f, v in P)
        p(f"\nIntra prediction (one per transform block of an intra block, luma and chroma): {npb:,} blocks, {sp:,} samples. "
          f"Intrabc: {sum(v for f, v in T if f[3] == 'ibc'):,} transform blocks (copied, no intra prediction).\n")
        p("| size | blocks | % smp | " + " | ".join(MODES) + " |")
        p("|---|---:|---:|" + "---:|" * len(MODES))
        for sz in range(19):
            sel = [(f, v) for f, v in P if int(f[2]) == sz]
            n = sum(v for _, v in sel)
            if not n:
                continue
            mc = Counter()
            for f, v in sel:
                mc[f[3]] += v
            p(f"| {TX_NAME[sz]} | {n:,} | {pct(n * TX_W[sz] * TX_H[sz], sp)} | " + " | ".join(f"{mc[m]:,}" for m in MODES) + " |")
        for lab, plf in (("all", lambda f: True), ("luma", lambda f: f[1] == "0"), ("chroma", lambda f: f[1] != "0")):
            mc = Counter(); ms = Counter()
            for f, v in P:
                if plf(f):
                    mc[f[3]] += v; ms[f[3]] += v * TX_W[int(f[2])] * TX_H[int(f[2])]
            nb, ns = sum(mc.values()), sum(ms.values())
            p(f"| {lab}, % blocks | {nb:,} | | " + " | ".join(pct(mc[m], nb) for m in MODES) + " |")
            p(f"| {lab}, % samples | | | " + " | ".join(pct(ms[m], ns) for m in MODES) + " |")
    # ---- clocks
    if itx is not None and nres:
        res = [(f, v) for f, v in T if f[4] == "1"]
        miss = Counter(); cost = []
        for f, v in res:
            ck = itx.get((int(f[2]),) + row_col(int(f[5])))
            if not ck:
                miss[(TX_NAME[int(f[2])], int(f[5]))] += v
                continue
            cost.append((f, v, sum(ck) / len(ck)))
        est = sum(v * k for _, v, k in cost)
        line = (f"\nITX_W: estimated {est:,.0f} clocks = census counts x itx2d's unit-test clocks per (size, row class, "
                f"column class), {est / max(nres, 1):.1f} a block with a residual")
        if cg:
            cw, cst = cs("R_ITX_W"), cs("R_ITX_START")
            hd.update(card_itx=cw, est_pct=f"{pct(est, cw)} ({(cw - est) / max(cst, 1):+.1f})", card_per_res=f"{cw / max(cst, 1):.1f}")
            line += (f"; the card's R_ITX_W {cw:,} = {cw / max(cst, 1):.1f} a block (R_ITX_START {cst:,}): the estimate "
                     f"is {pct(est, cw)} % of the measured clocks, {(cw - est) / max(cst, 1):.2f} clocks a block short")
        p(line + (f"; blocks without a measured cost: {dict(miss)}" if miss else "") + ".")
        p("\n| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |")
        p("|---|---:|---:|---:|---:|---:|")
        bysz = defaultdict(lambda: [0, 0.0])
        for f, v, k in cost:
            bysz[int(f[2])][0] += v; bysz[int(f[2])][1] += v * k
        for sz in sorted(bysz, key=lambda s: -bysz[s][1]):
            n, ck = bysz[sz]
            p(f"| {TX_NAME[sz]} | {n:,} | {pct(n, nres)} | {ck:,.0f} | {pct(ck, est)} | {ck / n:.1f} |")
        bycls = defaultdict(lambda: [0, 0.0])
        for f, v, k in cost:
            bycls[TT_CLASS[int(f[5])]][0] += v; bycls[TT_CLASS[int(f[5])]][1] += v * k
        for kk in ("dct", "adst", "identity", "wht"):
            if kk in bycls:
                n, ck = bycls[kk]
                p(f"| type {kk} | {n:,} | {pct(n, nres)} | {ck:,.0f} | {pct(ck, est)} | {ck / n:.1f} |")
        p("\n| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |")
        p("|---|---:|---:|---:|")
        for name, sel in FAST:
            n = sum(v for f, v, _ in cost if sel(f)); ck = sum(v * k for f, v, k in cost if sel(f))
            hd["fast"][name] = (pct(n, nres), pct(ck, est))
            p(f"| {name} | {n:,} | {pct(n, nres)} | {pct(ck, est)} |")
    if P and cg:
        cw = cs("R_IP_W"); hd["card_ip"] = cw
        pe = [(f, v) for f, v in P if f[3] != "palette"]
        npb = sum(v for _, v in pe) + ii
        area = sum(TX_W[int(f[2])] * TX_H[int(f[2])] / 4 * v for f, v in pe)
        ovh = (cw - area) / npb if npb else 0
        p(f"\nIP_W (an estimate): the card's R_IP_W {cw:,} clocks over {npb:,} edge-predicted blocks (palette excluded, "
          f"inter-intra {ii:,} included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for {area:,.0f} = "
          f"{pct(area, cw)} %, leaving {ovh:.1f} clocks a block, taken as a fixed overhead per block. Shares by size "
          f"with w*h/4 + {ovh:.1f}:\n")
        p("| size | blocks | est. IP_W clocks | % |")
        p("|---|---:|---:|---:|")
        bysz = defaultdict(lambda: [0, 0.0])
        for f, v in pe:
            sz = int(f[2]); bysz[sz][0] += v; bysz[sz][1] += v * (TX_W[sz] * TX_H[sz] / 4 + ovh)
        tot = sum(x[1] for x in bysz.values())
        for sz in sorted(bysz, key=lambda s: -bysz[s][1]):
            p(f"| {TX_NAME[sz]} | {bysz[sz][0]:,} | {bysz[sz][1]:,.0f} | {pct(bysz[sz][1], tot)} |")
        hd["ip_a"] = pct(sum(x[1] for s, x in bysz.items() if s in SMALL8), tot)
        hd["ip_b"] = pct(sum(x[1] for s, x in bysz.items() if s in SMALL16), tot)
        bym = defaultdict(float); bymb = defaultdict(float)
        for f, v in pe:
            sz = int(f[2]); ck = v * (TX_W[sz] * TX_H[sz] / 4 + ovh)
            bym[f[3]] += ck
            if TX_W[sz] >= 32 and TX_H[sz] >= 32:
                bymb[f[3]] += ck
        hd["ip_dc"] = pct(bym["dc"], tot)
        p(f"\nPrediction clocks in blocks (a) up to 8x8: {hd['ip_a']} %, (b) both sides <= 16: {hd['ip_b']} % (estimate). "
          f"By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): "
          + ", ".join(f"{m} {pct(bym[m], tot)} ({pct(bymb[m], tot)})" for m in MODES if m != "palette") + ".")
    return hd

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    c = sp.add_parser("count")
    c.add_argument("stream"); c.add_argument("out")
    c.add_argument("--first", type=int, default=0); c.add_argument("--last", type=int, default=None)
    b = sp.add_parser("blocks")
    b.add_argument("stream"); b.add_argument("out")
    b.add_argument("--first", type=int, default=0); b.add_argument("--last", type=int, default=None)
    r = sp.add_parser("report")
    r.add_argument("census", nargs="+")
    r.add_argument("--itx-cycles", action="append", help="test_itx2d log (repeatable)"); r.add_argument("--recon-csv-dir"); r.add_argument("--image", default="u200-k4rb80-3bc7c9a")
    a = ap.parse_args()
    {"count": cmd_count, "blocks": cmd_blocks, "report": cmd_report}[a.cmd](a)


if __name__ == "__main__":
    main()
