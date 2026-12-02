#!/usr/bin/env python3
"""tools/ref_fetch_lanes.py: the lane rule of ref_fetch's eight-word writer (HW8 = 1, generate block g_w8) against the
four-word writer's (g_w4), as indices into the line buffer, by enumeration (K60-153). Prints the lanes compared and
how many differ (0); exit 1 on any difference. About a minute."""
import sys
def clip(c, last): return 0 if c < 0 else last if c > last else c
bad = n = 0
for w in (2, 4, 8, 16, 32, 64):
    nw = ((w + 3) >> 2) + 2
    for lastx in list(range(0, 140)) + [255, 256, 300, 4095]:
        for x0 in list(range(-140, lastx + 140)) + [-65536, -4000, 65535]:
            cx_lo = clip(x0 - 3, lastx); cx_hi = clip(x0 - 3 + 4 * nw - 1, lastx); nsamp = cx_hi - cx_lo + 1
            q_nl = 0 if x0 >= 3 else 127 if x0 < -124 else 3 - x0
            ns1 = (nsamp - 1) & 0x7F
            for lead in (0, 1, 31, 63):
                w_shb = (lead + 32 - q_nl) & 0xFF
                w_nr = (q_nl + ns1 + 1) & 0xFF
                w_li = (lead + ns1) & 0xFF
                for w4 in range(0, nw, 8):
                    o = w4 >> 3
                    shb = (w_shb + 32 * o) & 0xFF
                    nlo = q_nl - 32 * o; nro = w_nr - 32 * o
                    for l in range(min(32, 4 * (nw - w4))):
                        L = 4 * w4 + l
                        old = ((clip(x0 - 3 + L, lastx) & 0xFF) - (cx_lo & 0xFF) + lead) & 0xFF
                        if nlo > l: new = lead
                        elif nro <= l: new = w_li
                        else:
                            assert shb >> 6 < 3, (w, lastx, x0, lead, w4, l, shb)
                            new = shb + l - 32
                            assert 0 <= new < 192
                        n += 1
                        if new != old:
                            bad += 1
                            if bad < 5: print("DIFF", w, lastx, x0, lead, w4, l, old, new)
print(f"{n} lanes compared, {bad} differ")
sys.exit(1 if bad else 0)
