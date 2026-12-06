"""Clocks a strip through a prediction lane (rtl/mc_lane.sv: reference fetch, filter, writer) as a function of its
size, its motion vector's phase and single / compound, measured (K60-175, docs/mc-floor.md): for each case MR_N
identical units back to back at different places of a 10-bit picture in the AXI memory model, every sample compared
with tb/recon_model.py as tb/test_mc_lane.py does.

Per case one line "RATE w h phase kind: first <clocks from the first strip's request to its unit's done>, period
<clocks a unit in the steady state: (last done - first done) / (N - 1)>, formula <...>".
Run it under the card's memory model: TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=16 PK10=1 (bin/whatif_frame.sh's).
Env: MR_N (default 8), MR_CASES ("w,h;w,h;..." default the square sizes and two oblong ones), MR_SEED.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

from axi_mem import AxiMem
import intra_model as im
from test_mc_filt import model_pred
from test_mc_lane import LaneCollector, drive_strip, PK10

PHASES = (("frac", 1, 1), ("whole", 0, 0), ("x whole", 0, 1), ("y whole", 1, 0))


def load_big_picture(rng, mem, W, H):
    """A 10-bit plane W x H in memory (packed 51 samples a beat with PK10=1, else 16-bit samples)."""
    pic = [[rng.randint(0, 1023) for _ in range(W)] for _ in range(H)]
    base = 1 << 20
    stride = -(-W // 51) * 64 if PK10 else W * 2
    mem.mem.clear()
    for y in range(H):
        if PK10:
            row = bytearray()
            for i in range(0, W, 51):
                row += sum(v << (10 * k) for k, v in enumerate(pic[y][i:i + 51])).to_bytes(64, "little")
        else:
            row = bytearray()
            for v in pic[y]:
                row += v.to_bytes(2, "little")
        mem.load(base + y * stride, bytes(row))
    return pic, base, stride


def unit(rng, pic, W, H, w, h, fracx, fracy, compound, k):
    bd = 10
    r1 = 7 if compound else 11
    post = 14 - 3 - r1
    px, py, pl, par = (k * 64) % 960, (k // 15) * 64, 0, k & 1
    strips, preds = [], []
    for l in range(2 if compound else 1):
        x0, y0 = rng.randint(8, W - w - 8), rng.randint(8, H - h - 8)
        fx = ((rng.randint(1, 15) if fracx else 0) << 6) | 32
        fy = ((rng.randint(1, 15) if fracy else 0) << 6) | 32
        ix, iy = rng.randint(0, 2), rng.randint(0, 2)
        s = dict(lst=l, w=w, h=h, xs=1024, ys=1024, warp=None, interp_x=ix, interp_y=iy, pl=pl, px=px, py=py, par=par,
                 mode=(1 if compound and l == 0 else 2 if compound else 0), wt0=0, wt1=0, x0=x0, y0=y0, rw=w, rh=h, fx=fx, fy=fy)
        preds.append(model_pred(pic, W, H, x0, y0, fx, fy, 1024, 1024, w, h, ix, iy, bd, compound))
        strips.append(s)
    clip1 = lambda v: 0 if v < 0 else 1023 if v > 1023 else v  # noqa: E731
    if compound:
        val = lambda i, j: clip1(im.round2(preds[0][i][j] + preds[1][i][j], 1 + post))  # noqa: E731
    else:
        val = lambda i, j: clip1(preds[0][i][j])  # noqa: E731
    exp = {(pl, px + j, py + i): val(i, j) for i in range(h) for j in range(w)}
    for l, s in enumerate(strips):
        s["label"] = f"{'compound' if compound else 'single'} {w}x{h} phase ({s['fx'] >> 6},{s['fy'] >> 6}) list {l} from ({s['x0']},{s['y0']})"
        s["exp"] = exp if l == len(strips) - 1 else {}
    return strips


@cocotb.test()
async def mc_lane_rate(dut):
    n = int(os.environ.get("MR_N", "8"))
    rng = random.Random(int(os.environ.get("MR_SEED", "1")))
    cases = os.environ.get("MR_CASES", "4,4;8,8;16,16;32,32;64,64;64,16;16,64;8,32;32,8")
    cases = [tuple(int(v) for v in c.split(",")) for c in cases.split(";")]
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    mem = AxiMem(dut, dut.clk, seed=1, stall=float(os.environ.get("TS_AXI_STALL", "0")))
    cocotb.start_soon(mem.run_read())
    dut.rst.value = 1
    dut.req_valid.value = 0; dut.v_hold.value = 0; dut.bit_depth.value = 10
    for name in ("q_wa", "q_wb", "q_wg", "q_wd", "q_wsx", "q_wsy"):
        getattr(dut, name).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    col = LaneCollector(dut)
    cocotb.start_soon(col.run())
    W, H = 400, 200
    pic, base, stride = load_big_picture(rng, mem, W, H)
    cyc = [0]
    done_at = []

    async def watch():
        while True:
            await RisingEdge(dut.clk)
            cyc[0] += 1
            await ReadOnly()
            if int(dut.done.value):
                done_at.append(cyc[0])
    cocotb.start_soon(watch())
    issued = 0
    samples = 0
    for (w, h) in cases:
        for pname, fracx, fracy in PHASES:
            for compound in (0, 1):
                nl = 2 if compound else 1
                t_req = None
                first_done_idx = issued + nl - 1
                for k in range(n):
                    for s in unit(rng, pic, W, H, w, h, fracx, fracy, compound, k):
                        drive_strip(dut, s, 2 if PK10 else 1, base, stride, W, H)
                        dut.req_valid.value = 1
                        if t_req is None:
                            t_req = cyc[0]
                        col.pending.append(s)
                        waited = 0
                        while True:
                            await ReadOnly()
                            acc = int(dut.req_acc.value)
                            await RisingEdge(dut.clk)
                            await Timer(1, "ns")
                            if acc:
                                break
                            waited += 1
                            assert waited < 100000, f"strip never accepted: {s['label']}"
                        dut.req_valid.value = 0
                        issued += 1
                        samples += len(s["exp"])
                        assert not col.failures, col.failures[0]
                waited = 0
                while col.dones < issued:
                    await RisingEdge(dut.clk)
                    waited += 1
                    assert not col.failures, col.failures[0]
                    assert waited < 400000, f"{issued - col.dones} strips never finished"
                await Timer(1, "ns")
                first = done_at[first_done_idx] - t_req
                period = (done_at[issued - 1] - done_at[first_done_idx]) / (n - 1)
                dut._log.info(f"RATE {w} {h} {pname} {'compound' if compound else 'single'}: first {first}, period {period:.1f}")
                for _ in range(40):                                  # the lane empties between cases
                    await RisingEdge(dut.clk)
                await Timer(1, "ns")
    assert not col.failures, col.failures[0]
    assert not mem.errors, f"AXI errors {mem.errors[:3]}"
    assert int(dut.err.value) == 0, "err set"
    dut._log.info(f"OK: {issued} strips, {samples} samples compared with the model")
