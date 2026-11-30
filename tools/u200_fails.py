#!/usr/bin/env python3
# u200_fails.py [since YYYY-MM-DD]: for every image in ~/logs/u200-builds.log, the clocks (intra, inter, other path
# groups) whose setup WNS is negative in its impl_timing.rpt, and whether a decoder clock (o0 = clk, o1 = clk2x) is
# among them. Written for WF-34 (2026-11-29): most NOT-MET images missed only inside XDMA / the DDR4 controller.
import os, re, sys
since = sys.argv[1] if len(sys.argv) > 1 else "2026-11-20"
seen = set()
for line in open(os.path.expanduser("~/logs/u200-builds.log")):
    if line[:10] < since: continue
    m = re.match(r"(\S+) (u200-\S+) rc=(\d+) (.*?) (MET|NOT-MET) \[", line)
    if not m: continue
    img = m.group(2)
    rpt = os.path.expanduser(f"~/openav1-synth/{img}/impl_timing.rpt")
    if img in seen or not os.path.exists(rpt): continue
    seen.add(img)
    t = open(rpt).read()
    per = re.search(r"\| Clock Summary.*?\n(.*?)\| Intra Clock Table", t, re.S)
    periods = {}
    for l in (per.group(1).splitlines() if per else []):
        mm = re.match(r"\s*(\S+)\s+\{[\d. ]+\}\s+([\d.]+)\s+([\d.]+)", l)
        if mm: periods[mm.group(1)] = mm.group(3)
    bad = []
    sec = re.search(r"\| Intra Clock Table(.*?)\| Inter Clock Table(.*?)\| Other Path Groups Table(.*?)\| Timing Details", t, re.S)
    for name, body in zip(("intra", "inter", "other"), sec.groups() if sec else ()):
        for l in body.splitlines():
            f = l.split()
            if name == "intra" and len(f) >= 4:
                try: w = float(f[1])
                except ValueError: continue
                if w < 0: bad.append(f"{f[0]}({periods.get(f[0],'?')}MHz) {f[1]} n={f[3]}")
            elif name == "inter" and len(f) >= 5:
                try: w = float(f[2])
                except ValueError: continue
                if w < 0: bad.append(f"{f[0]}->{f[1]} {f[2]} n={f[4]}")
            elif name == "other" and len(f) >= 6:
                try: w = float(f[3])
                except ValueError: continue
                if w < 0: bad.append(f"{f[0]} {f[1]}->{f[2]} {f[3]} n={f[5]}")
    dec = [b for b in bad if b.startswith(("o0", "o1"))]
    print(f"{img} {m.group(5)} | {m.group(4)} | failing: {'; '.join(bad) or 'none'} | decoder clocks failing: {'yes' if dec else 'no'}")
