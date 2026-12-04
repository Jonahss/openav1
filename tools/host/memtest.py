#!/usr/bin/env python3
"""Memory test of an Alveo card's four DDR4 banks through the card's test image (fpga/u200/memtest.tcl, build.sh
--design memtest): every byte of every bank written over XDMA's H2C channel with a pattern derived from its address,
read back over C2H and compared, then the same with the complement.

    memtest.py --dev N [--banks 0,1,2,3] [--quick] [--passes 2] [--chunk-mb 64] [--piece-mb 1]
               [--xfer-seconds 30] [--max-seconds N]

--dev N is the xdma driver's number of the card (fpga/u200/card.sh <card> xdma memtest). What it does, in order:
  1. the status word (BAR0 offset 0): the image must be the test image (0x4D54 in the top half), and says which
     banks calibrated. A bank that did not calibrate is reported and left alone (a transfer to it would hang).
  2. each calibrated bank's ECC registers: ECC must be on; the corrected-error count is cleared.
  3. a pass: ALL banks written, then ALL banks read back (so a fault in the address decode between banks shows as
     well as one inside a bank). The pattern of a 64-bit word is a hash of its card address / 8: every word of the
     64 GB is different, so a stuck or shorted address line is seen, not only a stuck data bit. Pass 2 writes the
     complement: every bit of every word has held a 0 and a 1.
  4. the ECC registers again. The DIMMs are 72 bits wide with a single-error-correcting code: ONE stuck data bit
     is corrected by the controller and the compare passes. The corrected-error count is the only place it
     shows, so a bank passes only with zero bad words AND zero corrected errors.
Per bank: megabytes a second written and read, bad words, the first failing address with what was expected and
read. --quick tests three 256 MB windows of each bank (start, middle, end) instead of all of it: the one-minute
answer before the full run. Exit status 0 only when every bank asked for passed.

It cannot hang. Every pwrite / pread runs under --xfer-seconds (default 30; the driver's own limit is 10): one that
does not return is a FAIL naming the bank and the address, the banks not yet finished are reported as not tested
(the DMA channel is no longer usable), and the process leaves. The whole run stops at --max-seconds (default 600
with --quick, 7200 without) the same way. Every line is flushed as it is printed.

The transfers are pread and pwrite, never preadv / readv: the xdma driver (2025.2.0) serves the vectored calls
through its asynchronous path, and a synchronous preadv there is a kernel BUG (fs/read_write.c: the driver returns
-EIOCBQUEUED to do_iter_readv_writev), the calling thread killed inside the kernel with the read never done. The
first version of this file read with os.preadv and did exactly that on the U200, three times, on 2026-12-04; its
unit test ran on ordinary files, where preadv works.

The ECC register offsets are PG150's "ECC control/status" map as I remember it, not yet read against the document
(ECC_STATUS 0x0: two bits, a corrected and an uncorrected error seen, cleared by writing 1s; ECC_ON_OFF 0x8; CE_CNT
0xC, 8 bits; CE_FFA 0x1C0 / 0x1C4 the first corrected error's address). ECC_ON_OFF reading 1 on every calibrated
bank is the check that the map is right (the U200's standing image reads 1 there: docs/u250-arrival.md)."""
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
MUL, SHIFT = np.uint64(0x9E3779B97F4A7C15), np.uint64(31)


# the two calls that reach the card (the unit test puts its own here)
PREAD, PWRITE = os.pread, os.pwrite


class Stuck(Exception):
    """A transfer that did not return in time, or the run's time bound reached: nothing more is sent."""


class Guard:
    """Runs each transfer in one worker thread and waits for it no longer than xfer_s; the run as a whole ends at
    max_s. A call that does not return leaves the worker blocked (a thread in a system call cannot be taken back):
    the guard is then dead and every later call raises Stuck at once."""
    def __init__(self, xfer_s, max_s):
        self.xfer_s, self.end, self.dead = xfer_s, time.monotonic() + max_s, None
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


