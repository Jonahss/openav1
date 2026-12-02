#!/usr/bin/env python3
"""readch_census.py (K60-162): the reference read channel's traffic, row by row, from the syntax model alone: every
ref_fetch request the reconstruction stage issues (rtl/recon_top.sv B_MC_PL .. B_MC_OB, both lanes: the chroma lane's
u_lb/u_rf takes a chroma strip when lb_ok, u_rf everything else) and every row and burst ref_fetch reads for it
(rtl/ref_fetch.sv A_IDLE .. A_AR). It answers: how many beats would the same rows take if the pictures were stored
otherwise (10-bit samples packed instead of 16 bits; rows read from a beat boundary).

  readch_census.py counts <clip.ivf> <first> <last> [<recon csv>]
      one line per frame from <first> to <last> (decode order, as the card's recon_<clip>_<image>.csv numbers them):
      reads and beats as built (the card's M_rf_reads / M_rf_beats when the csv is given) and the alternatives below;
      a TOTAL line over the frames.
  readch_census.py rows <clip.ivf> <frame> <out>
      the bursts of one frame in issue order, "<lane> <address hex> <beats>", for tools/memtwin/readch_patterns.py
      (plane bases are made up: slot r of reference r at 0x1000_0000 + r * 0x400_0000, planes 0x1C0_0000 apart)

Rules (each read from the RTL named):
  - request: a strip of a unit, a list; region rows y0 - 3 .. y0 + h + 3 (h + 7), columns cx_lo = clip(x0 - 3) ..
    cx_hi = clip(x0 - 3 + 4 (ceil(w / 4) + 2) - 1), clip to [0, plane width - 1]; rows clamp to [0, height - 1]
    (ref_fetch A_IDLE); unscaled strips 64 x 64 (B_MC_STRIP ss = 6), x0 = x + ((2 mv) >> subX) >> 4;
  - warp units (LOCALWARP with a valid fit, or GLOBALMV / GLOBAL_GLOBALMV of a ROTZOOM / AFFINE model with a valid
    shear; unit >= 8 x 8, not sub-8x8 chroma) in 8 x 8 strips; a warping list's patch is (8 + 7) x (8 + 8) from
    ix4 - 7, iy4 - 7 (B_MC_STRIP2: rf_x0 = ix4 - 4, w = h = 8); the other list of such a unit 8 x 8 translational strips;
  - sub-8x8 chroma (4-wide or 4-high luma, 4:2:0, someUseIntra clear): units of 2 (or 4) samples from the luma 4x4s'
    motion (blk_rec_t.cmv); lists = 2 when the block is compound (mc_comp);
  - OBMC (motion_mode 1): after a plane's own strips, the above neighbours (plane block >= 8 x 8), then the left ones,
    one strip each, min(w, step4 * 4 >> subX) x min(h / 2, 32 >> subY) above, min(w / 2, 32 >> subX) x min(h,
    step4 * 4 >> subY) left (B_MC_OB);
  - a row's bytes: nsamp samples, 1 or 2 bytes each (16 when the bit depth is above 8); its lead the first sample's
    byte offset modulo 64 (plane bases and strides are multiples of 64: dec_host.sv); beats ceil((lead + bytes) / 64);
    bursts of at most 16 beats, never across 4 KB (plane bases assumed 4 KB aligned);
  - lane 1 (the chroma lane) when plane != 0 and not OBMC, inter-intra, a masked compound or intra block copy (lb_ok).
Intra block copy is not modelled (counted, none expected in camera video); scaled references are refused.

Alternatives (16-bit-stored pictures only; 8-bit pictures read the same in all):
  nolead     the same bytes from a beat boundary: ceil(bytes / 64) (what the lead costs)
  p10        10-bit samples packed, 51 to a 64-byte beat (2 bits spare), every picture row starting on a beat:
             floor(cx_hi / 51) - floor(cx_lo / 51) + 1
  p12        12-bit slots, 42 to a beat: floor(cx_hi / 42) - floor(cx_lo / 42) + 1
  p10n       packed 10-bit from a beat boundary: ceil(nsamp / 51)"""
import csv
import sys
import time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op, av1_tables as T   # noqa: E402

PREC = 16
DIV_LUT_BITS, DIV_LUT_PREC_BITS = 8, 14
TRANS_CLAMP, NONDIAG_CLAMP = 1 << 23, 1 << 13
GLOBALS = (tm.GLOBALMV, tm.GLOBAL_GLOBALMV)


def round2signed(x, n):
    if n == 0:
        return x
    return ((x + (1 << (n - 1))) >> n) if x >= 0 else -((-x + (1 << (n - 1))) >> n)


def clip3(lo, hi, x):
    return lo if x < lo else hi if x > hi else x


