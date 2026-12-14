#!/usr/bin/env python3
"""xcheck_inter_recon.py <stream.ivf|.obu> <reference.yuv>: the model's reconstruction of every shown picture of an
inter stream against a reference decoder's output (`aomdec --rawvideo --i420 -o reference.yuv stream.ivf`, 8-bit).

The inter benches (dec_inter at TS_STAGE=recon) compare the RTL with the model's pictures, so a stream added to them
is only as good as the model on that stream. This is the model's own check, without the RTL. It needs a stream with
no in-loop filter, no super-resolution and no film grain (the reconstruction is then the output picture) and stops
on any other; encode with --loopfilter-control=0 --enable-cdef=0 --enable-restoration=0.

Prints one line per shown picture and exits 1 on the first difference or on a picture count that does not match.
"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import seq_model as sm, obu_parser as op, recon_model as rm


def unfiltered(h, seq_hdr):
    why = []
    if tuple(h.loop_filter_level[:2]) != (0, 0): why.append(f"loop filter levels {h.loop_filter_level}")
    if getattr(h, "enable_cdef", 0) and not (h.CodedLossless or h.allow_intrabc): why.append("CDEF enabled")
    if any(h.FrameRestorationType): why.append("loop restoration")
    if h.use_superres: why.append("super-resolution")
    if getattr(seq_hdr, "film_grain_params_present", 0): why.append("film grain parameters present")
    return why


def picture_bytes(planes, w, hgt, ssx, ssy):
    out = bytearray()
    for p, pl in enumerate(planes):
        pw = w if p == 0 else (w + ssx) >> ssx
        ph = hgt if p == 0 else (hgt + ssy) >> ssy
        for row in pl[:ph]:
            out += bytes(row[:pw])
    return bytes(out)


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    path, refpath = sys.argv[1:]
    d = op.Decoder()
    raw = open(path, "rb").read()
    (d.feed_annexb if path.endswith(".obu") else d.feed_ivf)(raw)
    ref = open(refpath, "rb").read()
    seq = sm.SequenceState()
    store = {}                                   # slot -> (picture bytes, decoded-frame number)
    shown = []                                   # (picture bytes, what)
    fi = -1
    frames = iter(d.frames)
    for h in d.frame_headers:
        if h.show_existing_frame:
            seq.show_existing(h)
            pic = store[h.frame_to_show_map_idx]
            shown.append((pic[0], f"frame {pic[1]} shown again"))
            if h.frame_type == 0:
                for i in range(8):
                    store[i] = pic
            continue
        fi += 1
        tile_idx = next(frames)
        why = unfiltered(h, d.seq)
        if h.BitDepth != 8: why.append(f"{h.BitDepth}-bit")
        if why:
            sys.exit(f"xcheck_inter_recon: frame {fi} of {Path(path).name}: {', '.join(why)}: the reconstruction is not the output picture")
        ctx = seq.start_frame(h)
        frame = {"refs": {s: v[2] for s, v in store.items()}}
        summaries = []
        for k, ti in enumerate(tile_idx):
            th, data = d.tiles[ti]
            dec = rm.FrameRecon(th, data, frame, ctx=ctx)
            dec.decode_tile()
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        pic = (picture_bytes(frame["planes"], h.FrameWidth, h.FrameHeight, h.subsampling_x, h.subsampling_y), fi,
               dict(planes=frame["planes"], upscaled_width=h.UpscaledWidth, frame_height=h.FrameHeight, hdr=d.tiles[tile_idx[0]][0]))
        for i in range(8):
            if (h.refresh_frame_flags >> i) & 1:
                store[i] = pic
        if h.show_frame:
            shown.append((pic[0], f"frame {fi}"))
    pos = 0; bad = 0
    for n, (pic, what) in enumerate(shown):
        r = ref[pos:pos + len(pic)]; pos += len(pic)
        if r == pic:
            print(f"picture {n} ({what}): identical, {len(pic)} bytes")
        else:
            first = next((i for i in range(min(len(r), len(pic))) if r[i] != pic[i]), min(len(r), len(pic)))
            ndiff = sum(a != b for a, b in zip(r, pic))
            print(f"picture {n} ({what}): DIFFERENT, {ndiff} bytes of {len(pic)}, first at byte {first}")
            bad += 1
    if pos != len(ref):
        sys.exit(f"xcheck_inter_recon: the model shows {len(shown)} pictures ({pos} bytes), the reference file has {len(ref)} bytes")
    if bad:
        sys.exit(f"xcheck_inter_recon: {bad} of {len(shown)} pictures differ")
    print(f"{Path(path).name}: {len(shown)} shown pictures of {fi + 1} decoded frames identical to {Path(refpath).name}")


if __name__ == "__main__":
    main()
