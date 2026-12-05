#!/usr/bin/env python3
"""Unit test of tools/host/memtest.py without a card: a register model stands for the user BAR (the test image's status
word, the scratch register, each bank's ECC registers with their write-1-to-clear status) and one sparse file for both
DMA channels, the bank size shrunk to 64 MB. Planted faults: a flipped bit, an address line that does not decode (two megabytes that are
one), a bank that did not calibrate, corrected ECC errors, the decoder's image in place of the test image, a bank half
the size its address map says (the U200 rehearsal of 2026-12-04), the counters as the first writes leave them. Two
tests run at the real bank size (16 GB) on a sparse file: about 2 GB of disk for some seconds.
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


def at_real_size(fn):
    """Runs fn with the address map's real bank size (the tests otherwise shrink it to 64 MB)."""
    small, memtest.BANK_BYTES = memtest.BANK_BYTES, 16 << 30
    try:
        return fn()
    finally:
        memtest.BANK_BYTES = small


def test_quick_windows_cover_both_ends():
    def check():
        w = memtest.windows(2, True)
        assert w[0][0] == 2 * memtest.BANK_BYTES and w[-1][0] + w[-1][1] == 3 * memtest.BANK_BYTES and len(w) == 3
        h = memtest.windows(2, True, 8 << 30)           # a bank found to be 8 GB: the windows stay inside it
        assert h[0][0] == 2 * memtest.BANK_BYTES and h[-1][0] + h[-1][1] == 2 * memtest.BANK_BYTES + (8 << 30) and len(h) == 3
        assert all(h[i][0] + h[i][1] <= h[i + 1][0] for i in range(2))
    at_real_size(check)
    assert memtest.windows(1, True) == [(memtest.BANK_BYTES, memtest.BANK_BYTES)]      # too small for three windows: all of it


def aliased(bit):
    """PWRITE / PREAD of a card on which that address bit has no effect: (restore function)."""
    realw, realr = memtest.PWRITE, memtest.PREAD
    memtest.PWRITE = lambda fd, b, off: realw(fd, b, off & ~(1 << bit))
    memtest.PREAD = lambda fd, n, off: realr(fd, n, off & ~(1 << bit))

    def restore():
        memtest.PWRITE, memtest.PREAD = realw, realr
    return restore


def test_quick_run_at_the_real_size_passes_on_a_sound_file():
    """The write and the check agree with each other at the offsets the card is given (to 64 GB): the rehearsal's
    failure was not the test's arithmetic."""
    def check():
        with tempfile.TemporaryDirectory(dir=os.path.expanduser("~")) as tmp:
            _, regs, h2c, c2h = fake(tmp, status=0x4D54200F)
            lines = []
            res = memtest.run(regs, h2c, c2h, [0, 3], quick=True, out=lines.append)
            assert memtest.report(res, out=lines.append), lines
            assert all(r.size == 16 << 30 and r.rd_bytes == 2 * 3 * (256 << 20) and r.bad_words == 0 for r in res)
    at_real_size(check)


def test_the_rehearsal_of_2026_12_04_a_bank_of_8_gb_is_named_and_tested():
    """Address bit 33 without effect inside a bank (what the U200 read): the size probe says 8 GB, the passes stay
    inside it and find no bad word, the bank FAILS for its size alone, and --bank-gb 8 passes it. Before the probe
    the same card read 33554432 bad words a pass and 0x5fd29f05ffa53e0a at address 0."""
    def check():
        with tempfile.TemporaryDirectory(dir=os.path.expanduser("~")) as tmp:
            _, regs, h2c, c2h = fake(tmp, status=0x4D54200F)
            restore = aliased(33)
            try:
                lines = []
                res = memtest.run(regs, h2c, c2h, [1], quick=True, passes=1, out=lines.append)
                good = memtest.report(res, out=lines.append)
                assert not good and res[0].size == 8 << 30 and res[0].bad_words == 0 and res[0].error is None, lines
                assert any("bank 1 size: 8192 MB" in ln and "address bit 33 has no effect" in ln for ln in lines), lines
                assert "the bank is 8192 MB, not 16384 MB" in lines[-1] and "what is there is sound" in lines[-1], lines[-1]
                res = memtest.run(regs, h2c, c2h, [1], quick=True, passes=1, out=lambda s: None, expect=8 << 30)
                assert memtest.report(res, out=lambda s: None)
            finally:
                restore()
        # the words the card read, named: bank 0 at 0x0 and bank 1 at 0x400000000 held the words of + 8 GB
        assert "written at 0x200000000, the address with bit 33 changed" in memtest.alias_text(0, 0x5FD29F05FFA53E0A)
        assert "written at 0x600000000, the address with bit 33 changed" in memtest.alias_text(0x400000000, 0x1F77DD0FFEEFBA1F)
        assert memtest.alias_text(0, 0x1234) == ""
    at_real_size(check)


