#!/usr/bin/env python3
"""Memory test of an Alveo card's four DDR4 banks through the card's test image (fpga/u200/memtest.tcl, build.sh
--design memtest): every byte of every bank written over XDMA's H2C channel with a pattern derived from its address,
read back over C2H and compared, then the same with the complement.

    memtest.py --dev N [--banks 0,1,2,3] [--bank-gb 16] [--quick] [--passes 2] [--chunk-mb 64] [--piece-mb 1]
               [--xfer-seconds 30] [--max-seconds N] [--dimm-stop-c C] [--fpga-stop-c C]

--dev N is the xdma driver's number of the card (fpga/u200/card.sh <card> xdma memtest). What it does, in order:
  1. the status word (BAR0 offset 0): the image must be the test image (0x4D54 in the top half), and says which
     banks calibrated. A bank that did not calibrate is reported and left alone (a transfer to it would hang).
  2. each calibrated bank's ECC registers: ECC must be on; the corrected-error count is cleared.
  2a. each bank's SIZE, found, not assumed: a block is written at the bank's start and at every power of two above it
     and the start read back each time. When the start then reads as the block of bank + 2^k, address bit k has no
     effect and the bank is 2^k bytes that repeat. The test image's controllers are configured for the board files'
     16 GB single-rank part and its address map gives a bank 16 GB whatever is in the socket: on the U200 of atium
     (2026-12-04) every bank read its address + 8 GB at its start, that is 8 GB a bank, twice: it is a factory
     32 GB card with four 8 GB 1Rx4 DIMMs (read by eye). The passes test the
     size found; the bank FAILS unless that is --bank-gb (default 16).
  3. a pass: ALL banks written, then ALL banks read back (so a fault in the address decode between banks shows as
     well as one inside a bank). The pattern of a 64-bit word is a hash of its card address / 8: every word of the
     64 GB is different, so a stuck or shorted address line is seen, not only a stuck data bit. Pass 2 writes the
     complement: every bit of every word has held a 0 and a 1.
  4. the ECC registers again. The DIMMs are 72 bits wide with a single-error-correcting code: ONE stuck data bit
     is corrected by the controller and the compare passes. The corrected-error count is the only place it
     shows, so a bank passes only with zero bad words AND zero corrected errors. The counters are read and cleared
     once more AFTER THE FIRST PASS'S WRITES, and what they held then is printed and not judged: the controller reads
     before it writes (read-modify-write, to merge a partial beat), that read is checked too, and a cell nothing has
     written since power-up fails the check. On the U200 every bank had status 3 and a saturated count after the
     writes, the first error's address with its read-modify-write flag set (bit 44). Once every cell of the windows
     has been written, an error is a memory's.
Per bank: megabytes a second written and read, bad words, the first failing address with what was expected and
read. --quick tests three 256 MB windows of each bank (start, middle, end) instead of all of it: the one-minute
answer before the full run. Exit status 0 only when every bank asked for passed.

It cannot hang. Every pwrite / pread runs under --xfer-seconds (default 30; the driver's own limit is 10): one that
does not return is a FAIL naming the bank and the address, the banks not yet finished are reported as not tested
(the DMA channel is no longer usable), and the process leaves. The whole run stops at --max-seconds (default 600
with --quick, 7200 without) the same way. Every line is flushed as it is printed.

--dimm-stop-c / --fpga-stop-c: the card's own temperatures, watched by this process. The test image carries AMD's
card management subsystem (BAR0 0x80000, tools/host/cms.py); its register map holds the satellite controller's
readings, among them the four DIMMs' and the FPGA's. With either option the readings are taken from that map before
the first transfer and then at most every five seconds BETWEEN transfers (never during one), in this process and
through the register mapping it already holds: reads only, the same reads cms.py makes, and nothing is written to
the subsystem. A DIMM (or the fan-side, SE98 and cage sensors, judged with the DIMMs) at or above --dimm-stop-c, or
the FPGA at or above --fpga-stop-c, and nothing more is sent: every unfinished bank FAILS with "TOO HOT" and the
sensor. The subsystem must be answering already (cms.py, card_arrival.sh's stage board, releases it from reset):
when its register map's id does not read, memtest.py says the temperatures are NOT watched and tests on. A sensor
that reads 0 is not fitted or not reported and is named as not watched. Without the options nothing of this is read.
First run on a card on the U250, 2026-12-05 (ddr4 --quick: highest FPGA 56 C, DIMM 49 C read this way).

The transfers are pread and pwrite, never preadv / readv: the xdma driver (2025.2.0) serves the vectored calls
through its asynchronous path, and a synchronous preadv there is a kernel BUG (fs/read_write.c: the driver returns
-EIOCBQUEUED to do_iter_readv_writev), the calling thread killed inside the kernel with the read never done. The
first version of this file read with os.preadv and did exactly that on the U200, three times, on 2026-12-04; its
unit test ran on ordinary files, where preadv works.

The ECC registers, read 2026-12-04 from the controller's own source as the test image was built with it
(ddr4_v2_2_axi_ctrl_top.sv, _reg_bank.sv, mc_ecc_dec_fix.sv under the build's sys_ddr0_0/rtl): ECC_STATUS 0x0, bit 1
a corrected (single-bit) error seen, bit 0 an uncorrectable one, cleared by writing 1s; ECC_ON_OFF 0x8; CE_CNT 0xC,
8 bits, saturating, writable; CE_FFA 0x1C0 / 0x1C4 the first corrected error: bits 63:56 which of the beat's eight
words, 44 the read was a read-modify-write's, 43:24 row, 23:8 column, 7:4 rank, 3:0 bank group and bank."""
import argparse
import os
import queue
import sys
import threading
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from xdma import XdmaRegs  # noqa: E402

