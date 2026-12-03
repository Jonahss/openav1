"""Fuzz the unrolled 1D inverse transform engine (rtl/itx_unr.sv) against the spec model.

Every program (DCT4 .. DCT64, ADST8, ADST16) as a pass of the 2D block uses it: prog and r set, two idle clocks, then a
new vector EVERY clock (elements 0 .. 31; those at or above the transform's size hold anything unless the size is 64,
whose elements above 31 are zero), each result read depth + 1 clocks after its vector. Env: ITX_FUZZ_ITERS vectors a
pass (default 60), ITX_FUZZ_PASSES passes a program (default 6), ITX_FUZZ_SEED.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

import itx_model as m

TW = int(os.environ.get("ITX_TW", "20"))
MASK = (1 << TW) - 1
PROGRAMS = [(0, 2, 0, 2), (1, 3, 0, 4), (2, 4, 0, 6), (3, 5, 0, 8), (4, 6, 0, 10), (5, 3, 1, 5), (6, 4, 1, 7)]   # (pid, n, cls, depth)


def pack(vec):
    v = 0
    for i, x in enumerate(vec):
        v |= (x & MASK) << (i * TW)
    return v


def unpack(v, count):
    out = []
    for i in range(count):
        x = (v >> (i * TW)) & MASK
        if x >> (TW - 1):
            x -= 1 << TW
        out.append(x)
    return out


@cocotb.test()
async def fuzz_vs_model(dut):
    iters = int(os.environ.get("ITX_FUZZ_ITERS", "60"))
    passes = int(os.environ.get("ITX_FUZZ_PASSES", "6"))
    rng = random.Random(int(os.environ.get("ITX_FUZZ_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.in_vec.value = 0
    dut.prog.value = 0
    dut.r.value = 16
    await ClockCycles(dut.clk, 3)

    checked = 0
    order = [p for p in PROGRAMS for _ in range(passes)]
    rng.shuffle(order)
    for pid, n, cls, depth in order:
        N = 1 << n
        r = rng.choice([16, 16, 18, 20])
        vecs = []
        while len(vecs) < iters:
            amp = rng.choice([50, 500, 3000, 20000])
            vec = [rng.randint(-amp, amp) for _ in range(32)]
            if rng.random() < 0.3:                        # sparse, like real coefficient rows
                vec = [x if rng.random() < 0.15 else 0 for x in vec]
            try:
                T = (vec + [0] * 32)[:N]
                (m.inv_dct if cls == 0 else m.inv_adst)(T, n, r)
            except m.Nonconformant:
                continue
            if any(not m.fits(x, TW) for x in T):
                continue
            vecs.append((vec, T))
        await Timer(1, "ns")
        dut.prog.value = pid
        dut.r.value = r
        dut.in_vec.value = 0
        await ClockCycles(dut.clk, 2)                     # prog / r two clocks ahead of the first vector
        got = []
        for t in range(iters + depth + 1):
            await Timer(1, "ns")
            dut.in_vec.value = pack(vecs[t][0]) if t < iters else 0
            await RisingEdge(dut.clk)                     # vector t is taken by the input register here
            await ReadOnly()                              # the result of vector t - depth - 1 ... is on out_vec after this edge
            if t >= depth:
                got.append(unpack(int(dut.out_vec.value), 64))
        for k, (vec, T) in enumerate(vecs):
            assert got[k][:N] == T and not any(got[k][N:]), (f"pid {pid} (n={n} cls={cls} r={r}) vector {k}\n in={vec}\n exp={T}\n got={got[k]}")
            checked += 1
    dut._log.info(f"OK: {checked} vectors in {len(order)} back-to-back passes across {len(PROGRAMS)} programs match the spec model")
