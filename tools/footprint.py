#!/usr/bin/env python3
"""Footprint census by block from fpga/u200/footprint.tcl's output (K60-146):
    tools/footprint.py <dir> [--root sys_i/host/inst/u/u_dec] [--split 10000] [--min 1000] [--md]
<dir> holds util_hier.rpt (report_utilization -hierarchical, full depth) and cells.tsv (name, REF_NAME, site per
primitive cell). One row per block, descending from --root until a block is under --split total LUTs (or has no
children; children under --min LUTs are summed in one row): total LUTs, logic LUTs, LUTRAM, SRL, FF, RAMB36, RAMB18,
URAM, DSP, and the CLB sites (SLICE sites) that hold at least one of its cells. A CLB shared by two blocks counts for
both, so the CLB column does not add up; the '(own)' row of a block is what sits in the block itself and not in a
child (the report's total minus the children's)."""
import collections
import re
import sys

COLS = ("lut", "logic", "lutram", "srl", "ff", "b36", "b18", "uram", "dsp")
CLB_SITES = 147780  # xcu200: 1,182,240 LUTs / 8


def read_hier(path):
    """{path: (module, [counts])}, children {path: [child paths]} in report order."""
    rows, kids, stack = {}, collections.defaultdict(list), []
    for line in open(path):
        if not line.startswith("|") or "Instance" in line:
            continue
        cells = line.split("|")[1:-1]
        if len(cells) != 2 + len(COLS):
            continue
        raw = cells[0].rstrip()
        name = raw.strip()
        depth = (len(raw) - len(raw.lstrip(" ")) - 1) // 2
        try:
            nums = [float(x) for x in cells[2:]]
        except ValueError:
            continue
        if name.startswith("(") and name.endswith(")"):
            continue  # the "(block)" own-row; recomputed below
        del stack[depth:]
        stack.append(name)
        p = "/".join(stack[1:])  # drop sys_wrapper: cell names start at sys_i
        mod = re.sub(r"(_\d+)+$", "", re.sub(r"^sys_host_0_", "", cells[1].strip()))
        rows[p] = (mod, nums)
        if depth > 0:
            kids["/".join(stack[1:-1])].append(p)
    return rows, kids


def read_clb(path, rows):
    sites = collections.defaultdict(set)
    for line in open(path):
        name, ref, loc = (line.rstrip("\n").split("\t") + ["", ""])[:3]
        if not loc.startswith("SLICE_"):
            continue
        parts = name.split("/")
        for i in range(1, len(parts)):
            p = "/".join(parts[:i])
            if p in rows:
                sites[p].add(loc)
    return {p: len(s) for p, s in sites.items()}


def main():
    a = sys.argv[1:]
    d = a[0]
    root = a[a.index("--root") + 1] if "--root" in a else "sys_i/host/inst/u/u_dec"
    split = float(a[a.index("--split") + 1]) if "--split" in a else 10000
    rows, kids = read_hier(d + "/util_hier.rpt")
    clb = read_clb(d + "/cells.tsv", rows)
    out = []
    minrow = float(a[a.index("--min") + 1]) if "--min" in a else 1000

    def walk(p, depth):
        mod, n = rows[p]
        out.append((depth, p, mod, n, clb.get(p, 0)))
        ch = kids.get(p, [])
        if n[0] >= split and ch:
            own = [n[i] - sum(rows[c][1][i] for c in ch) for i in range(len(COLS))]
            small = [c for c in ch if rows[c][1][0] < minrow]
            for c in sorted([c for c in ch if c not in small], key=lambda c: -rows[c][1][0]):
                walk(c, depth + 1)
            if small:
                rest = [sum(rows[c][1][i] for c in small) for i in range(len(COLS))]
                out.append((depth + 1, p + "/(%d more under %d LUT)" % (len(small), minrow), "", rest, None))
            out.append((depth + 1, p + "/(own)", "", own, None))

    walk(root, 0)
    md = "--md" in a
    hdr = ["block", "module", "LUT", "logic", "LUTRAM", "SRL", "FF", "RAMB36", "RAMB18", "URAM", "DSP", "CLB"]
    if md:
        print("| " + " | ".join(hdr) + " |")
        print("|" + "---|" * len(hdr))
    for depth, p, mod, n, c in out:
        leaf = p[len(root):].lstrip("/").split("/")[-1] if depth else root.split("/")[-1]
        name = ("&nbsp;&nbsp;" if md else "  ") * depth + leaf
        vals = ["%d" % v if v == int(v) else "%.1f" % v for v in n]
        cs = "" if c is None else "%d" % c
        if md:
            print("| " + " | ".join([name, mod] + vals + [cs]) + " |")
        else:
            print("%-48s %-28s " % (name, mod[:28]) + " ".join("%8s" % v for v in vals) + " %8s" % cs)
    for p in ("sys_i/host", root):
        if p in clb:
            print("\n%s: CLB sites holding one of its cells: %d of %d (%.2f %%)" % (p, clb[p], CLB_SITES,
                                                                               100.0 * clb[p] / CLB_SITES))


if __name__ == "__main__":
    main()
