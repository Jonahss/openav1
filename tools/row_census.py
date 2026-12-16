#!/usr/bin/env python3
"""What a tile engine would have to hold to run a superblock row ahead of reconstruction (K60-176), from the syntax
model (tb/tile_model.py) over whole clips: per frame, per tile, per superblock row of the tile, the block records,
transform records, transform blocks with coefficients, scan positions (the eob sum) and non-zero coefficients. The
same quantities as tb/test_tile_syntax.py's row_* profile lines (tools/ent_profile.py --rows), without the RTL, so
every frame of a clip can be counted (the model takes 5 to 48 s a 4K frame).

  count:  row_census.py count <stream.ivf> <out.jsonl> [--last M]
          one JSON line per decoded frame (decode order, show_existing headers skipped: the numbering of the card's
          perf / recon csv files): sb (64 or 128), and per tile a list of rows [blk, tx, txnz, eob, nz], one entry per
          SUPERBLOCK row of the tile (128 lines when the stream uses 128x128 superblocks).
  report: row_census.py report <clip.jsonl>... [--depths N,N,...]
          per clip: the largest and the 50 / 90 / 99 / 99.9 % row (over all rows of all tiles of all frames) in events
          (block + transform records), transform blocks with coefficients and non-zero coefficients; and for each
          depth of a non-zero store (--depths, entries), the share of rows that fit whole.
"""
import argparse
import json
import os
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tb"))
F = ["blk", "tx", "txnz", "eob", "nz"]


def cmd_count(a):
    import tile_model as tm, seq_model as sm, obu_parser as op

    class Rows(tm.TileDecoder):
        """The syntax model with its reconstruction hooks used for counting (and the dequantisation skipped)."""
        rows = None
        shift = 4                                    # MI rows a superblock row: 16 (64 lines) or 32

        def row(self, mi_row):
            r = (mi_row - self.h.MiRowStart) >> self.shift
            while len(self.rows) <= r:
                self.rows.append([0, 0, 0, 0, 0])
            return self.rows[r]

        def decode_block(self, r, c, subSize):
            self.row(r)[0] += 1
            return super().decode_block(r, c, subSize)

        def compute_prediction(self):
            return None

        def predict_block(self, plane, startX, startY, txSz, x, y, subX, subY, sbMiRow, sbMiCol, stepX, stepY):
            # called once per transform_block() that passes the frame-edge check, before its coefficients: the record
            self._row = self.row((startY << (subY if plane else 0)) >> 2)
            self._row[1] += 1

        def coeffs(self, plane, startX, startY, txSz):
            e = super().coeffs(plane, startX, startY, txSz)
            if e > 0:
                q = self.Quant
                self._row[2] += 1
                self._row[3] += e
                # the model clears Quant only as far as this size's segEob: positions past it hold older blocks
                seg = 512 if txSz in (tm.TX_16X64, tm.TX_64X16) else min(1024, tm.T.Tx_Width[txSz] * tm.T.Tx_Height[txSz])
                self._row[4] += sum(1 for i in range(seg) if q[i])
            return e

        def reconstruct_dequant(self, plane, x, y, txSz, eob):
            return None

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
        sb128 = bool(getattr(h, "use_128x128_superblock", 0))
        Rows.shift = 5 if sb128 else 4
        tiles, summaries, nbytes = [], [], 0
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]
            nbytes += len(data)
            Rows.rows = []
            dec = Rows(th, data, None, frame=ctx)
            dec.decode_tile()
            tiles.append(Rows.rows)
            summaries.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        seq.end_frame(h, summaries, frame_cdfs=ctx.cdfs)
        out.write(json.dumps(dict(frame=fi, intra=bool(h.FrameIsIntra), sb=128 if sb128 else 64, tile_bytes=nbytes,
                                  secs=round(time.monotonic() - t0, 1), tiles=tiles)) + "\n")
        out.flush()
        big = max((r[1] + r[0], r[4]) for t in tiles for r in t)
        print(f"frame {fi} {'intra' if h.FrameIsIntra else 'inter'} sb{128 if sb128 else 64}: {len(tiles)} tiles, "
              f"{nbytes} bytes, largest row {big[0]} events / {max(r[4] for t in tiles for r in t)} non-zero "
              f"({time.monotonic() - t0:.1f} s)", flush=True)
    print(f"ROW_CENSUS_DONE {a.stream}: {time.monotonic() - t_all:.0f} s", flush=True)


def q(v, p):
    return v[min(len(v) - 1, int(p * len(v)))]


def cmd_report(a):
    depths = [int(x) for x in a.depths.split(",")]
    for path in a.census:
        fr = [json.loads(l) for l in open(path)]
        if not fr:
            sys.exit(f"row_census: {path}: no frames")
        rows = [(f["frame"], ti, ri, r) for f in fr for ti, t in enumerate(f["tiles"]) for ri, r in enumerate(t)]
        ev = sorted(r[0] + r[1] for _, _, _, r in rows); tz = sorted(r[2] for _, _, _, r in rows)
        eo = sorted(r[3] for _, _, _, r in rows); nz = sorted(r[4] for _, _, _, r in rows)
        print(f"== {os.path.basename(path)}: {len(fr)} frames, superblock {fr[0]['sb']}, {len(rows)} tile rows")
        print(f"{'a tile row holds':<34}{'50 %':>9}{'90 %':>9}{'99 %':>9}{'99.9 %':>9}{'largest':>9}")
        for name, v in (("events (block + transform records)", ev), ("transform blocks with coefficients", tz),
                        ("scan positions (eob sum)", eo), ("non-zero coefficients", nz)):
            print(f"{name:<34}{q(v, .5):>9,}{q(v, .9):>9,}{q(v, .99):>9,}{q(v, .999):>9,}{v[-1]:>9,}")
        w = max(rows, key=lambda x: x[3][4])
        print(f"largest non-zero row: frame {w[0]} tile {w[1]} row {w[2]}: {dict(zip(F, w[3]))}")
        w = max(rows, key=lambda x: x[3][0] + x[3][1])
        print(f"largest event row:    frame {w[0]} tile {w[1]} row {w[2]}: {dict(zip(F, w[3]))}")
        print("rows that fit whole in a non-zero store of N entries: "
              + ", ".join(f"{d:,}: {100 * sum(1 for x in nz if x <= d) / len(nz):.2f} %" for d in depths))
        print()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    c = sp.add_parser("count"); c.add_argument("stream"); c.add_argument("out"); c.add_argument("--last", type=int, default=None)
    r = sp.add_parser("report"); r.add_argument("census", nargs="+"); r.add_argument("--depths", default="4096,8192,16384,32768")
    a = ap.parse_args()
    {"count": cmd_count, "report": cmd_report}[a.cmd](a)


if __name__ == "__main__":
    main()
