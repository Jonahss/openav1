#!/usr/bin/env python3
"""mv_census.py stream.ivf first last (K60-145): how much of each frame is inter prediction with whole-sample motion
vectors, from the syntax model alone (no reconstruction; the frame loop of tools/fetch_census.py).

Per frame, in luma samples of the picture (block width x height; a compound block counts once, under "compound"):
  whole     single reference, no OBMC / warp, both MV parts a multiple of 8 (1/8 luma sample units): luma is a copy;
  whole_c   of those, both parts a multiple of 16: 4:2:0 chroma is a copy too (its positions are MV / 2);
  zero      of those, MV = (0, 0);
  frac      single reference, no OBMC / warp, a fractional part in luma;
  compound  two references; compound_whole: of those, both MVs whole in luma (an average of two copies; the
            compound kind, plain average or weighted / masked, is not told apart);
  other     OBMC or warped motion (motion_mode != 0);
  not inter = the picture's samples in none of these (intra blocks, intra block copy, and a frame's intra frames).
The last line sums the frames by size class in bytes, as tools/host/perf_classes.py does.
A reference of another size than the frame (scaled prediction) is not told apart here: the five 4K clips have none
(their sequence headers have no reference scaling; check before using this on other streams)."""
import sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op
path, lo, hi = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
d = op.parse_file(path)
seq = sm.SequenceState()
hdr_iter = iter(d.frame_headers)
BW = [4 * n for n in tm.T.Num_4x4_Blocks_Wide]
BH = [4 * n for n in tm.T.Num_4x4_Blocks_High]
KEYS = ("whole", "whole_c", "zero", "frac", "compound", "compound_whole", "other")
BINS = [500, 5000, 20000, 50000, 100000]
cls = {}
H = {}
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
    c = dict.fromkeys(KEYS, 0)
    summaries = []; nbytes = 0
    for k, ti in enumerate(tl):
        th, data = d.tiles[ti]
        nbytes += len(data)
        dec = tm.TileDecoder(th, data, None, frame=ctx)
        dec.decode_tile()
        summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        if fi < lo:
            continue
        for b in dec.blocks:
            if not b.get("inter") or b.get("intrabc"):
                continue
            w, hh = BW[b["size"]], BH[b["size"]]
            kind = "compound" if b["ref"][1] > 0 else "single"
            key = (kind, w, hh)
            H[key] = H.get(key, 0) + 1
    seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
    print("frame", fi, nbytes, "bytes", round(time.monotonic() - t0), "s", flush=True)
tot = sum(n * w * hh for (k, w, hh), n in H.items())
print("inter luma samples", tot)
for kind in ("single", "compound"):
    for wmin, wmax in ((4, 8), (16, 16), (32, 32), (64, 128)):
        blocks = sum(n for (k, w, hh), n in H.items() if k == kind and wmin <= w <= wmax)
        samp = sum(n * w * hh for (k, w, hh), n in H.items() if k == kind and wmin <= w <= wmax)
        # writer clocks of the luma patch, unscaled: (h + 7) rows of ceil((ceil(w / 4) + 2) / 4) quads, per list, units of at most 64
        wr = sum(n * (2 if k == "compound" else 1) * (max(1, w // 64) * max(1, hh // 64)) * (min(hh, 64) + 7) * -(-((min(w, 64) + 3) // 4 + 2) // 4) for (k, w, hh), n in H.items() if k == kind and wmin <= w <= wmax)
        wr8 = sum(n * (2 if k == "compound" else 1) * (max(1, w // 64) * max(1, hh // 64)) * (min(hh, 64) + 7) * -(-((min(w, 64) + 3) // 4 + 2) // 8) for (k, w, hh), n in H.items() if k == kind and wmin <= w <= wmax)
        print(f"{kind:9s} width {wmin:3d}..{wmax:3d}: blocks {blocks:8d} samples {100 * samp / tot:5.1f} % luma writer clocks at 4 words {wr:10d}, at 8 words {wr8:10d}")
