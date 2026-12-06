#!/usr/bin/env python3
"""mc_census.py <stream.ivf> <out-prefix> [--first N] [--last M]: one record per inter block of a stream, from the
syntax model alone (no reconstruction; the frame loop of tools/fetch_census.py), for tools/mc_whatif.py (K60-175) and
the whole-sample motion vector census (K60-145).

<out-prefix>.bin    int16 records of FIELDS, the inter blocks (and intra block copies) of every frame in the model's
                    decode order (tile by tile)
<out-prefix>.jsonl  one line per decoded frame (decode order, show_existing headers skipped: the numbering of the
                    card's perf / recon csv files): frame, bytes, first record, records, luma samples of the picture,
                    intra blocks. A reference of another size than the frame (scaled prediction) is not told apart: the 4K clips
                    have none (no reference scaling in their sequence headers; check before using this elsewhere)

FIELDS: r, c (in 4x4 units), size (BLOCK_*), flags, ref0, ref1, mv0 row, mv0 col, mv1 row, mv1 col (1/8 luma sample),
interp0, interp1 (interp_filter[0] / [1]), obmc neighbours, chroma units.
flags: 1 compound, 2 OBMC, 4 local warp, 8 a global-motion warp candidate (GLOBALMV / GLOBAL_GLOBALMV with a
non-translational model on list 0 or 1), 16 inter-intra, 32 masked compound (WEDGE / DIFFWTD), 64 has chroma,
128 intra block copy, 256 skip, 512 chroma predicted per luma 4x4 unit (the block record's cmv units, ncmv of them;
their motion is the neighbours' and is not recorded),
1024 distance-weighted compound.
"""
import argparse, json, sys, time
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op

FIELDS = ("r", "c", "size", "flags", "ref0", "ref1", "mv0r", "mv0c", "mv1r", "mv1c", "interp0", "interp1", "nobmc", "ncmv")
F_COMP, F_OBMC, F_LWARP, F_GWARP, F_II, F_MASK, F_CHROMA, F_IBC, F_SKIP, F_CMV, F_DIST = (1 << i for i in range(11))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("stream"); ap.add_argument("prefix")
    ap.add_argument("--first", type=int, default=0); ap.add_argument("--last", type=int, default=1 << 30)
    a = ap.parse_args()
    d = op.parse_file(a.stream)
    seq = sm.SequenceState()
    hdr_iter = iter(d.frame_headers)
    BW4 = tm.T.Num_4x4_Blocks_Wide; BH4 = tm.T.Num_4x4_Blocks_High
    nrec = 0
    with open(a.prefix + ".bin", "wb") as fb, open(a.prefix + ".jsonl", "w") as fj:
        for fi, tl in enumerate(d.frames):
            h = None
            for h in hdr_iter:
                if h.show_existing_frame:
                    seq.show_existing(h); continue
                break
            if h is None or fi > a.last:
                break
            ctx = seq.start_frame(h)
            t0 = time.monotonic()
            summaries = []; nbytes = 0; rows = []; intra = 0
            ssx, ssy = h.subsampling_x, h.subsampling_y
            for k, ti in enumerate(tl):
                th, data = d.tiles[ti]
                nbytes += len(data)
                dec = tm.TileDecoder(th, data, None, frame=ctx)
                dec.decode_tile()
                summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
                if fi < a.first:
                    continue
                for b in dec.blocks:
                    if not (b.get("inter") or b.get("intrabc")):
                        intra += 1; continue
                    bw4, bh4 = BW4[b["size"]], BH4[b["size"]]
                    ibc = bool(b.get("intrabc"))
                    comp = (not ibc) and b["ref"][1] > 0
                    haschroma = ((b["r"] & 1) or not (bh4 & 1) or not ssy) and ((b["c"] & 1) or not (bw4 & 1) or not ssx)
                    gw = False
                    if not ibc and not h.force_integer_mv and b["ymode"] in (tm.GLOBALMV, tm.GLOBAL_GLOBALMV):
                        gw = h.GmType[b["ref"][0]] > tm.TRANSLATION or (comp and h.GmType[b["ref"][1]] > tm.TRANSLATION)
                    mvs = [tuple(b["mv"])] if ibc else list(b["mvs"])
                    if len(mvs) < 2: mvs.append((0, 0))
                    cmv = b.get("cmv"); nc = len(cmv["units"]) if cmv else 0
                    ob = b.get("obmc"); no = len(ob) if isinstance(ob, (list, tuple)) else 0
                    fl = (F_COMP * comp | F_OBMC * (b["motion_mode"] == tm.OBMC and not ibc) | F_LWARP * (b["motion_mode"] == tm.LOCALWARP and not ibc)
                          | F_GWARP * gw | F_II * bool(b["interintra"] and not ibc)
                          | F_MASK * bool(comp and b["compound_type"] in (tm.COMPOUND_WEDGE, tm.COMPOUND_DIFFWTD))
                          | F_CHROMA * bool(haschroma) | F_IBC * ibc | F_SKIP * bool(b["skip"]) | F_CMV * (nc > 0)
                          | F_DIST * bool(comp and b["compound_type"] == tm.COMPOUND_DISTANCE))
                    ip = b["interp"]
                    rows.append((b["r"], b["c"], b["size"], fl, b["ref"][0], max(b["ref"][1], -1), mvs[0][0], mvs[0][1], mvs[1][0], mvs[1][1],
                                 ip[0], ip[1], no, nc))
            seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
            if fi < a.first:
                continue
            arr = np.array(rows, dtype=np.int16).reshape(-1, len(FIELDS))
            fb.write(arr.tobytes())
            fj.write(json.dumps(dict(frame=fi, bytes=nbytes, first=nrec, n=len(rows), intra_blocks=intra, frame_type=int(h.frame_type),
                                     w=int(h.FrameWidth), h=int(h.FrameHeight), ssx=int(ssx), ssy=int(ssy), fimv=int(h.force_integer_mv),
                                     fields=list(FIELDS))) + "\n"); fj.flush(); fb.flush()
            nrec += len(rows)
            print("frame", fi, nbytes, "bytes", len(rows), "inter blocks", round(time.monotonic() - t0), "s", flush=True)


if __name__ == "__main__":
    main()
