#!/usr/bin/env python3
"""Unit test of tools/host/cms.py without a card: a model of the subsystem's registers and mailbox as AMD's driver
uses them (XRT xmc.c), a healthy card and three unhealthy ones.
    python tools/host/test_cms.py        (or pytest tools/host/test_cms.py)"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cms  # noqa: E402

BASE = 0x80000


class Card:
    def __init__(self, sensors=None, sc_mode=1, alive=True):
        R = BASE + cms.REGMAP
        self.m = {R + cms.HOST_MSG_OFFSET: 0x1000, R + cms.STATUS2: 1, R + cms.STATUS: sc_mode << 28 | 1 << 24 | 1,
                  R + cms.VERSION: 0x0C010100, R + cms.CORE_VERSION: 0x0C01001B}
        self.alive = alive
        good = {"mV": None, "mA": 2500, "C": 41, "RPM": 0}
        for name, off, unit, nominal, _ in cms.SENSORS:
            v = (sensors or {}).get(name, nominal if unit == "mV" else good[unit])
            for k in range(3):
                self.m[R + off + 4 * k] = v
        info = b"".join(bytes([k, len(v)]) + v for k, v in [(0x21, b"21330621T00T"), (0x22, bytes.fromhex("000a35061234")),
                                                             (0x27, b"ALVEO U250 PQ"), (0x28, b"4.6.21"), (0x2A, b"A")])
        self.answer = [cms.OP_BOARD_INFO << 24 | len(info)] + [int.from_bytes(info[i:i + 4].ljust(4, b"\0"), "little") for i in range(0, len(info), 4)]

    def rd(self, a):
        if a == BASE + cms.REGMAP + cms.MAGIC:
            return cms.VALID_ID if self.alive and self.m.get(BASE + cms.MB_RESETN) else 0
        return self.m.get(a, 0)

    def wr(self, a, v):
        R = BASE + cms.REGMAP
        if a == R + cms.CONTROL and v & cms.PKT_OWNER:
            assert self.m[R + 0x1000] == cms.OP_BOARD_INFO << 24, "the only request this tool may send is board information"
            for i, w in enumerate(self.answer):
                self.m[R + 0x1000 + 4 * i] = w
            v &= ~cms.PKT_OWNER
        self.m[a] = v


def run(card):
    lines = []
    return cms.read(card.rd, card.wr, BASE, wait=1, out=lines.append), lines


def test_a_healthy_card():
    bad, lines = run(Card())
    assert bad == [], bad
    text = "\n".join(lines)
    assert "serial number: 21330621T00T" in text and "MAC 0: 00:0a:35:06:12:34" in text and "fan presence: 0x41 ('A')" in text
    assert "12V_PEX       now  12000 mV" in text and "satellite controller mode 1: normal" in text
    assert "power from the two 12 V inputs now: 60.0 W" in text


def test_a_sagging_rail_and_a_hot_dimm():
    bad, lines = run(Card({"12V_AUX": 10800, "DIMM_TEMP2": 83}))
    assert bad == ["12V_AUX 10800 mV", "DIMM_TEMP2 83 C"], bad


def test_a_satellite_controller_in_its_bootloader():
    bad, _ = run(Card(sc_mode=2))
    assert bad and "satellite controller mode 2" in bad[0]


def test_a_subsystem_that_does_not_answer():
    bad, lines = run(Card(alive=False))
    assert bad == ["the card management subsystem's register map does not answer"] and "not 0x74736574" in lines[-1]


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            print(f"PASS {name}")
            n += 1
    print(f"{n} tests passed")
