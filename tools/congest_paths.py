#!/usr/bin/env python3
# congest_paths.py <census.txt>...: the PATH lines of fpga/u200/congest.tcl grouped by net class (start and end
# register names with indices stripped), one line per class with the worst slack, net share, fanout, SLRs, regions.
import re,sys
for f in sys.argv[1:]:
    print("==", f)
    seen=set()
    for l in open(f):
        if not l.startswith("PATH"): continue
        head, pins = l.split(" | ")
        a = head.split()
        d = dict(zip(a[2::2], a[3::2]))
        sp, ep = [p.strip().replace("sys_i/host/inst/u/u_dec/","") for p in pins.split(" -> ")]
        cls = re.sub(r"\[\d+\]|_rep__\d+|_\d+", "", sp.rsplit("/",1)[0]) + " -> " + re.sub(r"\[\d+\]|_rep__\d+|_\d+","", ep.rsplit("/",2)[0])
        k=(a[1],cls)
        if k in seen: continue
        seen.add(k)
        print(f"{a[1]} slack {d['slack']} req {d['req']} net {d['net']} ({d['share']}) lv {d['levels']} fo {d['maxfanout']} SLR {d['SLR']} regions {d['regions']} dist {d['direct']}/{d['travelled']} | {sp} -> {ep}")