def test_a_small_bank_whose_size_is_found():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        restore = aliased(25)                                   # 64 MB banks of which 32 MB decode
        try:
            res = memtest.run(regs, h2c, c2h, [0, 2], chunk=CHUNK, piece=PIECE, out=lambda s: None)
            assert [r.size for r in res] == [32 << 20, 32 << 20] and not any(r.ok() for r in res)
            assert all(r.bad_words == 0 and r.rd_bytes == 2 * (32 << 20) for r in res)
        finally:
            restore()


def test_a_start_block_that_reads_as_nothing_written_ends_the_bank():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        real = memtest.PREAD
        memtest.PREAD = lambda fd, n, off: bytes(n)             # the card returns zeros
        try:
            res = memtest.run(regs, h2c, c2h, [0], chunk=CHUNK, piece=PIECE, out=lambda s: None)
        finally:
            memtest.PREAD = real
        assert "size probe" in res[0].error and res[0].wr_bytes == 0 and not res[0].ok()


def test_what_the_first_writes_leave_in_the_counters_is_printed_and_not_judged():
    """The U200 rehearsal: status 3, count 255, first error a read-modify-write's, on every bank after the writes of
    fresh memory. Cleared before the first read-back; the bank passes when nothing is counted after that."""
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        lines = []

        def out(line):
            lines.append(line)
            if line.startswith("bank 0 pass 1") and "wrote" in line:
                regs.m[0x10000 + memtest.CE_CNT] = 255
                regs.m[0x10000 + memtest.ECC_STATUS] = 3
                regs.m[0x10000 + memtest.CE_FFA] = 0x0000280F
                regs.m[0x10000 + memtest.CE_FFA + 4] = 0xFF001000
        res = memtest.run(regs, h2c, c2h, [0], chunk=CHUNK, piece=PIECE, out=out)
        assert res[0].ok() and res[0].ce == 0, lines
        ln = [x for x in lines if "after the first writes (not judged)" in x]
        assert len(ln) == 1 and "corrected-error count 255" in ln[0] and "a read-modify-write read" in ln[0] and "corrected error seen, uncorrectable error seen" in ln[0], ln


def test_the_first_error_register_taken_apart():
    t = memtest.ffa_text(0xC80010000000080C)                    # bank 1 of the U200, 2026-12-04
    assert "words 0xc8" in t and "a read-modify-write read" in t and "row 0x0," in t and "column 0x8," in t and "group/bank 0xc" in t
    assert "a read," in memtest.ffa_text(0x0100000012345600) and "row 0x12," in memtest.ffa_text(0x0100000012345600)
    assert memtest.status_text(0) == "0x0" and memtest.status_text(2) == "0x2 (corrected error seen)"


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
    bank.wr_bytes = bank.rd_bytes = bank.size = memtest.BANK_BYTES
    bank.ce, bank.ecc_status, bank.ce_addr = 4, 2, 0x1234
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
            if off >= memtest.BANK_BYTES and n > memtest.PROBE:      # (the size probe's small reads return)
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

def with_cms(regs, temps=None, alive=True):
    """Adds the card management subsystem's register map to the model: every watched sensor at 41 C but `temps`."""
    regs.m[memtest.CMS_MAP] = memtest.CMS_ID if alive else 0
    for name, off, _ in memtest.HEAT_SENSORS:
        regs.m[memtest.CMS_MAP + off + 8] = (temps or {}).get(name, 41)
    return regs


def test_heat_sensor_offsets_are_cms_py_s():
    import cms
    table = {name: off for name, off, unit, _, _ in cms.SENSORS if unit == "C"}
    assert memtest.CMS_MAP == 0x80000 + cms.REGMAP and memtest.CMS_ID == cms.VALID_ID
    for name, off, _ in memtest.HEAT_SENSORS:
        assert table[name] == off, name


