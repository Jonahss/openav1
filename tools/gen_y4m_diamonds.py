#!/usr/bin/env python3
"""gen_y4m_diamonds.py <out.y4m> [--w 384 --h 256 --frames 10 --shapes 6 --speed 1 --seed 1]: diamonds with a texture of their
own moving over a panning textured background, 4:2:0 8-bit. Every diamond edge is an oblique occlusion edge, which is
where an encoder picks wedge compound and inter-intra prediction (K60-191: the inter suite had 10 wedge and 8
inter-intra blocks in all).

streams/inter/inter_wedge_8bit.ivf (108 wedge compound, 259 smooth and 273 wedge inter-intra blocks in frames 1-9,
tools/mask_census.py) is, with aomenc 3.12.1:
  tools/gen_y4m_diamonds.py s16.y4m --shapes 16 --seed 3
  aomenc s16.y4m -o inter_wedge_8bit.ivf --ivf --passes=2 --end-usage=q --cq-level=50 --lag-in-frames=8 \
      --kf-max-dist=30 --limit=10 --cpu-used=0 --enable-diff-wtd-comp=0 --enable-obmc=0 \
      --loopfilter-control=0 --enable-cdef=0 --enable-restoration=0
The in-loop filters are off so that the reconstruction is the output picture and tools/xcheck_inter_recon.py can hold
the model against aomdec on it. A lower --cq-level gives fewer masked blocks (32: 51 wedge, 20: 17)."""
import argparse, numpy as np
ap = argparse.ArgumentParser(); ap.add_argument("out"); ap.add_argument("--w", type=int, default=384); ap.add_argument("--h", type=int, default=256)
ap.add_argument("--frames", type=int, default=10); ap.add_argument("--shapes", type=int, default=6); ap.add_argument("--speed", type=float, default=1.0); ap.add_argument("--seed", type=int, default=1)
a = ap.parse_args()
rng = np.random.default_rng(a.seed)
W, H = a.w, a.h
def texture(scale, lo, hi):
    """Band-limited noise, tiled, so that sub-sample motion has something to filter."""
    n = rng.random((H * 2 // scale + 2, W * 2 // scale + 2))
    t = np.kron(n, np.ones((scale, scale)))[:H * 2, :W * 2]
    k = np.ones(5) / 5
    t = np.apply_along_axis(lambda r: np.convolve(r, k, "same"), 1, t)
    t = np.apply_along_axis(lambda r: np.convolve(r, k, "same"), 0, t)
    return lo + (hi - lo) * t
bg = texture(6, 40, 200); fgs = [texture(4, 20, 235) for _ in range(a.shapes)]
cu = texture(16, 90, 170); cv = texture(16, 90, 170)
shapes = [dict(cx=rng.uniform(40, W - 40), cy=rng.uniform(40, H - 40), r=rng.uniform(22, 46), vx=a.speed * rng.uniform(-5, 5), vy=a.speed * rng.uniform(-4, 4),
               kx=rng.uniform(0.5, 2.0)) for _ in range(a.shapes)]
yy, xx = np.mgrid[0:H, 0:W]
with open(a.out, "wb") as f:
    f.write(f"YUV4MPEG2 W{W} H{H} F30:1 Ip A1:1 C420jpeg\n".encode())
    for t in range(a.frames):
        ox, oy = int(round(1.5 * t)), int(round(0.75 * t))
        y = bg[oy:oy + H, ox:ox + W].copy()
        u = cu[oy:oy + H, ox:ox + W].copy(); v = cv[oy:oy + H, ox:ox + W].copy()
        for s, tex in zip(shapes, fgs):
            cx, cy = s["cx"] + s["vx"] * t, s["cy"] + s["vy"] * t
            m = (np.abs(xx - cx) * s["kx"] + np.abs(yy - cy)) < s["r"]          # a diamond: four oblique edges
            sx, sy = int(round(cx)) % W, int(round(cy)) % H
            y[m] = np.roll(np.roll(tex[:H, :W], sy, 0), sx, 1)[m]
            u[m] = 255 - u[m]
        f.write(b"FRAME\n"); f.write(np.clip(y, 0, 255).astype(np.uint8).tobytes())
        f.write(np.clip(u[::2, ::2], 0, 255).astype(np.uint8).tobytes()); f.write(np.clip(v[::2, ::2], 0, 255).astype(np.uint8).tobytes())