BANK_BYTES = 16 << 30
MAGIC = 0x4D54
CARDS = {0x20: "u200", 0x25: "u250"}
ECC_STATUS, ECC_ON_OFF, CE_CNT, CE_FFA = 0x0, 0x8, 0xC, 0x1C0
ST_UE, ST_CE = 1, 2                     # ECC_STATUS bits
PROBE = 4096                            # bytes of a size-probe block


def status_text(st):
    return f"0x{st:x}" + (" (" + ", ".join(n for b, n in ((ST_CE, "corrected error seen"), (ST_UE, "uncorrectable error seen")) if st & b) + ")" if st & 3 else "")


def ffa_text(v):
    """The first-error address register, taken apart (mc_ecc_dec_fix.sv: addr_fifo_load_value)."""
    return (f"0x{v:016x}: words 0x{v >> 56:02x} of the beat, {'a read-modify-write read' if v >> 44 & 1 else 'a read'}, "
            f"row 0x{v >> 24 & 0xFFFFF:x}, column 0x{v >> 8 & 0xFFFF:x}, rank {v >> 4 & 15}, group/bank 0x{v & 15:x}")
MUL, SHIFT = np.uint64(0x9E3779B97F4A7C15), np.uint64(31)


# the two calls that reach the card (the unit test puts its own here)
PREAD, PWRITE = os.pread, os.pwrite


class Stuck(Exception):
    """A transfer that did not return in time, or the run's time bound reached: nothing more is sent."""


CMS_MAP = 0x80000 + 0x28000          # the card management subsystem's register map in the test image's BAR0 (cms.py: base + REGMAP)
CMS_ID = 0x74736574
# name, offset of its three words (maximum, average, now), which limit judges it
HEAT_SENSORS = (("FPGA_TEMP", 0xF8, "fpga"), ("DIMM_TEMP0", 0x110, "dimm"), ("DIMM_TEMP1", 0x11C, "dimm"), ("DIMM_TEMP2", 0x128, "dimm"),
                ("DIMM_TEMP3", 0x134, "dimm"), ("FAN_TEMP", 0x104, "dimm"), ("SE98_TEMP0", 0x140, "dimm"), ("SE98_TEMP1", 0x14C, "dimm"),
                ("SE98_TEMP2", 0x158, "dimm"), ("CAGE_TEMP0", 0x170, "dimm"), ("CAGE_TEMP1", 0x17C, "dimm"))