def test_cool_card_passes_and_reports_the_temperatures():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        with_cms(regs, {"DIMM_TEMP2": 55, "CAGE_TEMP1": 0})
        writes = []
        wr0 = regs.wr
        regs.wr = lambda a, v: (writes.append(a), wr0(a, v))[1]
        lines = []
        res = memtest.run(regs, h2c, c2h, [0, 1], quick=True, chunk=CHUNK, piece=PIECE, out=lines.append, dimm_c=80, fpga_c=85, heat_every=0)
        assert memtest.report(res, out=lines.append), lines
        assert any("temperatures watched between transfers" in ln and "DIMM_TEMP2 55 C" in ln and "CAGE_TEMP1 reads 0: not watched" in ln for ln in lines), lines
        assert any("highest read" in ln and "DIMM_TEMP2 55 C" in ln and "CAGE_TEMP1" not in ln for ln in lines), lines
        assert not [a for a in writes if a >= 0x80000], "nothing may be written to the card management subsystem"


def test_hot_dimm_stops_the_run_and_fails_every_unfinished_bank():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        with_cms(regs)
        n = [0]
        rd0 = regs.rd

        def rd(a):          # DIMM 1 reaches 81 C at its 40th reading
            if a == memtest.CMS_MAP + 0x11C + 8:
                n[0] += 1
                return 81 if n[0] >= 40 else 60
            return rd0(a)
        regs.rd = rd
        sent = []
        real = memtest.PWRITE
        memtest.PWRITE = lambda fd, b, off: (sent.append(off), real(fd, b, off))[1]
        try:
            lines = []
            res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], quick=True, chunk=CHUNK, piece=PIECE, out=lines.append, dimm_c=80, fpga_c=85, heat_every=0)
        finally:
            memtest.PWRITE = real
        k = len(sent)
        assert not memtest.report(res, out=lines.append)
        assert all(not r.ok() for r in res)
        assert any("TOO HOT: DIMM_TEMP1 reads 81 C, stop at 80 C" in (r.error or "") for r in res), [r.error for r in res]
        assert all("TOO HOT" in (r.error or "") for r in res), [r.error for r in res]
        assert len(sent) == k and k < 60, k        # nothing was sent after the stop


def test_hot_fpga_before_the_first_transfer_sends_nothing():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        with_cms(regs, {"FPGA_TEMP": 86})
        sent = []
        real = memtest.PWRITE
        memtest.PWRITE = lambda fd, b, off: (sent.append(off), real(fd, b, off))[1]
        try:
            lines = []
            res = memtest.run(regs, h2c, c2h, [0, 1, 2, 3], quick=True, chunk=CHUNK, piece=PIECE, out=lines.append, dimm_c=80, fpga_c=85)
        finally:
            memtest.PWRITE = real
        assert not sent, sent
        assert all("TOO HOT: FPGA_TEMP reads 86 C, stop at 85 C" in (r.error or "") for r in res), [r.error for r in res]


def test_subsystem_not_answering_is_said_and_the_test_goes_on():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        with_cms(regs, {"DIMM_TEMP0": 99}, alive=False)
        lines = []
        res = memtest.run(regs, h2c, c2h, [0], quick=True, chunk=CHUNK, piece=PIECE, out=lines.append, dimm_c=80, fpga_c=85, heat_every=0)
        assert memtest.report(res, out=lines.append), lines
        assert any("NOT watched by memtest.py" in ln for ln in lines), lines


def test_without_the_options_the_subsystem_is_not_read():
    with tempfile.TemporaryDirectory() as tmp:
        _, regs, h2c, c2h = fake(tmp)
        with_cms(regs, {"DIMM_TEMP0": 99})
        seen = []
        rd0 = regs.rd
        regs.rd = lambda a: (seen.append(a), rd0(a))[1]
        lines = []
        res = memtest.run(regs, h2c, c2h, [0], quick=True, chunk=CHUNK, piece=PIECE, out=lines.append)
        assert memtest.report(res, out=lines.append), lines
        assert not [a for a in seen if a >= 0x80000]


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            print(f"PASS {name}")
            n += 1
    print(f"{n} tests passed")
