#!/usr/bin/env python3
"""Storage by array from cells.tsv (fpga/u200/footprint.tcl): LUT-RAM cells (one LUT each) and flip-flops grouped by
the register / memory name they were inferred from (the cell name up to "_reg"), largest first.
    tools/footprint_mem.py <cells.tsv> [--min-ff 4096] [--min-lutram 256]"""
import collections
import re
import sys

a = sys.argv[1:]
minff = int(a[a.index("--min-ff") + 1]) if "--min-ff" in a else 4096
minlr = int(a[a.index("--min-lutram") + 1]) if "--min-lutram" in a else 256
ff, lr = collections.Counter(), collections.Counter()
stem = re.compile(r"^(.*?_reg)(\[|_|$)")
for line in open(a[0]):
    name, ref, loc = (line.rstrip("\n").split("\t") + ["", ""])[:3]
    m = stem.match(name)
    key = m.group(1) if m else name.rsplit("/", 1)[0] + "/?"
    key = re.sub(r"^sys_i/host/inst/u/", "", key)
    if ref in ("FDRE", "FDSE", "FDCE", "FDPE"):
        ff[key] += 1
    elif ref.startswith("RAMD") or ref.startswith("RAMS"):
        lr[key] += 1
print("FLIP-FLOP ARRAYS (bits >= %d)" % minff)
for k, v in ff.most_common():
    if v < minff: break
    print("FF %8d  %s" % (v, k))
print("LUT-RAM ARRAYS (LUTs >= %d)" % minlr)
for k, v in lr.most_common():
    if v < minlr: break
    print("LUTRAM %8d  %s" % (v, k))
