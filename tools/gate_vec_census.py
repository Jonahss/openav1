#!/usr/bin/env python3
"""What a gate recording exercises, read from its ports (bin/gate_record.sh, WF-45): the replay can only prove an
option it sees in use, and a stream's name says nothing about what the decoder did with it.

  tools/gate_vec_census.py <shard> <vec.err> <vec.hex> <vec.hex.out> --in a,b,.. --out x,y,..

<vec.err> is tools/vcd2vec.py's stderr (one "name width" line per port, the inputs then the outputs); the vectors are
its output cut to the replayed length (inputs and outputs, each concatenated MSB-first in list order). Prints one line:

  census <shard>: rf AR <n> (packed <n>), rf2 AR <n> (packed <n>), rf2 R beats <n>, REF_CFG writes <n> (PK10 bit <n>),
  DMA_CFG PK10 writes <n>, cycles <n>

- rf / rf2 AR: read-address handshakes on m_rf_axi / m_rf2_axi (arvalid and arready in the same cycle); rf2 is the
  chroma lane's own channel, used only in an RCH2 build.
- packed: those handshakes issued while the last REF_CFG write (0x604) had bit 1 set (REF_CFG_PK10, tb/host_regs.py):
  reference reads of packed 10-bit pictures, which only a PK10 build is told to make.
- the host writes are the AXI-Lite write handshakes, address and data paired in order (dec_host takes them so).
"""
import sys, argparse
from collections import deque

R_REF_CFG, R_DMA_CFG = 0x604, 0x180          # tb/host_regs.py
REF_CFG_PK10, DMA_CFG_PK10 = 1 << 1, 1 << 1

ap = argparse.ArgumentParser()
ap.add_argument('shard'); ap.add_argument('err'); ap.add_argument('vin'); ap.add_argument('vout')
ap.add_argument('--in', dest='ins', required=True); ap.add_argument('--out', dest='outs', required=True)
a = ap.parse_args()
ins = a.ins.split(','); outs = a.outs.split(',')
width = {}
for line in open(a.err):
    t = line.split()
    if len(t) == 2 and t[1].isdigit(): width[t[0]] = int(t[1])
missing = [p for p in ins + outs if p not in width]
if missing: sys.exit(f'gate_vec_census: no width for {missing[:4]} in {a.err}')

def fields(names):
    """name -> (shift, mask) in the integer of one vector line (first name = most significant bits)"""
    total = sum(width[n] for n in names); pos = {}; hi = total
    for n in names:
        hi -= width[n]; pos[n] = (hi, (1 << width[n]) - 1)
    return pos
fi, fo = fields(ins), fields(outs)
def get(v, f, n):
    s, m = f[n]; return (v >> s) & m

need_i = ['s_axi_awaddr', 's_axi_awvalid', 's_axi_wdata', 's_axi_wvalid', 'm_rf_axi_arready',
          'm_rf2_axi_arready', 'm_rf2_axi_rvalid']
need_o = ['s_axi_awready', 's_axi_wready', 'm_rf_axi_arvalid', 'm_rf2_axi_arvalid', 'm_rf2_axi_rready']
for n in need_i:
    if n not in fi: sys.exit(f'gate_vec_census: input {n} is not recorded')
for n in need_o:
    if n not in fo: sys.exit(f'gate_vec_census: output {n} is not recorded')

rf = rf_p = rf2 = rf2_p = rf2_r = refw = refw_p = dmaw_p = cyc = 0
aw, wd = deque(), deque()
packed = False
with open(a.vin) as fin, open(a.vout) as fout:
    for li, lo in zip(fin, fout):
        vi, vo = int(li, 16), int(lo, 16); cyc += 1
        if get(vi, fi, 'm_rf_axi_arready') and get(vo, fo, 'm_rf_axi_arvalid'):
            rf += 1; rf_p += packed
        if get(vi, fi, 'm_rf2_axi_arready') and get(vo, fo, 'm_rf2_axi_arvalid'):
            rf2 += 1; rf2_p += packed
        if get(vi, fi, 'm_rf2_axi_rvalid') and get(vo, fo, 'm_rf2_axi_rready'):
            rf2_r += 1
        if get(vi, fi, 's_axi_awvalid') and get(vo, fo, 's_axi_awready'): aw.append(get(vi, fi, 's_axi_awaddr'))
        if get(vi, fi, 's_axi_wvalid') and get(vo, fo, 's_axi_wready'): wd.append(get(vi, fi, 's_axi_wdata'))
        while aw and wd:
            ad, d = aw.popleft(), wd.popleft()
            if ad == R_REF_CFG:
                refw += 1; packed = bool(d & REF_CFG_PK10); refw_p += packed
            elif ad == R_DMA_CFG and d & DMA_CFG_PK10:
                dmaw_p += 1
print(f'census {a.shard}: rf AR {rf} (packed {rf_p}), rf2 AR {rf2} (packed {rf2_p}), rf2 R beats {rf2_r}, '
      f'REF_CFG writes {refw} (PK10 bit {refw_p}), DMA_CFG PK10 writes {dmaw_p}, cycles {cyc}')