class Heat:
    """The board's temperatures from the card management subsystem's register map (module text): reads only.
    check() returns the reason to stop, or None; it reads at most once in `every` seconds."""
    def __init__(self, regs, dimm_c, fpga_c, out, every=5.0):
        self.regs, self.limit, self.every, self.last, self.peak = regs, {"dimm": dimm_c, "fpga": fpga_c}, every, None, {}
        magic = regs.rd(CMS_MAP)
        self.on = magic == CMS_ID
        if not self.on:
            out(f"temperatures: the card management subsystem's register map id reads 0x{magic:08x}, not 0x{CMS_ID:08x} "
                f"(not released from reset: tools/host/cms.py does that): the board's temperatures are NOT watched by memtest.py")
            return
        now = self.read()
        self.names = [n for n in now if now[n] > 0]
        self.limits = ", ".join(f"{k.upper() if k == 'fpga' else 'DIMM and board'} stop at {v:g} C" for k, v in self.limit.items() if v is not None)
        out("temperatures watched between transfers: " + (" ".join(f"{n} {now[n]} C" for n in self.names) or "none")
            + f" ({self.limits})" + "".join(f"; {n} reads 0: not watched" for n in now if now[n] <= 0))

    def read(self):
        return {name: self.regs.rd(CMS_MAP + off + 8) for name, off, kind in HEAT_SENSORS if self.limit[kind] is not None}

    def check(self):
        if not self.on or (self.last is not None and time.monotonic() - self.last < self.every):
            return None
        self.last = time.monotonic()
        now = self.read()
        for name, off, kind in HEAT_SENSORS:
            v = now.get(name, 0)
            if name not in self.names or v > 300:       # above 300: not a temperature (a register that stopped answering reads all ones)
                continue
            self.peak[name] = max(self.peak.get(name, 0), v)
            if v >= self.limit[kind]:
                return f"TOO HOT: {name} reads {v} C, stop at {self.limit[kind]:g} C (the card management subsystem's reading): nothing more is sent"
        return None

    def summary(self):
        return "temperatures over the run, highest read: " + (" ".join(f"{n} {v} C" for n, v in self.peak.items()) or "none read")


class Guard:
    """Runs each transfer in one worker thread and waits for it no longer than xfer_s; the run as a whole ends at
    max_s. A call that does not return leaves the worker blocked (a thread in a system call cannot be taken back):
    the guard is then dead and every later call raises Stuck at once."""
    def __init__(self, xfer_s, max_s):
        self.xfer_s, self.end, self.dead, self.heat = xfer_s, time.monotonic() + max_s, None, None
        self.req, self.ans = queue.Queue(), queue.Queue()
        threading.Thread(target=self._work, daemon=True).start()

    def _work(self):
        while True:
            fn = self.req.get()
            try:
                self.ans.put((True, fn()))
            except BaseException as e:      # handed to the caller
                self.ans.put((False, e))

    def call(self, fn, what):
        if self.dead:
            raise Stuck(f"not done: {self.dead}")
        if time.monotonic() > self.end:
            self.dead = "the run's time bound (--max-seconds) was reached"
            raise Stuck(f"stopped at {what}: {self.dead}")
        hot = self.heat.check() if self.heat else None
        if hot:
            self.dead = hot
            raise Stuck(f"stopped before {what}: {hot}")
        self.req.put(fn)
        try:
            good, v = self.ans.get(timeout=self.xfer_s)
        except queue.Empty:
            self.dead = f"{what} did not return within {self.xfer_s:g} s"
            raise Stuck(self.dead) from None
        if not good:
            raise v
        return v


def pattern(addr, nbytes, invert):
    """The 64-bit words of card addresses addr .. addr + nbytes (both multiples of 8)."""
    w = np.arange(addr >> 3, (addr + nbytes) >> 3, dtype=np.uint64)
    w *= MUL
    w ^= w >> SHIFT
    if invert:
        np.invert(w, out=w)
    return w


