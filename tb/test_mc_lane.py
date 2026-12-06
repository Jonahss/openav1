"""Fuzz a prediction lane (rtl/mc_lane.sv: a reference fetch and a filter of their own, the strip FIFO, the run queue,
the run records and the writer) against tb/recon_model.py: the reference picture lies in the AXI memory model
(tb/axi_mem.py), strips are handed over back to back the way recon_top's block FSM does (a fetch request with the run
that filters it), and the lane's two write streams are compared sample for sample with block_inter_prediction /
block_warp and the compound blend at the strip's place in its plane.

What only this bench reaches without a whole decoder (K60-153): the filter's chasing runs behind the real fetch
writer (four words a cycle, or eight with HW8=1), on both patch buffers, with requests accepted while earlier rows
are in the ring; warp runs and scaled runs (single-word reads of the patch the writer filled) through the same
store; 8-bit pictures (one byte a sample in memory) and 10 / 12-bit ones (16-bit samples).

Strips: unscaled 2 .. 64 wide and high at positions across every picture edge, single or compound (list 0 parked,
list 1 blended AVERAGE / DISTANCE); warp 8 x 8 (share ML_WARP, default 0.2); scaled (share ML_SCALED, default 0.2;
<= 32 x 32 when a step is above 1024, the fetch sized as recon_top sizes it).
Env: ML_GROUPS (default 60 pictures, 2 .. 10 units each), ML_SEED; TS_AXI_LAT / TS_AXI_OUT (tb/axi_mem.py) for a
memory that answers late with several reads in flight; ML_TRACE=1: a digest of the output ports clock by clock.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

from axi_mem import AxiMem
import intra_model as im
import av1_tables as T
from port_trace import PortTrace
from test_mc_filt import model_pred, model_warp, warp_position, random_warp_params, unscaled_phases

SIZES = [2, 4, 8, 16, 32, 64]
OUT_PORTS = ["req_acc", "start", "start_par", "done", "done_par", "pend", "v_active", "err", "mc_pf", "rf_pf",
             "w_we", "w_plane", "w_x", "w_y", "w_data", "w_be", "wb_we", "wb_x", "wb_data",
             "m_axi_araddr", "m_axi_arlen", "m_axi_arvalid", "m_axi_rready"]


PK10 = os.environ.get("PK10", "0") == "1"       # the build reads packed 10-bit pictures (mc_lane / ref_fetch PK10): every 10-bit plane is one


def load_picture(rng, mem, bd):
    """A random plane in memory, one byte a sample at 8 bits and 16-bit little-endian samples above (PK10=1: a 10-bit
    plane packed, 51 samples a 64-byte beat, docs/packed-ref.md)."""
    bps = 1 if bd == 8 else 2
    W, H = rng.randint(8, 90), rng.randint(8, 90)
    stride = ((W * bps + 7) // 8) * 8 + rng.choice([0, 8, 64])
    base = rng.randrange(0, 1 << 20, 8) + rng.choice([0, 1 << 32])
    if PK10 and bd == 10:
        stride = -(-W // 51) * 64 + rng.choice([0, 64]); base &= ~63
    pic = [[rng.randint(0, (1 << bd) - 1) for _ in range(W)] for _ in range(H)]
    mem.mem.clear()
    for y in range(H):
        if PK10 and bd == 10:
            row = bytearray()
            for i in range(0, W, 51):
                row += sum(v << (10 * k) for k, v in enumerate(pic[y][i:i + 51])).to_bytes(64, "little")
            mem.load(base + y * stride, bytes(row))
            continue
        row = bytearray()
        for v in pic[y]:
            row += v.to_bytes(bps, "little")
        mem.load(base + y * stride, bytes(row))
    return pic, W, H, base, stride


def make_unit(rng, pic, W, H, bd, warp_share, scaled_share):
    """One prediction unit: its strips (one, or two for a compound unit: the request and run of each list) and the
    samples the lane must write, {(plane, x, y): value}."""
    mx = (1 << bd) - 1
    w, h = rng.choice(SIZES), rng.choice(SIZES)
    use_warp = rng.random() < warp_share
    xs = ys = 1024
    if use_warp:
        w, h = 8, 8
    elif rng.random() < scaled_share:
        pick = lambda: rng.choice([1024, rng.randint(64, 2048), rng.randint(512, 2048), 2048, 64])  # noqa: E731
        xs, ys = pick(), pick()
        if xs == 1024 and ys == 1024:
            ys = 1536
        if xs > 1024 or ys > 1024:
            w, h = min(w, 32), min(h, 32)
    kind = rng.choice(["single", "single", "avg", "dist"])
    compound = kind != "single"
    r0 = 3 + (2 if bd == 12 else 0)
    r1 = 7 if compound else (11 - (2 if bd == 12 else 0))
    post = 14 - r0 - r1
    pl = rng.randint(0, 2)
    px = rng.randrange(0, 960, 2 if w == 2 else 4)
    py = rng.randrange(0, 448)
    par = rng.randint(0, 1)
    wt0 = wt1 = 0
    if kind == "dist":
        row = rng.choice(T.Quant_Dist_Lookup)
        wt0, wt1 = (row[0], row[1]) if rng.random() < 0.5 else (row[1], row[0])
    strips, preds = [], []
    for k in range(2 if compound else 1):
        lst = k if compound else rng.randint(0, 1)
        x0 = rng.randint(-12, W + 4) if rng.random() < 0.5 else rng.randint(0, max(0, W - w))
        y0 = rng.randint(-12, H + 4) if rng.random() < 0.5 else rng.randint(0, max(0, H - h))
        interp_x, interp_y = rng.randint(0, 3), rng.randint(0, 3)
        s = dict(lst=lst, w=w, h=h, xs=xs, ys=ys, warp=None, interp_x=interp_x, interp_y=interp_y, pl=pl, px=px, py=py, par=par,
                 mode=(1 if compound and k == 0 else 2 if kind == "avg" else 3 if kind == "dist" else 0), wt0=wt0, wt1=wt1)
        if use_warp:
            params, shear = random_warp_params(rng)
            wx, wy = rng.randint(0, 64), rng.randint(0, 64)
            ix4, iy4, sx4, sy4 = warp_position(params, wx, wy)
            if not (-40 <= ix4 - W <= 40 and -40 <= iy4 - H <= 40):
                params[0] -= (ix4 - W // 2) << 16
                params[1] -= (iy4 - H // 2) << 16
                ix4, iy4, sx4, sy4 = warp_position(params, wx, wy)
            s.update(x0=ix4 - 4, y0=iy4 - 4, rw=8, rh=8, fx=0, fy=0, warp=(shear, sx4, sy4))
            preds.append(model_warp(pic, W, H, params, wx, wy, bd, compound))
        else:
            if xs == 1024 and ys == 1024:
                fx, fy = unscaled_phases(rng)
                rw, rh = w, h
            else:
                fx, fy = rng.randint(0, 1023), rng.randint(0, 1023)
                # recon_top (B_MC_STRIP2): the patch covers (((w - 1) xStep + 1023) >> 10) + 8 columns = ref_fetch's w + 7
                rw, rh = (((w - 1) * xs + 1023) >> 10) + 1, (((h - 1) * ys + 1023) >> 10) + 1
            s.update(x0=x0, y0=y0, rw=rw, rh=rh, fx=fx, fy=fy)
            preds.append(model_pred(pic, W, H, x0, y0, fx, fy, xs, ys, w, h, interp_x, interp_y, bd, compound))
        strips.append(s)
    clip1 = lambda v: 0 if v < 0 else mx if v > mx else v  # noqa: E731
    if kind == "single":
        val = lambda i, j: clip1(preds[0][i][j])  # noqa: E731
    elif kind == "avg":
        val = lambda i, j: clip1(im.round2(preds[0][i][j] + preds[1][i][j], 1 + post))  # noqa: E731
    else:
        val = lambda i, j: clip1(im.round2(wt0 * preds[0][i][j] + wt1 * preds[1][i][j], 4 + post))  # noqa: E731
    exp = {(pl, px + j, py + i): val(i, j) for i in range(h) for j in range(w)}
    label = f"{kind} {w}x{h} bd {bd} step ({xs},{ys}) warp {use_warp} plane {pl} at ({px},{py})"
    for k, s in enumerate(strips):
        s["label"] = f"{label} list {s['lst']} from ({s['x0']},{s['y0']})"
        s["exp"] = exp if k == len(strips) - 1 else {}          # a parked list-0 run writes nothing
    return strips, kind, (xs, ys) != (1024, 1024), use_warp


TRIM_STRIPS = [0, 0, 0, 0]


def drive_strip(dut, s, fmt16, base, stride, W, H):
    dut.req_pk10.value = int(fmt16 == 2)                     # 2: a packed 10-bit plane (load_picture)
    dut.req_lst.value = s["lst"]; dut.req_fmt16.value = int(bool(fmt16)); dut.req_base.value = base; dut.req_stride.value = stride
    dut.req_lastx.value = W - 1; dut.req_lasty.value = H - 1
    dut.req_x0.value = s["x0"]; dut.req_y0.value = s["y0"]; dut.req_w.value = s["rw"]; dut.req_h.value = s["rh"]
    unscaled = s["xs"] == 1024 and s["ys"] == 1024
    # as recon_top sets them (B_MC_STRIP): a whole-sample vector part of an unscaled strip has no margin in that direction
    trim = 0
    if unscaled and s["warp"] is None and not os.environ.get("MC_NOTRIM"):
        trim = int((s["fx"] >> 6) == 0) | (int((s["fy"] >> 6) == 0) << 1)
    TRIM_STRIPS[trim] += 1
    dut.q_trim.value = trim
    dut.req_r_lo.value = 3 if trim & 2 else 0; dut.req_r_hi.value = s["rh"] + 3 if trim & 2 else 0
    dut.q_chase.value = int(s["warp"] is not None or unscaled)       # as recon_top sets it
    dut.q_warp.value = int(s["warp"] is not None)
    dut.q_sw.value = s["w"]; dut.q_sh.value = s["h"]; dut.q_i0.value = s["interp_y"]; dut.q_i1.value = s["interp_x"]
    dut.q_xf0.value = s["fx"]; dut.q_yf0.value = s["fy"]; dut.q_xs.value = s["xs"]; dut.q_ys.value = s["ys"]
    if s["warp"] is not None:
        shear, sx4, sy4 = s["warp"]
        dut.q_wa.value = shear[0] & 0xFFFF; dut.q_wb.value = shear[1] & 0xFFFF
        dut.q_wg.value = shear[2] & 0xFFFF; dut.q_wd.value = shear[3] & 0xFFFF
        dut.q_wsx.value = sx4; dut.q_wsy.value = sy4
    dut.q_mode.value = s["mode"]; dut.q_wt0.value = s["wt0"]; dut.q_wt1.value = s["wt1"]
    dut.q_px.value = s["px"]; dut.q_py.value = s["py"]; dut.q_pl.value = s["pl"]; dut.q_par.value = s["par"]


class LaneCollector:
    """The lane's write streams, strip by strip: the words written up to a done pulse are the oldest pending strip's."""

    def __init__(self, dut):
        self.dut = dut
        self.pending = []
        self.words = {}
        self.dones = 0
        self.two_word_cycles = 0
        self.failures = []

    async def run(self):
        dut = self.dut
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.w_we.value):
                pl, x, y = int(dut.w_plane.value), int(dut.w_x.value), int(dut.w_y.value)
                d, be = int(dut.w_data.value), int(dut.w_be.value)
                for l in range(4):
                    if (be >> l) & 1:
                        self.put((pl, x + l, y), (d >> (12 * l)) & 0xFFF)
                if int(dut.wb_we.value):
                    self.two_word_cycles += 1
                    xb, db = int(dut.wb_x.value), int(dut.wb_data.value)
                    for l in range(4):
                        self.put((pl, xb + l, y), (db >> (12 * l)) & 0xFFF)
            elif int(dut.wb_we.value):
                self.failures.append("wb_we without w_we")
            if int(dut.done.value):
                self.dones += 1
                if not self.pending:
                    self.failures.append("done without a pending strip")
                    continue
                s = self.pending.pop(0)
                got, self.words = self.words, {}
                if int(dut.done_par.value) != s["par"]:
                    self.failures.append(f"{s['label']}: done_par {int(dut.done_par.value)}, the strip's parity is {s['par']}")
                if got.keys() != s["exp"].keys():
                    miss = sorted(s["exp"].keys() - got.keys())[:4]; extra = sorted(got.keys() - s["exp"].keys())[:4]
                    self.failures.append(f"{s['label']}: {len(got)} samples written, expected {len(s['exp'])}; missing {miss} extra {extra}")
                    continue
                for k in sorted(got):
                    if got[k] != s["exp"][k]:
                        self.failures.append(f"{s['label']}: (plane, x, y) {k} rtl {got[k]} model {s['exp'][k]}")
                        break

    def put(self, key, v):
        if key in self.words:
            self.failures.append(f"{key} written twice within a strip")
        self.words[key] = v


@cocotb.test()
async def mc_lane_vs_model(dut):
    groups = int(os.environ.get("ML_GROUPS", "60"))
    seed = int(os.environ.get("ML_SEED", "1"))
    rng = random.Random(seed)
    warp_share = float(os.environ.get("ML_WARP", "0.2"))
    scaled_share = float(os.environ.get("ML_SCALED", "0.2"))
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    mem = AxiMem(dut, dut.clk, seed=seed, stall=0.3)
    cocotb.start_soon(mem.run_read())
    dut.rst.value = 1
    dut.req_valid.value = 0; dut.v_hold.value = 0; dut.bit_depth.value = 8
    for name in ("q_wa", "q_wb", "q_wg", "q_wd", "q_wsx", "q_wsy"):
        getattr(dut, name).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    col = LaneCollector(dut)
    cocotb.start_soon(col.run())
    tr = PortTrace(dut, OUT_PORTS) if os.environ.get("ML_TRACE") else None
    stats = {"groups": 0, "strips": 0, "single": 0, "avg": 0, "dist": 0, "scaled": 0, "warp": 0, "samples": 0, "bd8": 0, "bd10": 0, "bd12": 0}
    issued = 0
    for g in range(groups):
        bd = rng.choice([8, 10, 12])
        dut.bit_depth.value = bd
        pic, W, H, base, stride = load_picture(rng, mem, bd)
        for _ in range(rng.randint(2, 10)):
            strips, kind, scaled, warp = make_unit(rng, pic, W, H, bd, warp_share, scaled_share)
            for s in strips:
                for _ in range(rng.choice([0, 0, 0, 1, 3, rng.randint(4, 300)])):      # the block FSM is not always ready with the next strip
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                drive_strip(dut, s, 2 if (PK10 and bd == 10) else bd != 8, base, stride, W, H)
                dut.req_valid.value = 1
                col.pending.append(s)
                waited = 0
                while True:
                    await ReadOnly()
                    acc = int(dut.req_acc.value)               # combinational: the strip is taken at the next edge
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                    if acc:
                        break
                    waited += 1
                    assert waited < 100000, f"strip never accepted: {s['label']}"
                dut.req_valid.value = 0
                issued += 1
                stats["samples"] += len(s["exp"])
                assert not col.failures, col.failures[0]
            stats[kind] += 1; stats["scaled"] += scaled; stats["warp"] += warp
        # the picture in memory changes with the next group: wait for this one's strips
        waited = 0
        while col.dones < issued:
            await RisingEdge(dut.clk)
            waited += 1
            assert not col.failures, col.failures[0]
            assert waited < 400000, f"group {g}: {issued - col.dones} strips never finished"
        await Timer(1, "ns")
        assert not mem.errors, f"group {g}: AXI errors {mem.errors[:3]}"
        assert int(dut.err.value) == 0, f"group {g}: err set"
        stats["groups"] += 1; stats[f"bd{bd}"] += 1
    assert not col.failures, col.failures[0]
    stats["strips"] = issued
    assert col.two_word_cycles > 0, "the second write stream was never used"
    assert os.environ.get("MC_NOTRIM") or all(TRIM_STRIPS), f"a kind of trim never ran: {TRIM_STRIPS}"
    dut._log.info(f"OK: {stats}, strips by trim (none, x, y, both) {TRIM_STRIPS}, {col.two_word_cycles} clocks with two words{'; ' + tr.line() if tr else ''}")
