"""Fuzz the CfL RTL against intra_model.cfl_subsample_luma + predict_cfl. Env: CFL_ITERS, CFL_SEED, CFL_LANES (the
build's EL, 4 or 8: tb/runner.py passes it as the parameter).

The bench hands the luma over as recon_top does: aligned runs of 16 samples of a picture row, the region at a multiple
of its width inside the run, the two luma rows of a chroma row one after the other, rows below the available luma
read again from the last available pair; a clock between runs now and then. start comes two clocks after the last
run (recon_top waits for its two read stages to empty). Every block is held to its clocks, the R_CFL_W rule of
tools/recon_whatif.py with the rules of tools/recon_candidates/ip/built_cfl<EL>.json, and every group to its place
in the run of 16 samples.
"""
import json
import os
import random
import sys
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

import intra_model as im

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import recon_whatif as rw

EL = int(os.environ.get("CFL_LANES", "4"))
RULES = json.load(open(ROOT / "tools" / "recon_candidates" / "ip" / f"built_cfl{EL}.json"))["rules"]


@cocotb.test()
async def fuzz_vs_model(dut):
    iters = int(os.environ.get("CFL_ITERS", "150"))
    rng = random.Random(int(os.environ.get("CFL_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1; dut.start.value = 0; dut.luma_we.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    done_n = 0; clocks = 0; fmts = {}
    for it in range(iters):
        bd = rng.choice([8, 10])
        mx = (1 << bd) - 1
        sx, sy = rng.choice([(1, 1), (1, 1), (1, 0), (0, 0)])
        log2w = rng.randint(2, 5); log2h = rng.randint(2, 5)       # chroma blocks up to 32x32 (a 64x64 luma block at 4:2:0)
        if abs(log2w - log2h) > 2: continue
        w, h = 1 << log2w, 1 << log2h
        lw, lh = w << sx, h << sy
        # luma region, possibly cut by the frame edge (availability in luma samples, multiple of the subsampling step)
        aw = rng.choice([lw, lw, lw, max(1 << sx, lw - (1 << sx) * rng.randint(1, max(1, (lw >> sx) - 1)))])
        ah = rng.choice([lh, lh, lh, max(1 << sy, lh - (1 << sy) * rng.randint(1, max(1, (lh >> sy) - 1)))])
        luma = [[rng.randint(0, mx) for _ in range(64)] for _ in range(64)]
        dc_val = rng.randint(0, mx)
        dc = [[dc_val] * w for _ in range(h)]
        alpha = rng.choice([rng.randint(-16, 16), 16, -16, 1, -1])
        L = im.cfl_subsample_luma(luma, 0, 0, w, h, sx, sy, aw, ah)
        exp = im.predict_cfl(dc, L, alpha, log2w, log2h, bd)
        loff = rng.randrange(0, 4, lw // 4) if lw < 16 else 0      # the region's x in its run, / 4
        roff = rng.randrange(0, 4, w // 4) if w < 16 else 0        # the chroma block's x in its run, / 4
        dut.log2w.value = log2w; dut.log2h.value = log2h; dut.sub_x.value = sx; dut.sub_y.value = sy
        dut.luma_avail_w.value = aw; dut.luma_off.value = loff
        # the load: for each chroma row, each run of the region, the luma row (pair); samples outside the region and
        # right of / below the available luma are whatever the picture holds there (random here)
        nrun = max(1, lw // 16)
        for i in range(h):
            for k in range(nrun):
                for dy in range(1 + sy):
                    ly = min(i << sy, ah - (1 << sy)) + dy
                    run = [rng.randint(0, mx) for _ in range(16)]
                    for c in range(16):
                        x = 16 * k + c - 4 * loff
                        if 0 <= x < min(lw, aw): run[c] = luma[ly][x]
                    dut.luma_we.value = 1; dut.luma_row.value = i; dut.luma_run.value = k; dut.luma_second.value = dy
                    dut.luma_data16.value = sum(v << (12 * c) for c, v in enumerate(run))
                    await RisingEdge(dut.clk); await Timer(1, "ns")     # (every input changes clear of the clock edge)
                    if rng.random() < 0.1 and not (i == h - 1 and k == nrun - 1 and dy == sy):   # (not after the last: the clocks)
                        dut.luma_we.value = 0
                        await RisingEdge(dut.clk); await Timer(1, "ns")
        dut.luma_we.value = 0
        await RisingEdge(dut.clk); await Timer(1, "ns")
        dut.alpha.value = alpha & 63; dut.bit_depth.value = bd; dut.dc.value = dc_val; dut.run_off.value = roff
        dut.start.value = 1
        await RisingEdge(dut.clk); await Timer(1, "ns"); dut.start.value = 0
        got = [[None] * w for _ in range(h)]
        n = 0; cyc = 0
        while True:
            await RisingEdge(dut.clk); cyc += 1
            await ReadOnly()
            if int(dut.out_valid.value):
                x, y = int(dut.out_x.value), int(dut.out_y.value)
                v16 = int(dut.out_pix16.value); be = int(dut.out_be16.value)
                lo = (4 * roff + x) & 15
                cnt = bin(be).count("1")
                assert be == ((1 << cnt) - 1) << lo and cnt == min(EL, w), f"group at ({x},{y}): be {be:04x}, run offset {lo}, w {w}"
                for l in range(cnt):
                    assert got[y][x + l] is None, f"pixel ({x + l},{y}) written twice"
                    got[y][x + l] = (v16 >> ((lo + l) * 12)) & 0xFFF
                n += cnt
                assert int(dut.done.value) == (n == w * h), "done is raised with the last group and only then"
            if int(dut.done.value): break
            await Timer(1, "ns")
            assert cyc < 5000
        await Timer(1, "ns")
        assert n == w * h
        if got != exp:
            bad = [(i, j, got[i][j], exp[i][j]) for i in range(h) for j in range(w) if got[i][j] != exp[i][j]]
            raise AssertionError(f"case {it} {w}x{h} ss({sx},{sy}) bd{bd} alpha {alpha} avail({aw},{ah}) dc {dc_val} loff {loff} roff {roff}: {len(bad)} bad, first {bad[:6]}")
        # R_CFL_W counts the clock recon_top's start is seen in and the clock done is seen in; the loop above counts
        # from the start register to the done pulse: two fewer
        rule = int(rw.cfl_clocks(w, h, sx, sy, RULES)["R_CFL_W"])
        assert cyc == rule - 2, f"case {it} {w}x{h} ss({sx},{sy}): {cyc} clocks from start to done, the rule says {rule} - 2"
        done_n += 1; clocks += rule; fmts[(sx, sy)] = fmts.get((sx, sy), 0) + 1
    dut._log.info(f"OK: {done_n} CfL blocks match the model, each in the clocks of the rule (EL {EL}, R_CFL_W {clocks} in all); subsampling: {fmts}")
