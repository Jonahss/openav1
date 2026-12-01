#!/usr/bin/env python3
"""bridge_patterns.py <outdir> (K60-108): the data check of rf_ddr_bridge on the twin. Player B (XDMA's place) writes two
regions, each beat carrying its own address, then reads one of them back while player A (reference fetch's place)
reads rows of the other through the bridge; both check every beat (+CHECK=1 +CHECKB=1). Since K60-142 player A also
writes, as the picture flush does: 96 bursts of 64, 61, 28 and 1 beats into a third region while B writes its two, and
both players read that region back at the end (the first and the last beats of every burst). Pattern name: chk."""
import os, sys
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
A, C, N = 0x0400_0000, 0x0600_0000, 256                      # two regions of N x 1 KB
with open(os.path.join(out, "chk.writesB"), "w") as f:
    for base in (A, C):
        for i in range(N):
            f.write("0 %x 15\n" % (base + i * 1024))
with open(os.path.join(out, "chk.readsB"), "w") as f:        # after the writes: 16-beat and 3-beat reads of region C
    for i in range(N):
        f.write("0 %d %x 15\n" % (25000 if i == 0 else 3, C + i * 1024))
    for i in range(400):
        f.write("0 0 %x 2\n" % (C + (i * 448) % (N * 1024 - 256)))
with open(os.path.join(out, "chk.reads"), "w") as f:         # reference fetch: rows of 1, 2 and 4 beats of region A, two streams
    for i in range(1500):
        f.write("%d %d %x %d\n" % (i & 1, 8100 if i == 0 else (0 if i % 37 else 9), A + (i * 3840 + (i & 1) * 77 * 64) % (N * 1024 - 512) & ~63, (0, 1, 1, 3)[i % 4]))
D, ND = 0x0800_0000, 96                                      # the flush's region: ND bursts, one 4 KB page each
LEN = (63, 60, 27, 0)
with open(os.path.join(out, "chk.writes"), "w") as f:        # back to back, from the start: against B's writes
    for i in range(ND):
        f.write("%d %x %d\n" % (0 if i % 29 else 40, D + i * 4096, LEN[i % 4]))
def back(f, fmt, first_gap):
    k = 0
    for i in range(ND):
        n = LEN[i % 4] + 1
        for a, l in ((0, min(n, 16)), (n - min(n, 16), min(n, 16))) if n > 16 else ((0, n),):
            f.write(fmt % (first_gap if k == 0 else 0, D + i * 4096 + a * 64, l - 1)); k += 1
with open(os.path.join(out, "chk.reads"), "a") as f:         # after the rows above (those end about 13,000 decoder clocks in; the 96 bursts take about 4,500: twin at 0.2 us a second, 2026-12-01)
    back(f, "0 %d %x %d\n", 500)
with open(os.path.join(out, "chk.readsB"), "a") as f:
    back(f, "0 %d %x %d\n", 500)
print("chk written")
