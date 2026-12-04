#!/usr/bin/env python3
"""Unit test of tools/host/memtest.py without a card: a register model stands for the user BAR (the test image's status
word, the scratch register, each bank's ECC registers with their write-1-to-clear status) and one sparse file for both
DMA channels, the bank size shrunk to 64 MB. Planted faults: a flipped bit, an address line that does not decode (two megabytes that are
one), a bank that did not calibrate, corrected ECC errors, the decoder's image in place of the test image.
    python tools/host/test_memtest.py        (or pytest tools/host/test_memtest.py)"""
import os
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import memtest  # noqa: E402

memtest.BANK_BYTES = 64 << 20
CHUNK, PIECE = 8 << 20, 1 << 20


def guard():
    return memtest.Guard(30, 600)


class Regs:
    """The test image's registers as memtest.py uses them."""
    def __init__(self, status, ecc_on):
        self.m = {0: status}
        for b in range(4):
            self.m[0x10000 * (b + 1) + memtest.ECC_ON_OFF] = ecc_on[b]

    def rd(self, a):
        return self.m.get(a, 0)

    def wr(self, a, v):
        if a & 0xFFFF == memtest.ECC_STATUS and a >= 0x10000:
            self.m[a] = self.m.get(a, 0) & ~v
        elif a != 0:
            self.m[a] = v


def fake(tmp, status=0x4D54250F, ecc_on=(1, 1, 1, 1)):
    prefix = os.path.join(tmp, "xdma9")
    with open(prefix + "_h2c_0", "wb") as f:
        f.truncate(4 * memtest.BANK_BYTES)
    os.symlink(prefix + "_h2c_0", prefix + "_c2h_0")
    return prefix, Regs(status, ecc_on), os.open(prefix + "_h2c_0", os.O_WRONLY), os.open(prefix + "_c2h_0", os.O_RDONLY)


def test_clean_card_passes():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        lines = []
        res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], chunk=CHUNK, piece=PIECE, out=lines.append)
        assert memtest.report(res, out=lines.append), lines
        assert all(r.rd_bytes == 2 * memtest.BANK_BYTES and r.bad_words == 0 for r in res)
        assert sum("PASS" in ln for ln in lines) == 4


def test_quick_windows_cover_both_ends():
    w = memtest.windows(2, True)
    assert w[0][0] == 2 * memtest.BANK_BYTES and w[-1][0] + w[-1][1] == 3 * memtest.BANK_BYTES and len(w) == 3


def test_every_word_differs_and_the_complement_is_the_complement():
    a = memtest.pattern(0, 1 << 20, False)
    b = memtest.pattern(3 * (16 << 30), 1 << 20, False)
    assert len(set(a.tolist())) == len(a) and not (a == b).any()
    assert ((a ^ memtest.pattern(0, 1 << 20, True)) == 0xFFFFFFFFFFFFFFFF).all()


def test_a_flipped_bit_is_found_with_its_address():
    with tempfile.TemporaryDirectory() as tmp:
        prefix, _, h2c, c2h = fake(tmp)
        bank = memtest.Bank(1)
        base = memtest.BANK_BYTES
        memtest.write_range(guard(), h2c, bank, base, memtest.BANK_BYTES, False, CHUNK, PIECE)
        at = base + (37 << 20) + 0x1238
        with open(prefix + "_h2c_0", "r+b") as f:
            f.seek(at + 5)
            byte = f.read(1)[0]
            f.seek(at + 5)
            f.write(bytes([byte ^ 0x10]))
        memtest.read_range(guard(), c2h, bank, base, memtest.BANK_BYTES, False, CHUNK, PIECE)
        assert bank.bad_words == 1 and bank.first[0] == at and bank.first[1] ^ bank.first[2] == 0x10 << 40
        lines = []
        assert not memtest.report([bank], out=lines.append)
        assert f"first at 0x{at:x}" in lines[0] and "FAIL" in lines[0]


def test_two_megabytes_that_are_one_are_found():
    with tempfile.TemporaryDirectory() as tmp:
        prefix, _, h2c, c2h = fake(tmp)
        bank = memtest.Bank(0)
        memtest.write_range(guard(), h2c, bank, 0, memtest.BANK_BYTES, False, CHUNK, PIECE)
        with open(prefix + "_h2c_0", "r+b") as f:      # address bit 20 not decoded: megabyte 3 holds what megabyte 2 was sent
            f.seek(2 << 20)
            mb = f.read(1 << 20)
            f.seek(3 << 20)
            f.write(mb)
        memtest.read_range(guard(), c2h, bank, 0, memtest.BANK_BYTES, False, CHUNK, PIECE)
        assert bank.bad_words == (1 << 20) // 8 and bank.first[0] == 3 << 20