def status(regs):
    """(card name, [calibrated] * 4, [in reset] * 4) from the status word; exits when this is not the test image."""
    s = regs.rd(0)
    if s >> 16 != MAGIC:
        sys.exit(f"memtest: BAR0 word 0 reads 0x{s:08x}, not the test image's status word (0x4D54....): "
                 "wrong image on the card, or the wrong xdma device")
    return CARDS.get((s >> 8) & 0xFF, f"card code 0x{(s >> 8) & 0xFF:02x}"), [bool(s >> b & 1) for b in range(4)], [bool(s >> (4 + b) & 1) for b in range(4)]


def windows(bank, quick, size=None):
    """What a pass covers of a bank of `size` bytes (default: the address map's BANK_BYTES)."""
    base = bank * BANK_BYTES
    size = BANK_BYTES if size is None else size
    w = 256 << 20
    if not quick or size < 3 * w:
        return [(base, size)]
    return [(base, w), (base + size // 2 - w // 2, w), (base + size - w, w)]


def probe_size(g, h2c, c2h, bank):
    """The bank's size as its addresses decode: the lowest address bit k (PROBE <= 2^k < BANK_BYTES) that has no effect
    makes the bank 2^k bytes; none makes it BANK_BYTES. Sets bank.size, or bank.error when the start block reads as
    neither itself nor the block just written."""
    base = bank.n * BANK_BYTES

    def block(a):
        return pattern(a, PROBE, False).tobytes()
    try:
        g.call(lambda: PWRITE(h2c, block(base), base), f"the size probe's write of bank {bank.n} at 0x{base:x}")
        k = PROBE.bit_length() - 1
        while 1 << k < BANK_BYTES:
            a = base + (1 << k)
            g.call(lambda: PWRITE(h2c, block(a), a), f"the size probe's write of bank {bank.n} at 0x{a:x}")
            got = g.call(lambda: PREAD(c2h, PROBE, base), f"the size probe's read of bank {bank.n} at 0x{base:x}")
            if got == block(a):
                bank.size = 1 << k
                return
            if got != block(base):
                bank.error = (f"size probe: after a write at 0x{a:x} the block at 0x{base:x} reads as neither its own nor that one "
                              f"(first word 0x{int.from_bytes(got[:8], 'little'):016x}, written 0x{int.from_bytes(block(base)[:8], 'little'):016x})")
                return
            k += 1
        bank.size = BANK_BYTES
    except Stuck as e:
        bank.error = str(e)
    except OSError as e:
        bank.error = f"size probe failed: {e}"


class Bank:
    def __init__(self, n):
        self.n, self.bad_words, self.first, self.examples, self.error = n, 0, None, [], None
        self.wr_bytes = self.rd_bytes = 0
        self.wr_s = self.rd_s = 0.0
        self.ce = self.ecc_status = self.ecc_on = self.ce_addr = None
        self.size = None                 # bytes, as the addresses decode (probe_size)
        self.expect = BANK_BYTES         # bytes the bank should have (--bank-gb)

    def ok(self):
        return (self.error is None and self.bad_words == 0 and not self.ce and not (self.ecc_status or 0) & 3
                and self.wr_bytes > 0 and self.rd_bytes == self.wr_bytes and self.size == self.expect)


def write_range(g, h2c, bank, addr, n, invert, chunk, piece):
    for a in range(addr, addr + n, chunk):
        k = min(chunk, addr + n - a)
        view = memoryview(pattern(a, k, invert)).cast("B")
        t0 = time.perf_counter()
        pos = 0
        while pos < k:
            try:
                done = g.call(lambda: PWRITE(h2c, view[pos:pos + piece], a + pos), f"the write of bank {bank.n} at 0x{a + pos:x}")
            except Stuck as e:
                bank.error = str(e)
                return
            except OSError as e:
                bank.error = f"write failed at 0x{a + pos:x}: {e}"
                return
            if done <= 0:
                bank.error = f"short write at 0x{a + pos:x}"
                return
            pos += done
        bank.wr_s += time.perf_counter() - t0
        bank.wr_bytes += k


def read_range(g, c2h, bank, addr, n, invert, chunk, piece):
    buf = np.empty(chunk >> 3, dtype=np.uint64)
    raw = memoryview(buf).cast("B")
    for a in range(addr, addr + n, chunk):
        k = min(chunk, addr + n - a)
        t0 = time.perf_counter()
        pos = 0
        while pos < k:
            try:
                data = g.call(lambda: PREAD(c2h, min(piece, k - pos), a + pos), f"the read of bank {bank.n} at 0x{a + pos:x}")
            except Stuck as e:
                bank.error = str(e)
                return
            except OSError as e:     # an uncorrectable ECC error comes back as SLVERR, which the driver reports as EIO
                bank.error = f"read failed at 0x{a + pos:x}: {e} (an uncorrectable ECC error reads like this)"
                return
            if not data:
                bank.error = f"short read at 0x{a + pos:x}"
                return
            raw[pos:pos + len(data)] = data
            pos += len(data)
        bank.rd_s += time.perf_counter() - t0
        bank.rd_bytes += k
        got, want = buf[:k >> 3], pattern(a, k, invert)
        if not np.array_equal(got, want):
            idx = np.flatnonzero(got != want)
            bank.bad_words += len(idx)
            for i in idx[:max(0, 8 - len(bank.examples))]:
                bank.examples.append((a + 8 * int(i), int(want[i]), int(got[i])))
            if bank.first is None:
                bank.first = bank.examples[0]


def ecc_read(regs, bank):
    base = 0x10000 * (bank.n + 1)
    bank.ecc_on = regs.rd(base + ECC_ON_OFF) & 1
    bank.ecc_status = regs.rd(base + ECC_STATUS)
    bank.ce = regs.rd(base + CE_CNT) & 0xFF
    bank.ce_addr = regs.rd(base + CE_FFA) | regs.rd(base + CE_FFA + 4) << 32


def ecc_clear(regs, bank):
    base = 0x10000 * (bank.n + 1)
    regs.wr(base + CE_CNT, 0)
    regs.wr(base + ECC_STATUS, 3)       # the status bits clear on a 1 written


def say(line):
    print(line, flush=True)


def run(regs, h2c, c2h, banks, quick=False, passes=2, chunk=64 << 20, piece=1 << 20, out=say, xfer_s=30.0, max_s=None, expect=None, dimm_c=None, fpga_c=None,
        heat_every=5.0):
    """The test proper, on open devices: returns the Bank records. (tools/host/test_memtest.py calls it on files.)
    expect: the bytes a bank should have (default BANK_BYTES)."""
    g = Guard(xfer_s, max_s if max_s is not None else (600 if quick else 7200))
    card, calib, in_reset = status(regs)
    out(f"status word 0x{regs.rd(0):08x}: test image on a {card}; calibrated: "
        + " ".join(f"bank{b}={'yes' if calib[b] else 'NO'}" for b in range(4))
        + "; controller in reset: " + " ".join(f"bank{b}={'YES' if in_reset[b] else 'no'}" for b in range(4)))
    regs.wr(8, 0xA5C35A3C)
    scratch = regs.rd(8)
    out(f"scratch register: wrote 0xa5c35a3c, read 0x{scratch:08x}")
    if scratch != 0xA5C35A3C:
        sys.exit("memtest: the scratch register does not read back: the register path is not sound")
    if dimm_c is not None or fpga_c is not None:
        g.heat = Heat(regs, dimm_c, fpga_c, out, heat_every)
    res = [Bank(b) for b in banks]
    live = []
    for r in res:
        r.expect = BANK_BYTES if expect is None else expect
        if not calib[r.n]:
            r.error = "calibration did not complete" + (" (controller in reset: no 300 MHz clock or no lock)" if in_reset[r.n] else "")
            continue
        ecc_read(regs, r)
        out(f"bank {r.n} ECC before: on {r.ecc_on}, status {status_text(r.ecc_status)}, corrected-error count {r.ce}")
        if not r.ecc_on:
            r.error = "ECC_ON_OFF does not read 1: ECC off, or the ECC register map is not what memtest.py assumes"
            continue
        ecc_clear(regs, r)
        ecc_read(regs, r)
        out(f"bank {r.n} ECC cleared: status {status_text(r.ecc_status)}, corrected-error count {r.ce}")
        probe_size(g, h2c, c2h, r)
        if r.error:
            out(f"bank {r.n} size: {r.error}")
            continue
        out(f"bank {r.n} size: {r.size >> 20} MB as its addresses decode"
            + ("" if r.size == BANK_BYTES else f": address bit {r.size.bit_length() - 1} has no effect, 0x{r.n * BANK_BYTES:x} and "
               f"0x{r.n * BANK_BYTES + r.size:x} are one place (the address map gives the bank {BANK_BYTES >> 20} MB)")
            + ("" if r.size == r.expect else f"; expected {r.expect >> 20} MB: the passes test what is there"))
        live.append(r)
    for p in range(passes):
        invert = bool(p & 1)
        name = f"pass {p + 1} ({'complement' if invert else 'pattern'})"
        for r in live:
            if r.error:
                continue
            w0, s0 = r.wr_bytes, r.wr_s
            for a, n in windows(r.n, quick, r.size):
                write_range(g, h2c, r, a, n, invert, chunk, piece)
                if r.error:
                    break
            out(f"bank {r.n} {name}: wrote {(r.wr_bytes - w0) >> 20} MB at {(r.wr_bytes - w0) / max(r.wr_s - s0, 1e-9) / 1e6:.0f} MB/s"
                + (f"; {r.error}" if r.error else ""))
        if p == 0:
            # what the first writes left in the counters is the controller's read-before-write of cells nothing had
            # written (module text): printed, cleared, not judged. From here every cell of the windows is written.
            for r in live:
                ecc_read(regs, r)
                out(f"bank {r.n} ECC after the first writes (not judged): status {status_text(r.ecc_status)}, corrected-error count {r.ce}"
                    + (f", first at {ffa_text(r.ce_addr)}" if r.ce else ""))
                ecc_clear(regs, r)
                ecc_read(regs, r)
                if r.ce or r.ecc_status & 3:
                    out(f"bank {r.n} ECC did not clear: status {status_text(r.ecc_status)}, corrected-error count {r.ce}")
        for r in live:
            if r.error:
                continue
            r0, s0, b0 = r.rd_bytes, r.rd_s, r.bad_words
            for a, n in windows(r.n, quick, r.size):
                read_range(g, c2h, r, a, n, invert, chunk, piece)
                if r.error:
                    break
            out(f"bank {r.n} {name}: read {(r.rd_bytes - r0) >> 20} MB at {(r.rd_bytes - r0) / max(r.rd_s - s0, 1e-9) / 1e6:.0f} MB/s, "
                f"{r.bad_words - b0} bad words" + (f"; {r.error}" if r.error else ""))
    for r in live:
        ecc_read(regs, r)
        out(f"bank {r.n} ECC after: status {status_text(r.ecc_status)}, corrected-error count {r.ce}"
            + (f" (255 = at least; first at {ffa_text(r.ce_addr)})" if r.ce else ""))
    if g.heat and g.heat.on:
        out(g.heat.summary())
    return res


def alias_text(addr, got):
    """When a bad word is the word of the address with one bit changed (either pass's), says which bit."""
    for k in range(3, 36):
        other = addr ^ (1 << k)
        for inv in (False, True):
            if int(pattern(other & ~7, 8, inv)[0]) == got:
                return (f": that is the {'complement ' if inv else ''}word written at 0x{other:x}, the address with bit {k} changed "
                        "(an address bit that is not decoded)")
    return ""


def report(res, out=say):
    for r in res:
        if r.ok():
            out(f"bank {r.n}: PASS  {r.size >> 20} MB bank, {r.rd_bytes >> 20} MB compared over the passes, write {r.wr_bytes / max(r.wr_s, 1e-9) / 1e6:.0f} MB/s, "
                f"read {r.rd_bytes / max(r.rd_s, 1e-9) / 1e6:.0f} MB/s, 0 bad words, 0 corrected errors")
            continue
        why = []
        if r.error:
            why.append(r.error)
        if r.size is not None and r.size != r.expect:
            why.append(f"the bank is {r.size >> 20} MB, not {r.expect >> 20} MB: address bit {r.size.bit_length() - 1} has no effect "
                       f"(a smaller DIMM than expected, under a controller set for the board files' 16 GB part; --bank-gb {r.size >> 30} accepts it)"
                       if r.size < r.expect else f"the bank is {r.size >> 20} MB, not the {r.expect >> 20} MB asked for (--bank-gb)")
        if r.bad_words:
            a, want, got = r.first
            why.append(f"{r.bad_words} bad words, first at 0x{a:x} (bank offset 0x{a - r.n * BANK_BYTES:x}): expected 0x{want:016x}, "
                       f"read 0x{got:016x}, differing bits 0x{want ^ got:016x}" + alias_text(a, got))
        if (r.ecc_status or 0) & 3 and not r.ce:
            why.append(f"ECC status {status_text(r.ecc_status)} after the passes")
        if r.ce:
            why.append(f"{r.ce} corrected ECC errors after every cell was written (a weak or stuck data bit the 72-bit code hides from the compare), first at {ffa_text(r.ce_addr)}")
        if r.size is not None and r.size != r.expect and not r.bad_words and not r.ce and not r.error and r.rd_bytes == r.wr_bytes > 0:
            why.append(f"what is there is sound: {r.rd_bytes >> 20} MB compared, 0 bad words, 0 corrected errors")
        out(f"bank {r.n}: FAIL  " + "; ".join(why))
        for a, want, got in r.examples[1:]:
            out(f"bank {r.n}:       also 0x{a:x}: expected 0x{want:016x}, read 0x{got:016x}, differing bits 0x{want ^ got:016x}")
    return all(r.ok() for r in res)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dev", type=int, required=True, metavar="N", help="the card's xdma device: /dev/xdmaN_user, _h2c_0, _c2h_0")
    ap.add_argument("--banks", default="0,1,2,3", help="the DDR4 banks to test (default all four)")
    ap.add_argument("--bank-gb", type=int, default=16, help="the size a bank should have (default 16); the size found is tested either way")
    ap.add_argument("--quick", action="store_true", help="three 256 MB windows a bank instead of all of it")
    ap.add_argument("--passes", type=int, default=2, help="1: the pattern only; 2 (default): then its complement")
    ap.add_argument("--chunk-mb", type=int, default=64, help="megabytes generated and compared at a time")
    ap.add_argument("--piece-mb", type=int, default=1, help="megabytes a pwrite / pread (3 MB in one pwrite returned EIO on the U200, 2026-10-27)")
    ap.add_argument("--xfer-seconds", type=float, default=30.0, help="a pwrite / pread that has not returned after this long is a FAIL (default 30)")
    ap.add_argument("--max-seconds", type=float, default=None, help="the whole run stops here (default 600 with --quick, 7200 without)")
    ap.add_argument("--dimm-stop-c", type=float, default=None, help="stop when a DIMM or board sensor of the card management subsystem reads this or more (default: not read)")
    ap.add_argument("--fpga-stop-c", type=float, default=None, help="stop when the subsystem's FPGA temperature reads this or more (default: not read)")
    a = ap.parse_args()
    banks = [int(b) for b in a.banks.split(",")]
    if any(b not in range(4) for b in banks):
        sys.exit("memtest: banks are 0..3")
    prefix = f"/dev/xdma{a.dev}"
    regs = XdmaRegs(a.dev, span=0x100000)
    h2c, c2h = os.open(prefix + "_h2c_0", os.O_WRONLY), os.open(prefix + "_c2h_0", os.O_RDONLY)
    t0 = time.time()
    res = run(regs, h2c, c2h, banks, a.quick, a.passes, a.chunk_mb << 20, a.piece_mb << 20, xfer_s=a.xfer_seconds, max_s=a.max_seconds,
              expect=a.bank_gb << 30, dimm_c=a.dimm_stop_c, fpga_c=a.fpga_stop_c)
    good = report(res)
    say(f"memtest {'quick ' if a.quick else ''}{'PASS' if good else 'FAIL'}: banks sound: {' '.join(str(r.n) for r in res if r.ok()) or 'none'}; "
          f"not sound: {' '.join(str(r.n) for r in res if not r.ok()) or 'none'}; {time.time() - t0:.0f} s")
    sys.stdout.flush()
    os._exit(0 if good else 1)      # not sys.exit: a transfer that never returned has left a thread in the kernel


if __name__ == "__main__":
    main()
