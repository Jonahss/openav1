#!/usr/bin/env python3
"""ent_census.py <stream.ivf> <out.csv> [--first N] [--last M]

What the coefficient reader's clocks depend on, per tile of every frame of a stream, from the syntax model
(tb/tile_model.py) alone (K60-186, docs/entropy-floor.md). One line per tile: frame (decode order, the numbering of
the card's perf / recon files), tile, and
  tx_zero / tx_coded   transform blocks whose all_zero symbol is 1 / 0
  eob, nz, zeros       scan positions read (the eob sum), non-zero coefficients, zero ones
  base, br, xbit, sign, esc, glen, gdata   base symbols, range symbols, eob bits, signs (dc_sign included), coefficients
                       with a Golomb part, Golomb length and data bits
  d_built    clocks the changes built on k60-ent take out of the tile (exact when msac never waits for stream bits):
             a base symbol requested in the clock the one before arrives (the coefficient before it in decode order ended
             with level 0..2), every range symbol, eob bit and Golomb bit one clock, a coefficient without a Golomb
             part one clock (stored in the clock of its sign) and one more when the coefficient before it in scan order
             has a sign and no Golomb part (its sign requested in that clock)
  d_skip     what a sign pass over the non-zero coefficients alone would take out on top (candidate "no zero visits"):
             the zero coefficients, the P_CHK clock of a sign not requested behind another, two of the three clocks
             that start the pass
Every frame is decoded (a frame's CDFs and motion field come from the ones before it); --first / --last limit what
is written.
"""
import argparse
import collections
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tb"))
import obu_parser as op          # noqa: E402
import seq_model as sm           # noqa: E402
import tile_model as tm          # noqa: E402

COLS = ["tx_zero", "tx_coded", "eob", "nz", "zeros", "base", "br", "xbit", "sign", "esc", "glen", "gdata", "d_built", "d_skip", "syms", "lits"]


class Census(tm.TileDecoder):
    def __init__(self, hdr, data, frame=None):
        super().__init__(hdr, data, None, frame=frame)
        self.n = collections.Counter()
        self.lv = None                       # the block's levels in decode order (scan order reversed)

    def flush(self):
        d, n = self.lv, self.n
        self.lv = None
        if not d:
            return
        eob = len(d)
        n["eob"] += eob
        n["base"] += eob
        n["d_built"] += sum(1 for j in range(1, eob) if d[j - 1] <= 2)
        s = d[::-1]
        notfast = 0
        for c in range(eob):
            if s[c] == 0:
                n["zeros"] += 1
                continue
            n["nz"] += 1
            fast = c >= 1 and 0 < s[c - 1] < 15
            notfast += 0 if fast else 1
            if s[c] >= 15:
                n["esc"] += 1
                n["d_built"] += 1 if fast else 0
            else:
                n["d_built"] += 2 if fast else 1
        n["d_skip"] += (eob - sum(1 for v in s if v)) + notfast + 2

    def sym(self, cdf, name):
        v = super().sym(cdf, name)
        n = self.n
        n["syms"] += 1
        if name == "all_zero":
            self.flush()
            n["tx_zero" if v else "tx_coded"] += 1
            self.lv = None if v else []
        elif name == "coeff_base_eob":
            self.lv.append(v + 1)
        elif name == "coeff_base":
            self.lv.append(v)
        elif name == "coeff_br":
            self.lv[-1] += v
            n["br"] += 1; n["d_built"] += 1
        elif name == "dc_sign":
            n["sign"] += 1
        return v

    def L(self, nbits, name):
        v = super().L(nbits, name)
        n = self.n
        n["lits"] += nbits
        if name == "sign_bit":
            n["sign"] += 1
        elif name == "eob_extra_bit":
            n["xbit"] += 1; n["d_built"] += 1
        elif name == "golomb_length_bit":
            n["glen"] += 1; n["d_built"] += 1
        elif name == "golomb_data_bit":
            n["gdata"] += 1; n["d_built"] += 1
        return v


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("ivf"); ap.add_argument("out"); ap.add_argument("--first", type=int, default=0); ap.add_argument("--last", type=int, default=1 << 30)
    a = ap.parse_args()
    d = op.Decoder()
    d.feed_ivf(open(a.ivf, "rb").read())
    frames = list(getattr(d, "frames", None) or [list(range(len(d.tiles)))])
    seq = sm.SequenceState()
    hdr_iter = iter(getattr(d, "frame_headers", []))
    t0 = time.time()
    with open(a.out, "w") as fh:
        fh.write("frame,tile,bytes," + ",".join(COLS) + "\n")
        for fi, tl in enumerate(frames):
            if fi > a.last:
                break
            h = None
            for h in hdr_iter:
                if h.show_existing_frame:
                    seq.show_existing(h)
                    continue
                break
            if h is None or h.show_existing_frame:
                h = d.tiles[tl[0]][0]
            ctx = seq.start_frame(h)
            sums = []
            for k, ti in enumerate(tl):
                dec = Census(d.tiles[ti][0], d.tiles[ti][1], frame=ctx)
                dec.decode_tile()
                dec.flush()
                if fi >= a.first:
                    fh.write(f"{fi},{k},{len(d.tiles[ti][1])}," + ",".join(str(dec.n[c]) for c in COLS) + "\n")
                    fh.flush()
                sums.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
                del dec
            seq.end_frame(h, sums, frame_cdfs=ctx.cdfs)
            print(f"frame {fi}: {len(tl)} tiles, {time.time() - t0:.0f} s", flush=True)


if __name__ == "__main__":
    main()