def test_an_uncalibrated_bank_is_reported_and_the_others_tested():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp, status=0x4D54254B)       # bank 2: not calibrated, controller in reset
        lines = []
        res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], passes=1, chunk=CHUNK, piece=PIECE, out=lines.append)
        assert not memtest.report(res, out=lines.append)
        assert [r.ok() for r in res] == [True, True, False, True]
        assert "calibration did not complete" in res[2].error and res[2].wr_bytes == 0


def test_corrected_ecc_errors_fail_a_bank_whose_data_compared():
    bank = memtest.Bank(3)
    bank.wr_bytes = bank.rd_bytes = memtest.BANK_BYTES
    bank.ce, bank.ecc_status, bank.ce_addr = 4, 1, 0x1234
    lines = []
    assert not memtest.report([bank], out=lines.append) and "4 corrected ECC errors" in lines[0]


def test_an_error_the_controller_saw_during_the_passes_fails_the_bank():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)

        def out(line):                              # the controller corrects a bit in bank 1 while pass 1 is read
            if line.startswith("bank 1 pass 1") and "read" in line:
                regs.m[0x20000 + memtest.CE_CNT] = 2
                regs.m[0x20000 + memtest.ECC_STATUS] = 1
        res = memtest.run(regs, h2c, c2h, [0, 1], passes=1, chunk=CHUNK, piece=PIECE, out=out)
        assert res[0].ok() and not res[1].ok() and res[1].ce == 2 and res[1].bad_words == 0


def test_ecc_off_is_not_tested():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp, ecc_on=(1, 0, 1, 1))
        res = memtest.run(regs, h2c, c2h, [0, 1], passes=1, chunk=CHUNK, piece=PIECE, out=lambda s: None)
        assert res[0].ok() and not res[1].ok() and "ECC_ON_OFF" in res[1].error


def test_the_decoder_image_is_refused():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp, status=0xA71D0001)       # dec_host's ID word
        try:
            memtest.run(regs, h2c, c2h, [0], chunk=CHUNK, piece=PIECE, out=lambda s: None)
        except SystemExit as e:
            assert "not the test image" in str(e)
        else:
            raise AssertionError("ran on the decoder's image")


def test_a_read_that_never_returns_is_a_fail_not_a_hang():
    """The first read of bank 1 blocks for ever (the U200 rehearsal of 2026-12-04, where it was the driver): the run
    ends within the transfer limit, bank 1 names the address, the banks after it are reported as not tested, and
    bank 0, read before it, keeps its result."""
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        real = memtest.PREAD

        def pread(fd, n, off):
            if off >= memtest.BANK_BYTES:
                threading.Event().wait()
            return real(fd, n, off)
        memtest.PREAD = pread
        try:
            lines = []
            t0 = time.monotonic()
            res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], passes=1, chunk=CHUNK, piece=PIECE, out=lines.append, xfer_s=0.5)
            took = time.monotonic() - t0
        finally:
            memtest.PREAD = real
        assert took < 20, took
        assert not memtest.report(res, out=lines.append)
        assert f"the read of bank 1 at 0x{memtest.BANK_BYTES:x} did not return within 0.5 s" in res[1].error, res[1].error
        assert all("not done" in r.error and "bank 1" in r.error for r in res[2:]), [r.error for r in res]
        assert res[0].error is None and res[0].rd_bytes == memtest.BANK_BYTES and res[0].bad_words == 0


def test_the_run_stops_at_its_time_bound():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        lines = []
        res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], chunk=CHUNK, piece=PIECE, out=lines.append, max_s=0.0)
        assert not memtest.report(res, out=lines.append)
        assert all("time bound" in r.error for r in res), [r.error for r in res]


def test_no_vectored_read_or_write_in_tools_host():
    """preadv / readv / pwritev / writev go through the xdma driver's asynchronous path: a kernel BUG when the call is
    synchronous (2026-12-04, three on atium, the U200 off the bus after them). No file under tools/host may call one."""
    import re
    here = os.path.dirname(os.path.abspath(__file__))
    call = re.compile(r"\b(preadv2?|pwritev2?|readv|writev)\s*\(")
    found = []
    for d, _, names in os.walk(here):
        for n in names:
            p = os.path.join(d, n)
            if n.endswith((".pyc", ".so", ".o")) or os.path.samefile(p, __file__):
                continue
            try:
                text = open(p, encoding="utf-8").read()
            except (UnicodeDecodeError, OSError):
                continue
            found += [f"{os.path.relpath(p, here)}:{k + 1}: {ln.strip()[:80]}" for k, ln in enumerate(text.splitlines()) if call.search(ln)]
    assert not found, found

if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            print(f"PASS {name}")
            n += 1
    print(f"{n} tests passed")
