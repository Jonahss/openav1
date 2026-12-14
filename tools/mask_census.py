#!/usr/bin/env python3
"""mask_census.py <stream.ivf|.obu>... [--frames] [--min KIND=N,...]: which streams reach the blend masks of
reconstruction (K60-191), from the syntax model alone (no reconstruction; the frame loop of tools/mc_census.py).

recon_top keeps three kinds of mask: the masked-compound banks (filled from the wedge masters for WEDGE, from the
prediction pair for DIFFWTD), the inter-intra blend (smooth by mode, or a wedge), and the overlapped-block weights.
A stream tests one of them only if it has blocks of that kind, so this counts them:

  wedge     compound blocks with compound_type WEDGE
  diff0/1   compound blocks with compound_type DIFFWTD, by mask_type
  ii_smooth inter-intra blocks blended by interintra_mode (II_DC / II_V / II_H / II_SMOOTH counted apart with --frames)
  ii_wedge  inter-intra blocks blended by a wedge
  obmc      blocks with motion_mode OBMC

One line per stream: blocks of each kind and the frames that hold them; --frames adds a line per decoded frame
(decode order, show_existing headers skipped: the frame numbers of the benches). --min exits 1 when a stream has
fewer blocks of a kind than asked (for a suite that claims to cover it), e.g. --min wedge=1,diff0=1,diff1=1.
"""
import argparse, collections, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op

KINDS = tm.MASK_KINDS
II_NAMES = ("ii_dc", "ii_v", "ii_h", "ii_smooth_mode")


def frames_of(path, cls=tm.TileDecoder):
    """The syntax model over a stream: yields (frame number, frame header, the frame's tile decoders after decode).
    Frame numbers are decode order with show_existing headers skipped, the numbering of the benches. cls: a
    tm.TileDecoder subclass, for a census that needs more than the block records (tools/warp_census.py)."""
    d = op.parse_file(path)
    seq = sm.SequenceState()
    hdr_iter = iter(d.frame_headers)
    for fi, tl in enumerate(d.frames):
        h = None
        for h in hdr_iter:
            if h.show_existing_frame:
                seq.show_existing(h); continue
            break
        if h is None:
            return
        ctx = seq.start_frame(h)
        decs = []; summaries = []
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]
            dec = cls(th, data, None, frame=ctx)
            dec.decode_tile()
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
            decs.append(dec)
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        yield fi, h, decs


def census(path, per_frame=False, out=sys.stdout):
    tot = collections.Counter(); frames = collections.defaultdict(list); sizes = collections.defaultdict(collections.Counter)
    nframes = 0
    for fi, h, decs in frames_of(path):
        c = collections.Counter(); inter = 0
        for dec in decs:
            for b in dec.blocks:
                inter += bool(b.get("inter") and not b.get("intrabc"))
                for kind in tm.mask_kinds(b):
                    c[kind] += 1
                    sizes[kind][b["size"]] += 1
                    if kind == "ii_smooth":
                        c[II_NAMES[b["interintra_mode"]]] += 1
        nframes += 1
        for kind in KINDS:
            if c[kind]:
                frames[kind].append(fi)
        tot.update(c)
        if per_frame:
            print(f"  frame {fi:3d} {h.FrameWidth}x{h.FrameHeight} inter blocks {inter:6d}  "
                  + "  ".join(f"{k} {c[k]}" for k in KINDS + II_NAMES if c[k]), file=out)
    name = Path(path).name
    print(f"{name}: {nframes} frames; " + "; ".join(
        f"{k} {tot[k]}" + (f" (frames {span(frames[k])})" if tot[k] else "") for k in KINDS), file=out)
    if per_frame:
        for k in KINDS:
            if tot[k]:
                print(f"  {k} block sizes: " + ", ".join(f"{bsize_name(s)} {n}" for s, n in sorted(sizes[k].items())), file=out)
        if tot["ii_smooth"]:
            print("  inter-intra modes: " + ", ".join(f"{k} {tot[k]}" for k in II_NAMES), file=out)
    return tot


def span(fs):
    """Frame numbers as ranges: [1, 2, 3, 7] -> '1-3,7'."""
    out = []; i = 0
    while i < len(fs):
        j = i
        while j + 1 < len(fs) and fs[j + 1] == fs[j] + 1:
            j += 1
        out.append(str(fs[i]) if i == j else f"{fs[i]}-{fs[j]}")
        i = j + 1
    return ",".join(out)


def bsize_name(s):
    return f"{4 * tm.T.Num_4x4_Blocks_Wide[s]}x{4 * tm.T.Num_4x4_Blocks_High[s]}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("streams", nargs="+"); ap.add_argument("--frames", action="store_true"); ap.add_argument("--min", default="")
    a = ap.parse_args()
    want = {}
    for item in a.min.split(","):
        if item:
            k, n = item.split("=")
            if k not in KINDS:
                sys.exit(f"mask_census: unknown kind {k!r} (kinds: {', '.join(KINDS)})")
            want[k] = int(n)
    short = []
    for path in a.streams:
        tot = census(path, a.frames)
        short += [f"{Path(path).name}: {k} {tot[k]} < {n}" for k, n in want.items() if tot[k] < n]
    if short:
        sys.exit("mask_census: too few blocks: " + "; ".join(short))


if __name__ == "__main__":
    main()
