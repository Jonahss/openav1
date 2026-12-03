#!/usr/bin/env python3
"""Group near_crit.tcl censuses into families and count the images each family appears in.
usage: nc_families.py [--top N] [--within S] [--tsv out.tsv] <census.txt> ...
A family is (start register -> destination module / cell kind / pin): engine, plane, UltraRAM and bit indices, replicas
and Vivado's split-RAM suffixes stripped, so g_e[0..3].u_ts/u_cdf/mem_reg_bram_N/ADDRBWRADDR[k] is one family.
--within S keeps endpoints with slack < S (default: all in the file; the census threshold). The image name is the
file's basename without .txt. Censuses from before 2026-12-03 have six columns (no clocks, cell kind or fan-out):
those columns print as '-'."""
import collections, os, re, sys

def norm(pin):
    p = pin.replace("sys_i/host/inst/u/", "").replace("sys_i/host/inst/", "")
    p = re.sub(r"_replica(_\d+)?", "", p)
    p = re.sub(r"\[\d+\]", "[]", p)
    p = re.sub(r"_rep(__\d+)?", "", p)
    return p

def start_reg(pin):
    p = re.sub(r"/[A-Z0-9_\[\]]+$", "", norm(pin))   # the clock pin
    p = re.sub(r"_reg(_\d+)*(_bram_\d+)?(_i_\d+)?$", "_reg", p)
    p = re.sub(r"mem_reg_\d+_bram_\d+", "mem_reg", p)
    return p

def dest_kind(pin, ref):
    p = norm(pin)
    cell, _, pn = p.rpartition("/")
    pn = re.sub(r"\[\]$", "", pn)
    mod = cell.rpartition("/")[0]
    leaf = cell.rpartition("/")[2]
    leaf = re.sub(r"_reg(_\d+)*(_bram_\d+)?(_i_\d+)?$", "_reg", leaf)
    leaf = re.sub(r"(mem_reg)_\d+(_bram_\d+)?", r"\1", leaf)
    if ref and ref != "-":
        r = ref
        if r.startswith(("FD", "LD")): leaf = f"{leaf}(FF)"; r = None
        elif r.startswith("RAMB") or r.startswith("URAM") or r.startswith("DSP") or r.startswith("RAM"): leaf = f"{re.sub(r'_reg$', '', leaf)}({r})"
        else: leaf = f"{leaf}({r})"
    return f"{mod}/{leaf}.{pn}"

def main(a):
    top, within, tsv = 40, None, None
    files = []
    while a:
        x = a.pop(0)
        if x == "--top": top = int(a.pop(0))
        elif x == "--within": within = float(a.pop(0))
        elif x == "--tsv": tsv = a.pop(0)
        else: files.append(x)
    fam = collections.defaultdict(list)
    per_img = {}
    for fn in files:
        img = os.path.basename(fn).removesuffix(".txt")
        n = nf = 0
        for line in open(fn):
            if line.startswith("#") or not line.strip(): continue
            f = line.split()
            s = float(f[0])
            if within is not None and s >= within: continue
            ref = f[9] if len(f) > 9 else "-"
            rec = dict(img=img, slack=s, lv=int(f[1]), logic=float(f[4]), net=float(f[5]),
                       req=float(f[6]) if len(f) > 6 else None, sclk=f[7] if len(f) > 7 else "-", eclk=f[8] if len(f) > 8 else "-",
                       fo1=int(f[10]) if len(f) > 10 else None, fomax=int(f[11]) if len(f) > 11 else None, ep=f[3])
            fam[(start_reg(f[2]), dest_kind(f[3], ref))].append(rec)
            n += 1; nf += s < 0
        per_img[img] = (n, nf)
    for img, (n, nf) in per_img.items(): print(f"# {img}: {n} endpoints, {nf} failing")
    print(f"{sum(len(v) for v in fam.values())} endpoints in {len(fam)} families over {len(per_img)} images")
    rows = sorted(fam.items(), key=lambda kv: (-len({r['img'] for r in kv[1]}), min(r['slack'] for r in kv[1])))
    hdr = "imgs  ends  worst  best   lv     net%  fo1      fomax   clk     start -> destination"
    print(hdr)
    out = []
    for (s, e), v in rows[:top] if top else rows:
        imgs = sorted({r['img'] for r in v})
        lv = (min(r['lv'] for r in v), max(r['lv'] for r in v))
        netp = [100 * r['net'] / (r['logic'] + r['net']) for r in v if r['logic'] + r['net'] > 0]
        fo1 = [r['fo1'] for r in v if r['fo1'] is not None]
        fom = [r['fomax'] for r in v if r['fomax'] is not None]
        clk = ",".join(sorted({f"{r['sclk']}>{r['eclk']}" for r in v}))
        rng = lambda x: f"{min(x)}-{max(x)}" if x else "-"
        line = (f"{len(imgs):3d} {len(v):5d} {min(r['slack'] for r in v):6.3f} {max(r['slack'] for r in v):6.3f} "
                f"{lv[0]:2d}-{lv[1]:<2d} {min(netp):3.0f}-{max(netp):<3.0f} {rng(fo1):8s} {rng(fom):7s} {clk:7s} {s} -> {e}")
        print(line)
        out.append((len(imgs), len(v), min(r['slack'] for r in v), max(r['slack'] for r in v), f"{lv[0]}-{lv[1]}",
                    f"{min(netp):.0f}-{max(netp):.0f}", rng(fo1), rng(fom), clk, s, e, " ".join(imgs)))
    if tsv:
        with open(tsv, "w") as fh:
            fh.write("images\tendpoints\tworst\tbest\tlevels\tnet_pct\tfo_first\tfo_max\tclocks\tstart\tdestination\timage_list\n")
            for r in out: fh.write("\t".join(str(x) for x in r) + "\n")

main(sys.argv[1:])
