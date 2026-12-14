#!/usr/bin/env python3
"""warp_census.py <stream.ivf|.obu>... [--frames] [--min KIND=N,...]: which streams reach the corners of the local
warp's sample search (K60-192), from the syntax model alone (the frame loop of tools/mask_census.py).

blk_syntax accumulates the least-squares sums of a block's warp samples as it scans the neighbours (S_WS_P): a
sample's terms go to the sums when it is valid (ls_ok), the first scanned sample's terms are kept apart for the block
with no valid sample (ls_first, 7.10.4: NumSamples becomes 1), and a sample whose motion vector is 256 or more away
in a component adds nothing (ls_z, warp_estimation's LS_MV_MAX). Only a LOCALWARP block uses the sums, so a stream
tests a branch only through such blocks:

  warp        blocks with motion_mode LOCALWARP
  invalid     of them, a scanned sample was not valid (ls_ok = 0 on a sample of a block whose sums are used)
  first_only  of them, no scanned sample was valid: the fit is from the first sample alone (ls_first)
  far         of them, a sample the fit uses is LS_MV_MAX or more away (ls_z; only a first_only block can have one,
              a valid sample is within 112)

One line per stream; --frames adds a line per decoded frame; --min exits 1 when a stream has fewer blocks of a kind.
"""
import argparse, collections, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import tile_model as tm
import mask_census as mc

KINDS = ("warp", "invalid", "first_only", "far")
LS_MV_MAX = 256


class WarpProbe(tm.TileDecoder):
    """TileDecoder that keeps, per block position, what the warp sample search saw."""

    def find_warp_samples(self):
        self._ws = []                                # per scanned sample: (valid, |mv difference| row, col)
        super().find_warp_samples()
        if not hasattr(self, "ws_log"):
            self.ws_log = {}
        self.ws_log[(self.MiRow, self.MiCol)] = self._ws

    def add_sample(self, deltaRow, deltaCol):
        before = self.NumSamplesScanned
        nv = self.NumSamples
        super().add_sample(deltaRow, deltaCol)
        if self.NumSamplesScanned != before:
            mvRow, mvCol = self.MiRow + deltaRow, self.MiCol + deltaCol
            candSz = self.MiSizes[mvRow][mvCol]
            candRow = mvRow & ~(tm.T.Num_4x4_Blocks_High[candSz] - 1)
            candCol = mvCol & ~(tm.T.Num_4x4_Blocks_Wide[candSz] - 1)
            cmv = self.Mvs[candRow][candCol][0]
            self._ws.append((self.NumSamples != nv, abs(cmv[0] - self.Mv[0][0]), abs(cmv[1] - self.Mv[0][1])))


def kinds_of(b, ws):
    if not b.get("inter") or b.get("intrabc") or b["motion_mode"] != tm.LOCALWARP:
        return []
    out = ["warp"]
    if any(not v for v, _, _ in ws):
        out.append("invalid")
    if ws and not any(v for v, _, _ in ws):
        out.append("first_only")
        if ws[0][1] >= LS_MV_MAX or ws[0][2] >= LS_MV_MAX:
            out.append("far")
    return out


def census(path, per_frame=False):
    tot = collections.Counter(); frames = collections.defaultdict(list); n = 0
    for fi, h, decs in mc.frames_of(path, WarpProbe):
        c = collections.Counter()
        for dec in decs:
            log = getattr(dec, "ws_log", {})
            for b in dec.blocks:
                for kind in kinds_of(b, log.get((b["r"], b["c"]), [])):
                    c[kind] += 1
        n += 1
        for k in KINDS:
            if c[k]:
                frames[k].append(fi)
        tot.update(c)
        if per_frame:
            print(f"  frame {fi:3d} {h.FrameWidth}x{h.FrameHeight}  " + "  ".join(f"{k} {c[k]}" for k in KINDS if c[k]))
    print(f"{Path(path).name}: {n} frames; " + "; ".join(
        f"{k} {tot[k]}" + (f" (frames {mc.span(frames[k])})" if tot[k] else "") for k in KINDS))
    return tot


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("streams", nargs="+"); ap.add_argument("--frames", action="store_true"); ap.add_argument("--min", default="")
    a = ap.parse_args()
    want = {}
    for item in a.min.split(","):
        if item:
            k, v = item.split("=")
            if k not in KINDS:
                sys.exit(f"warp_census: unknown kind {k!r} (kinds: {', '.join(KINDS)})")
            want[k] = int(v)
    short = []
    for path in a.streams:
        tot = census(path, a.frames)
        short += [f"{Path(path).name}: {k} {tot[k]} < {v}" for k, v in want.items() if tot[k] < v]
    if short:
        sys.exit("warp_census: too few blocks: " + "; ".join(short))


if __name__ == "__main__":
    main()
