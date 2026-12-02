#!/usr/bin/env python3
"""readch_patterns.py <outdir> [<rows file> ...] (K60-162): read-channel traffic for the memory twin.

Synthetic patterns (patch rows as ref_fetch reads them from a 4K picture, 10-bit samples stored as 16 bits):
  rl10     luma patch rows only: patches of 71 rows at stride 7680, 72 samples a row (a 64-wide unit), the patch's left
           edge anywhere (its lead in the first beat any even byte): 3 or 4 beats a row; 2,400 patches' worth is too
           long for xsim, so 60 patches = 4,260 reads, patch positions spread over the picture
  rc10     chroma rows of the same patches: 39 rows at stride 3840 (4:2:0), 40 samples: 2 or 3 beats a row
  rlc10    rl10 and rc10 interleaved patch by patch, as the two lanes' requests meet on one channel
  rl10/rc10 split for two channels: <name>.reads = the luma rows, <name>.readsC = the chroma rows (pattern two10)
Every read is one row (two where it crosses 4 KB, as ref_fetch splits it); addresses 64-byte aligned (the lead is
inside the first beat).

From a census (tools/readch_census.py rows <clip> <frame> <out>): each further argument is a file of bursts
"<lane> <address hex> <beats>" in issue order, as <file>[:<first>:<count>] (a slice: a frame is about a million
bursts, the twin plays a few thousand); the pattern <basename>.reads holds them on one channel (stream = lane) and
<basename>2.reads / <basename>2.readsC the two lanes on two channels."""
import os, random, sys

out = sys.argv[1]; os.makedirs(out, exist_ok=True)
rnd = random.Random(162)
Y, U = 0x1000_0000, 0x1400_0000                         # luma and chroma planes (64-byte aligned bases)
YS, CS = 7680, 3840                                     # 4K strides at 16 bits a sample
NP = 60


def row_reads(base, stride, x, y, rows, nsamp):
    r = []
    for k in range(rows):
        a = base + (y + k) * stride + 2 * x
        lead = a & 63
        beats = (lead + 2 * nsamp + 63) // 64
        cur = a & ~63
        while beats:                                    # bursts never cross 4 KB (ref_fetch)
            n = min(beats, (4096 - (cur & 4095)) // 64)
            r.append((cur, n)); cur += 64 * n; beats -= n
    return r


patches = []
for p in range(NP):
    x = rnd.randrange(0, 3840 - 72); y = rnd.randrange(0, 2160 - 71)
    patches.append((row_reads(Y, YS, x, y, 71, 72), row_reads(U, CS, x // 2, y // 2, 39, 40)))


def write(name, seq, ext="reads"):
    with open(os.path.join(out, "%s.%s" % (name, ext)), "w") as f:
        for stream, a, beats in seq:
            f.write("%d 0 %x %d\n" % (stream, a, beats - 1))


write("rl10", [(0, a, b) for l, c in patches for a, b in l])
write("rc10", [(1, a, b) for l, c in patches for a, b in c])
write("rlc10", [x for l, c in patches for x in [(0, a, b) for a, b in l] + [(1, a, b) for a, b in c]])
write("two10", [(0, a, b) for l, c in patches for a, b in l])
write("two10", [(1, a, b) for l, c in patches for a, b in c], "readsC")
n = sum(len(l) + len(c) for l, c in patches)
beats = sum(b for l, c in patches for _, b in l + c)
print("synthetic: %d reads, %d beats (%.2f a read)" % (n, beats, beats / n))

# the bridge2 data check: chk.readsC, the second channel's reads of the region player B writes first in
# bridge_patterns.py's chk (0x0400_0000, 256 x 1 KB), 1,200 rows of 1 to 4 beats in another order than player A's;
# run `memtwin.sh bridge2 chk` with TWIN_ARGS="CHECK=1 CHECKB=1 CHECKC=1": every beat of every player must carry its
# own address (a beat sent to the wrong channel does not)
A_CHK, N_CHK = 0x0400_0000, 256
with open(os.path.join(out, "chk.readsC"), "w") as f:
    for i in range(1200):
        a, n = A_CHK + (i * 5888 + 1984) % (N_CHK * 1024 - 512) & ~63, (3, 0, 1, 2)[i % 4]
        a -= max(0, (a & 4095) + 64 * (n + 1) - 4096)                     # never across 4 KB (ref_fetch's rule)
        f.write("0 %d %x %d\n" % (8100 if i == 0 else 0, a, n))

for arg in sys.argv[2:]:
    path, first, count = (arg.split(":") + [0, 10 ** 9])[:3] if ":" in arg else (arg, 0, 10 ** 9)
    first, count = int(first), int(count)
    name = os.path.basename(path).split(".")[0]
    rows = [l.split() for l in open(path) if l.strip() and not l.startswith("#")][first:first + count]
    seq = [(int(lane), int(a, 16), int(b)) for lane, a, b in rows]
    write(name, seq)
    write(name + "2", [x for x in seq if x[0] == 0])
    write(name + "2", [x for x in seq if x[0] == 1], "readsC")
    print("%s: %d reads, %d beats, lane 1: %d reads" % (name, len(seq), sum(x[2] for x in seq), sum(x[0] == 1 for x in seq)))