def windows(bank, quick):
    base = bank * BANK_BYTES
    if not quick:
        return [(base, BANK_BYTES)]
    w = 256 << 20
    return [(base, w), (base + BANK_BYTES // 2 - w // 2, w), (base + BANK_BYTES - w, w)]


class Bank:
    def __init__(self, n):
        self.n, self.bad_words, self.first, self.examples, self.error = n, 0, None, [], None
        self.wr_bytes = self.rd_bytes = 0
        self.wr_s = self.rd_s = 0.0
        self.ce = self.ecc_status = self.ecc_on = self.ce_addr = None

    def ok(self):
        return (self.error is None and self.bad_words == 0 and not self.ce and not (self.ecc_status or 0) & 3
                and self.wr_bytes > 0 and self.rd_bytes == self.wr_bytes)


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


def run(regs, h2c, c2h, banks, quick=False, passes=2, chunk=64 << 20, piece=1 << 20, out=say, xfer_s=30.0, max_s=None):
    """The test proper, on open devices: returns the Bank records. (tools/host/test_memtest.py calls it on files.)"""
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
    res = [Bank(b) for b in banks]
    live = []
    for r in res:
        if not calib[r.n]:
            r.error = "calibration did not complete" + (" (controller in reset: no 300 MHz clock or no lock)" if in_reset[r.n] else "")
            continue
        ecc_read(regs, r)
        out(f"bank {r.n} ECC before: on {r.ecc_on}, status 0x{r.ecc_status:x}, corrected-error count {r.ce}")
        if not r.ecc_on:
            r.error = "ECC_ON_OFF does not read 1: ECC off, or the ECC register map is not what memtest.py assumes"
            continue
        ecc_clear(regs, r)
        ecc_read(regs, r)
        out(f"bank {r.n} ECC cleared: status 0x{r.ecc_status:x}, corrected-error count {r.ce}")
        live.append(r)
    for p in range(passes):
        invert = bool(p & 1)
        name = f"pass {p + 1} ({'complement' if invert else 'pattern'})"
        for r in live:
            if r.error:
                continue
            w0, s0 = r.wr_bytes, r.wr_s
            for a, n in windows(r.n, quick):
                write_range(g, h2c, r, a, n, invert, chunk, piece)
                if r.error:
                    break
            out(f"bank {r.n} {name}: wrote {(r.wr_bytes - w0) >> 20} MB at {(r.wr_bytes - w0) / max(r.wr_s - s0, 1e-9) / 1e6:.0f} MB/s"
                + (f"; {r.error}" if r.error else ""))
        for r in live:
            if r.error:
                continue
            r0, s0, b0 = r.rd_bytes, r.rd_s, r.bad_words
            for a, n in windows(r.n, quick):
                read_range(g, c2h, r, a, n, invert, chunk, piece)
                if r.error:
                    break
            out(f"bank {r.n} {name}: read {(r.rd_bytes - r0) >> 20} MB at {(r.rd_bytes - r0) / max(r.rd_s - s0, 1e-9) / 1e6:.0f} MB/s, "
                f"{r.bad_words - b0} bad words" + (f"; {r.error}" if r.error else ""))
    for r in live:
        ecc_read(regs, r)
        out(f"bank {r.n} ECC after: status 0x{r.ecc_status:x}, corrected-error count {r.ce}"
            + (f" (255 = at least; first at controller address 0x{r.ce_addr:x})" if r.ce else ""))
    return res


def report(res, out=say):
    for r in res:
        if r.ok():
            out(f"bank {r.n}: PASS  {r.rd_bytes >> 20} MB compared over the passes, write {r.wr_bytes / max(r.wr_s, 1e-9) / 1e6:.0f} MB/s, "
                f"read {r.rd_bytes / max(r.rd_s, 1e-9) / 1e6:.0f} MB/s, 0 bad words, 0 corrected errors")
            continue
        why = []
        if r.error:
            why.append(r.error)
        if r.bad_words:
            a, want, got = r.first
            why.append(f"{r.bad_words} bad words, first at 0x{a:x} (bank offset 0x{a - r.n * BANK_BYTES:x}): expected 0x{want:016x}, "
                       f"read 0x{got:016x}, differing bits 0x{want ^ got:016x}")
        if (r.ecc_status or 0) & 3 and not r.ce:
            why.append(f"ECC status 0x{r.ecc_status:x} after the passes (an error was seen by the controller)")
        if r.ce:
            why.append(f"{r.ce} corrected ECC errors (a weak or stuck data bit the 72-bit code hides from the compare), first at controller address 0x{r.ce_addr:x}")
        out(f"bank {r.n}: FAIL  " + "; ".join(why))
        for a, want, got in r.examples[1:]:
            out(f"bank {r.n}:       also 0x{a:x}: expected 0x{want:016x}, read 0x{got:016x}, differing bits 0x{want ^ got:016x}")
    return all(r.ok() for r in res)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dev", type=int, required=True, metavar="N", help="the card's xdma device: /dev/xdmaN_user, _h2c_0, _c2h_0")
    ap.add_argument("--banks", default="0,1,2,3", help="the DDR4 banks to test (default all four)")
    ap.add_argument("--quick", action="store_true", help="three 256 MB windows a bank instead of all 16 GB")
    ap.add_argument("--passes", type=int, default=2, help="1: the pattern only; 2 (default): then its complement")
    ap.add_argument("--chunk-mb", type=int, default=64, help="megabytes generated and compared at a time")
    ap.add_argument("--piece-mb", type=int, default=1, help="megabytes a pwrite / pread (3 MB in one pwrite returned EIO on the U200, 2026-10-27)")
    ap.add_argument("--xfer-seconds", type=float, default=30.0, help="a pwrite / pread that has not returned after this long is a FAIL (default 30)")
    ap.add_argument("--max-seconds", type=float, default=None, help="the whole run stops here (default 600 with --quick, 7200 without)")
    a = ap.parse_args()
    banks = [int(b) for b in a.banks.split(",")]
    if any(b not in range(4) for b in banks):
        sys.exit("memtest: banks are 0..3")
    prefix = f"/dev/xdma{a.dev}"
    regs = XdmaRegs(a.dev, span=0x100000)
    h2c, c2h = os.open(prefix + "_h2c_0", os.O_WRONLY), os.open(prefix + "_c2h_0", os.O_RDONLY)
    t0 = time.time()
    res = run(regs, h2c, c2h, banks, a.quick, a.passes, a.chunk_mb << 20, a.piece_mb << 20, xfer_s=a.xfer_seconds, max_s=a.max_seconds)
    good = report(res)
    say(f"memtest {'quick ' if a.quick else ''}{'PASS' if good else 'FAIL'}: banks sound: {' '.join(str(r.n) for r in res if r.ok()) or 'none'}; "
          f"not sound: {' '.join(str(r.n) for r in res if not r.ok()) or 'none'}; {time.time() - t0:.0f} s")
    sys.stdout.flush()
    os._exit(0 if good else 1)      # not sys.exit: a transfer that never returned has left a thread in the kernel


if __name__ == "__main__":
    main()
