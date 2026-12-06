"""mv_mem (rtl/mv_mem.sv) against a clock-by-clock model of what it did before its "written" bitmap moved to
memories with registered reads (K60-184): busy, rd_written and rd_ent are compared in every clock.
The model is the module's contract written out: a block's area fill stores one entry and sets one bit a clock, a
clear zeroes one row word a clock and the fill stands still meanwhile, a lookup sees the bitmap and the entry store
as they were before the clock's own write and answers two clocks later.
The stimulus keeps to a few rows so that the cases a registered read gets wrong are frequent, and the bench counts
them and fails if one did not occur: a lookup of a bit in the clock it is written and in the clock after, a fill into
a row cleared in the clock before, a clear that starts while a fill runs, a block taken in the clock after
another ended on the same row (its first bit two clocks after that one's last), a reset in the middle of a fill and of a clear.
Env: MVM_ITERS (default 60000 clocks), MVM_SEED. Build: MVM_ML2R / MVM_ML2C (tb/runner.py; default 6 / 5)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

ML2R = int(os.environ.get("MVM_ML2R", "6"))
ML2C = int(os.environ.get("MVM_ML2C", "5"))
WC = 1 << ML2C
MIW = 13


class Model:
    def __init__(self, ew):
        self.ew = ew
        self.bitmap = [0] * 64
        self.mem = {}
        self.c_busy = self.w_busy = 0
        self.c_row = self.c_n = 0
        self.b_r = self.b_c = self.b_w = self.b_h = self.b_d = self.wi = self.wj = 0
        self.rw1 = self.rw = 0
        self.rd1 = self.rd2 = 0
        self.ev = {}

    def idx(self, row, col):
        return ((row & ((1 << ML2R) - 1)) << ML2C) | (col & (WC - 1))

    def count(self, k):
        self.ev[k] = self.ev.get(k, 0) + 1

    def clock(self, i):
        """i: this clock's inputs. Returns nothing; the outputs of the next clock are busy / rw / rd2."""
        rw1 = (self.bitmap[i["rd_row"] & 63] >> (i["rd_col"] & (WC - 1))) & 1
        rd1 = self.mem.get(self.idx(i["rd_row"], i["rd_col"]), 0)
        w_rr = (self.b_r + self.wi) & ((1 << MIW) - 1)
        w_cc = (self.b_c + self.wj) & ((1 << MIW) - 1)
        # the writes of this clock
        bm_w = None
        if not i["rst"] and (self.c_busy or self.w_busy):
            if self.c_busy:
                bm_w = (self.c_row & 63, 0)
            else:
                bm_w = (w_rr & 63, self.bitmap[w_rr & 63] | (1 << (w_cc & (WC - 1))))
        mem_w = (self.idx(w_rr, w_cc), self.b_d) if (self.w_busy and not self.c_busy and not i["rst"]) else None
        fill = self.w_busy and not self.c_busy and not i["rst"]
        # the cases counted
        if fill and (i["rd_row"] & 63) == (w_rr & 63) and (i["rd_col"] & (WC - 1)) == (w_cc & (WC - 1)):
            self.count("lookup of the bit written in the same clock")
        if getattr(self, "last_fill", None) == (i["rd_row"] & 63, i["rd_col"] & (WC - 1)):
            self.count("lookup of the bit written the clock before")
        if fill and getattr(self, "last_clear", None) == (w_rr & 63):
            self.count("fill into the row cleared the clock before")
        if fill and getattr(self, "last_fill_row2", None) == (w_rr & 63) and self.wi == 0 and self.wj == 0:
            self.count("a block's first bit in the row the block before ended on two clocks earlier (back to back)")
        if self.w_busy and not self.c_busy and i["clr"] and not i["rst"]:
            self.count("clear starts while a fill runs")
        if self.w_busy and self.c_busy and not i["rst"] and self.c_n == 1 and (self.c_row & 63) == (w_rr & 63):
            self.count("clear ends on the row the waiting fill resumes on")
        if i["rst"] and self.w_busy:
            self.count("reset in a fill")
        if i["rst"] and self.c_busy:
            self.count("reset in a clear")
        self.last_fill = (w_rr & 63, w_cc & (WC - 1)) if fill else None
        self.last_fill_row2 = getattr(self, "last_fill_row", None)   # a block ends, the next is taken, its first bit: two clocks
        self.last_fill_row = (w_rr & 63) if fill else None
        self.last_clear = (self.c_row & 63) if (self.c_busy and not i["rst"]) else None
        # the clear engine
        c_busy, c_row, c_n = self.c_busy, self.c_row, self.c_n
        if i["rst"]:
            c_busy = 0
        elif not self.c_busy:
            if i["clr"]:
                c_busy = 1; c_row = i["clr_row"]; c_n = i["clr_n"]
        else:
            c_row = (self.c_row + 1) & ((1 << MIW) - 1)
            if self.c_n == 1:
                c_busy = 0
            c_n = (self.c_n - 1) & 63
        # the area fill
        w_busy, wi, wj = self.w_busy, self.wi, self.wj
        if i["rst"]:
            w_busy = 0
        elif not self.w_busy:
            if i["we"]:
                w_busy = 1; self.b_r = i["w_r"]; self.b_c = i["w_c"]; self.b_w = i["w_bw4"]; self.b_h = i["w_bh4"]
                self.b_d = i["w_data"]; wi = 0; wj = 0
                self.count("blocks")
        elif not self.c_busy:
            if ((self.wj + 1) & 63) < self.b_w:
                wj = (self.wj + 1) & 63
            else:
                wj = 0
                if ((self.wi + 1) & 63) < self.b_h:
                    wi = (self.wi + 1) & 63
                else:
                    w_busy = 0
        if bm_w:
            self.bitmap[bm_w[0]] = bm_w[1]
        if mem_w:
            self.mem[mem_w[0]] = mem_w[1]
        self.c_busy, self.c_row, self.c_n, self.w_busy, self.wi, self.wj = c_busy, c_row, c_n, w_busy, wi, wj
        self.rw, self.rw1 = self.rw1, rw1
        self.rd2, self.rd1 = self.rd1, rd1