def resolve_divisor(d):
    n = abs(d).bit_length() - 1
    e = abs(d) - (1 << n)
    f = round2signed(e, n - DIV_LUT_BITS) if n > DIV_LUT_BITS else e << (DIV_LUT_BITS - n)
    return n + DIV_LUT_PREC_BITS, (-T.Div_Lut[f] if d < 0 else T.Div_Lut[f])


def shear_valid(wp):
    a0 = clip3(-32768, 32767, wp[2] - (1 << PREC)); b0 = clip3(-32768, 32767, wp[3])
    ds, df = resolve_divisor(wp[2])
    g0 = clip3(-32768, 32767, round2signed((wp[4] << PREC) * df, ds))
    d0 = clip3(-32768, 32767, wp[5] - round2signed(wp[3] * wp[4] * df, ds) - (1 << PREC))
    a, b, g, d = (round2signed(v, 6) << 6 for v in (a0, b0, g0, d0))
    return not (4 * abs(a) + 7 * abs(b) >= (1 << PREC) or 4 * abs(g) + 4 * abs(d) >= (1 << PREC))


def local_warp(blk):
    """7.11.3.8 from the record's seven least-squares sums: (valid, params)"""
    A00, A01, A11, Bx0, Bx1, By0, By1 = blk["ls"]
    det = A00 * A11 - A01 * A01
    if det == 0:
        return False, None
    ds, df = resolve_divisor(det)
    ds -= PREC
    if ds < 0:
        df <<= -ds; ds = 0
    nd = lambda v: clip3(-NONDIAG_CLAMP + 1, NONDIAG_CLAMP - 1, round2signed(v * df, ds))
    dg = lambda v: clip3((1 << PREC) - NONDIAG_CLAMP + 1, (1 << PREC) + NONDIAG_CLAMP - 1, round2signed(v * df, ds))
    p = [0] * 6
    p[2] = dg(A11 * Bx0 - A01 * Bx1); p[3] = nd(-A01 * Bx0 + A00 * Bx1)
    p[4] = nd(A11 * By0 - A01 * By1); p[5] = dg(-A01 * By0 + A00 * By1)
    w4, h4 = T.Num_4x4_Blocks_Wide[blk["size"]], T.Num_4x4_Blocks_High[blk["size"]]
    midY, midX = blk["r"] * 4 + h4 * 2 - 1, blk["c"] * 4 + w4 * 2 - 1
    mvy, mvx = blk["mvs"][0]
    vx = mvx * (1 << (PREC - 3)) - (midX * (p[2] - (1 << PREC)) + midY * p[3])
    vy = mvy * (1 << (PREC - 3)) - (midX * p[4] + midY * (p[5] - (1 << PREC)))
    p[0] = clip3(-TRANS_CLAMP, TRANS_CLAMP - 1, vx); p[1] = clip3(-TRANS_CLAMP, TRANS_CLAMP - 1, vy)
    return shear_valid(p), p


