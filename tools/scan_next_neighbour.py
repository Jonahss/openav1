#!/usr/bin/env python3
"""scan_next_neighbour.py: which context neighbour the next scan position can be (K60-186).

coef_rd works out a coefficient's contexts while the coefficient decoded before it (the next one in scan order) is
still in flight, and adds that one's level when it is a neighbour. It compares it with neighbours 0 (to the right)
and 1 (below) only. This prints, over every scan table and each class's five offsets, how often the next scan
position is neighbour 0..4: columns 2..4 must read 0.  Run from the repo root: python tools/scan_next_neighbour.py
"""
import re
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import av1_tables as T          # noqa: E402
OFF = {"2D": [(0,1),(1,0),(1,1),(0,2),(2,0)], "H": [(0,1),(1,0),(0,2),(0,3),(0,4)], "V": [(0,1),(1,0),(2,0),(3,0),(4,0)]}
tot = 0; hits = {k: [0]*5 for k in OFF}
for name in dir(T):
    m = re.match(r"(Default|Mrow|Mcol)_Scan_(\d+)x(\d+)$", name)
    if not m: continue
    w, h = int(m.group(2)), int(m.group(3)); s = getattr(T, name)
    for c in range(len(s) - 1):
        r0, c0 = divmod(s[c], w); r1, c1 = divmod(s[c + 1], w)     # s[c+1] is decoded just before s[c]
        tot += 1
        for k, o in OFF.items():
            for i, (dr, dc) in enumerate(o):
                if (r0 + dr, c0 + dc) == (r1, c1): hits[k][i] += 1
print("scan steps", tot, hits)
assert all(v[2:] == [0, 0, 0] for v in hits.values()), "a scan steps to a neighbour coef_rd does not compare"