@cocotb.test()
async def mv_mem_vs_model(dut):
    iters = int(os.environ.get("MVM_ITERS", "60000"))
    seed = int(os.environ.get("MVM_SEED", "1"))
    rng = random.Random(seed)
    ew = len(dut.w_data)
    m = Model(ew)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    names = ["rst", "we", "w_r", "w_c", "w_bw4", "w_bh4", "w_data", "clr", "clr_row", "clr_n", "rd_row", "rd_col"]
    i = {k: 0 for k in names}
    i["rst"] = 1
    base = 0
    last = (0, 0)
    seen = 0
    for n in range(iters):
        # this clock's inputs
        if n >= 3:
            i["rst"] = 1 if rng.random() < 0.002 else 0
        if n % 4000 == 0:
            base = rng.randrange(0, 1 << ML2R)          # the few rows in use move now and then (also across the 64-row wrap)
        mode = (n // 1000) % 3                           # 0: the module's users' way (no block while busy); 1, 2: anything
        want = rng.random() < (0.5 if mode != 2 else 0.9)
        busy_now = m.c_busy or m.w_busy
        i["we"] = 1 if (want and (mode != 0 or not busy_now)) else 0
        i["w_r"] = (base + rng.randrange(0, 4)) & ((1 << ML2R) - 1)
        i["w_c"] = rng.randrange(0, WC - 8)
        i["w_bw4"] = rng.choice([1, 1, 2, 2, 4, 8])
        i["w_bh4"] = rng.choice([1, 1, 1, 2, 4])
        i["w_data"] = rng.getrandbits(ew)
        i["clr"] = 1 if rng.random() < (0.04 if mode != 2 else 0.15) else 0
        i["clr_row"] = (base + rng.randrange(0, 4)) & ((1 << ML2R) - 1)
        i["clr_n"] = rng.choice([1, 1, 2, 3, 5])
        r = rng.random()
        w_rr = m.b_r + m.wi; w_cc = m.b_c + m.wj
        if r < 0.35:
            i["rd_row"], i["rd_col"] = w_rr, w_cc        # the position the fill stores now (if one runs)
        elif r < 0.6:
            i["rd_row"], i["rd_col"] = last               # the position of the clock before
        elif r < 0.8:
            i["rd_row"], i["rd_col"] = (base + rng.randrange(0, 4)) & ((1 << ML2R) - 1), rng.randrange(0, WC)
        else:
            i["rd_row"], i["rd_col"] = rng.randrange(0, 1 << ML2R), rng.randrange(0, WC)
        last = (w_rr, w_cc)
        for k in names:
            getattr(dut, k).value = i[k]
        await ReadOnly()
        # outputs of this clock against the model's state
        if n >= 6:
            got = (int(dut.busy.value), int(dut.rd_written.value), int(dut.rd_ent.value))
            exp = (1 if (m.c_busy or m.w_busy) else 0, m.rw, m.rd2)
            assert got == exp, f"clock {n}: busy / rd_written / rd_ent {got[0]} {got[1]} {got[2]:x}, model {exp[0]} {exp[1]} {exp[2]:x}"
            seen += 1
        m.clock(i)
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
    need = ["lookup of the bit written in the same clock", "lookup of the bit written the clock before",
            "fill into the row cleared the clock before", "a block's first bit in the row the block before ended on two clocks earlier (back to back)",
            "clear starts while a fill runs", "clear ends on the row the waiting fill resumes on", "reset in a fill", "reset in a clear"]
    for k in need:
        assert m.ev.get(k, 0) > 0, f"the stimulus never produced: {k}"
    dut._log.info(f"OK: mv_mem seed {seed}: {seen} clocks compared, " + ", ".join(f"{k}: {m.ev.get(k, 0)}" for k in ["blocks"] + need))