class Frame:
    def __init__(self, h):
        self.h = h
        self.W, self.H = h.UpscaledWidth, h.FrameHeight
        self.sx, self.sy = h.subsampling_x, h.subsampling_y
        self.b16 = h.BitDepth > 8
        self.c = dict(req=0, rows=0, reads=0, beats=0, nolead=0, p10=0, p12=0, p10n=0, warp_units=0, obmc=0, ibc=0,
                      cmv_units=0, lane1_beats=0)
        self.out = None                                  # rows mode: list of (lane, address, beats) bursts

    def request(self, lane, pl, ref, x0, y0, w, h):
        """one ref_fetch request: all its rows and bursts"""
        sx, sy = (self.sx, self.sy) if pl else (0, 0)
        lastx, lasty = ((self.W + sx) >> sx) - 1, ((self.H + sy) >> sy) - 1
        bps = 2 if self.b16 else 1
        stride = -(-((lastx + 1) * bps) // 64) * 64
        nw = ((w + 3) >> 2) + 2
        cx_lo = clip3(0, lastx, x0 - 3); cx_hi = clip3(0, lastx, x0 - 3 + 4 * nw - 1)
        ns = cx_hi - cx_lo + 1; nb = ns * bps
        lead = (cx_lo * bps) & 63
        beats = (lead + nb + 63) >> 6
        c = self.c
        c["req"] += 1
        base = 0x1000_0000 + ref * 0x400_0000 + pl * 0x1C0_0000
        for k in range(h + 7):
            yy = clip3(0, lasty, y0 - 3 + k)
            a = base + yy * stride + cx_lo * bps
            # bursts: <= 16 beats, never across 4 KB
            cur, left = a & ~63, beats
            while left:
                n = min(16, left, (4096 - (cur & 4095)) >> 6)
                c["reads"] += 1
                if self.out is not None:
                    self.out.append((lane, cur, n))
                cur += 64 * n; left -= n
            c["rows"] += 1; c["beats"] += beats
            if lane:
                c["lane1_beats"] += beats
            if self.b16:
                c["nolead"] += (nb + 63) >> 6
                c["p10"] += cx_hi // 51 - cx_lo // 51 + 1
                c["p12"] += cx_hi // 42 - cx_lo // 42 + 1
                c["p10n"] += -(-ns // 51)
            else:
                c["nolead"] += (nb + 63) >> 6
                c["p10"] += beats; c["p12"] += beats; c["p10n"] += (nb + 63) >> 6

    def block(self, b):
        h = self.h
        if b.get("intrabc"):
            self.c["ibc"] += 1
            return
        if not b.get("inter"):
            return
        size = b["size"]
        bw4, bh4 = T.Num_4x4_Blocks_Wide[size], T.Num_4x4_Blocks_High[size]
        comp = b["ref"][1] > 0
        mm = b["motion_mode"]
        ii = bool(b.get("interintra"))
        mb = (comp and b["compound_type"] in (tm.COMPOUND_WEDGE, tm.COMPOUND_DIFFWTD)) or (ii and b.get("wedge_interintra"))
        has_chroma = not ((self.sx and bw4 == 1 and (b["c"] & 1) == 0) or (self.sy and bh4 == 1 and (b["r"] & 1) == 0))
        # warp per list (B_MC_INIT / B_MC_WSET): w_use[l] = candidate and warp_setup valid
        fim = h.force_integer_mv
        w_use = [False, False]; w_par = [None, None]
        for l in range(1 + comp):
            ref = b["ref"][l]
            if l == 0 and not fim and mm == tm.LOCALWARP:
                w_use[0], w_par[0] = local_warp(b)
            elif not fim and b["ymode"] in GLOBALS and h.GmType[ref] > tm.TRANSLATION:
                w_use[l], w_par[l] = shear_valid(h.gm_params[ref]), h.gm_params[ref]
        for pl in range(3 if has_chroma else 1):
            sx, sy = (self.sx, self.sy) if pl else (0, 0)
            psz = T.Subsampled_Size[size][sx][sy]
            pw, ph = T.Num_4x4_Blocks_Wide[psz] * 4, T.Num_4x4_Blocks_High[psz] * 4
            bx, by = (b["c"] >> sx) << 2, (b["r"] >> sy) << 2
            cmv = b.get("cmv")
            cmv_units = pl != 0 and ((bw4 == 1 and self.sx) or (bh4 == 1 and self.sy)) and cmv is not None and not cmv["intra"]
            lane = 1 if (pl != 0 and mm != tm.OBMC and not ii and not mb) else 0
            if cmv_units:
                uw, uh = (bw4 * 4) >> sx, (bh4 * 4) >> sy
                uc = 2 if (bw4 == 1 and self.sx) else 1; ur = 2 if (bh4 == 1 and self.sy) else 1
                units = []
                for i in range(ur):
                    for j in range(uc):
                        u = cmv["units"][i * uc + j]
                        units.append((bx + j * uw, by + i * uh, uw, uh, u["ref"], u["mvs"]))
                self.c["cmv_units"] += len(units)
            else:
                units = [(bx, by, pw, ph, b["ref"], b["mvs"])]
            for ux, uy, uw, uh, refs, mvs in units:
                uwarp = (w_use[0] or (comp and w_use[1])) and not cmv_units and uw >= 8 and uh >= 8
                self.c["warp_units"] += uwarp
                ss = 3 if uwarp else 6
                nsc, nsr = (uw >> 3, uh >> 3) if uwarp else ((uw + 63) >> 6, (uh + 63) >> 6)
                for sr in range(nsr):
                    for sc in range(nsc):
                        sw = min(uw - (sc << ss), 1 << ss); sh = min(uh - (sr << ss), 1 << ss)
                        px, py = ux + (sc << ss), uy + (sr << ss)
                        for l in range(1 + comp):
                            ref = refs[l] if l < len(refs) else refs[0]
                            if uwarp and w_use[l]:
                                p = w_par[l]
                                srcx, srcy = (px + 4) << sx, (py + 4) << sy
                                x4 = (p[2] * srcx + p[3] * srcy + p[0]) >> sx
                                y4 = (p[4] * srcx + p[5] * srcy + p[1]) >> sy
                                self.request(lane, pl, ref, (x4 >> 16) - 4, (y4 >> 16) - 4, 8, 8)
                            else:
                                mv = mvs[l] if l < len(mvs) else mvs[0]
                                mvx2, mvy2 = (mv[1] * 2) >> sx, (mv[0] * 2) >> sy
                                self.request(lane, pl, ref, px + (mvx2 >> 4), py + (mvy2 >> 4), sw, sh)
            if mm == tm.OBMC:
                self.c["obmc"] += pl == 0
                ob = b.get("obmc") or dict(above=[], left=[])
                for pas, ents in ((0, ob["above"][:4]), (1, ob["left"][:4])):
                    if pas == 0 and psz < 3:
                        continue
                    for e in ents:
                        sw4 = e["step4"] * 4
                        if pas == 0:
                            w = min(sw4 >> sx, pw); hh = min(32 >> sy, ph >> 1)
                            ux, uy = bx + ((e["off"] * 4) >> sx), by
                        else:
                            w = min(32 >> sx, pw >> 1); hh = min(sw4 >> sy, ph)
                            ux, uy = bx, by + ((e["off"] * 4) >> sy)
                        mvx2, mvy2 = (e["mv"][1] * 2) >> sx, (e["mv"][0] * 2) >> sy
                        self.request(0, pl, e["ref"], ux + (mvx2 >> 4), uy + (mvy2 >> 4), w, hh)


def frames(path, lo, hi, want_rows=False):
    d = op.parse_file(path)
    seq = sm.SequenceState()
    hdr_iter = iter(d.frame_headers)
    for fi, tl in enumerate(d.frames):
        h = None
        for h in hdr_iter:
            if h.show_existing_frame:
                seq.show_existing(h); continue
            break
        if h is None or fi > hi:
            break
        ctx = seq.start_frame(h)
        t0 = time.monotonic()
        fr = Frame(h)
        if want_rows and fi >= lo:
            fr.out = []
        summaries = []
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]
            dec = tm.TileDecoder(th, data, None, frame=ctx)
            dec.decode_tile()
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
            if fi >= lo and not h.FrameIsIntra:
                for b in dec.blocks:
                    fr.block(b)
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        if fi >= lo:
            yield fi, h, fr, time.monotonic() - t0


def card_rows(path):
    if not path:
        return {}
    rows = list(csv.reader(open(path)))
    hd = rows[0]
    ir, ib = hd.index("M_rf_reads"), hd.index("M_rf_beats")
    out = {}
    for r in rows[1:]:
        try:
            out[int(r[0].rsplit(" ", 1)[1])] = (int(r[ir]), int(r[ib]))
        except (ValueError, IndexError):
            continue
    return out


def main():
    verb = sys.argv[1]
    if verb == "counts":
        path, lo, hi = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
        card = card_rows(sys.argv[5] if len(sys.argv) > 5 else None)
        keys = ("req", "rows", "reads", "beats", "nolead", "p10", "p12", "p10n", "lane1_beats", "warp_units", "obmc", "ibc", "cmv_units")
        tot = dict.fromkeys(keys, 0); ctot = [0, 0]; nf = 0
        for fi, h, fr, dt in frames(path, lo, hi):
            c = fr.c
            cr = card.get(fi)
            line = "frame %d %s bd%d: " % (fi, "intra" if h.FrameIsIntra else "inter", h.BitDepth) + " ".join("%s %d" % (k, c[k]) for k in keys)
            if cr:
                line += " | card reads %d beats %d (census / card: reads %.4f beats %.4f)" % (cr[0], cr[1], c["reads"] / cr[0] if cr[0] else 0, c["beats"] / cr[1] if cr[1] else 0)
                ctot[0] += cr[0]; ctot[1] += cr[1]
            print(line + " (%.0f s)" % dt, flush=True)
            for k in keys:
                tot[k] += c[k]
            nf += 1
        line = "TOTAL %d frames %d..%d: " % (nf, lo, hi) + " ".join("%s %d" % (k, tot[k]) for k in keys)
        if ctot[1]:
            line += " | card reads %d beats %d (census / card: reads %.4f beats %.4f)" % (ctot[0], ctot[1], tot["reads"] / ctot[0], tot["beats"] / ctot[1])
        print(line)
        if tot["beats"]:
            print("BEATS vs as built: nolead %.4f p10 %.4f p12 %.4f p10n %.4f; beats a read as built %.3f" % tuple(
                [tot[k] / tot["beats"] for k in ("nolead", "p10", "p12", "p10n")] + [tot["beats"] / max(tot["reads"], 1)]))
    elif verb == "rows":
        path, fno, out = sys.argv[2], int(sys.argv[3]), sys.argv[4]
        for fi, h, fr, dt in frames(path, fno, fno, want_rows=True):
            with open(out, "w") as f:
                f.write("# %s frame %d: %d bursts, %d beats\n" % (path, fi, len(fr.out), fr.c["beats"]))
                for lane, a, n in fr.out:
                    f.write("%d %x %d\n" % (lane, a, n))
            print("frame %d: %d bursts, %d beats -> %s" % (fi, len(fr.out), fr.c["beats"], out))
    else:
        print(__doc__); sys.exit(2)


if __name__ == "__main__":
    main()
