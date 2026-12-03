#!/usr/bin/env python3
"""The board's own health, read from the card's satellite controller through AMD's card management subsystem (the
CMS IP in the test image, fpga/u200/memtest.tcl): the board's supply rails and currents, the board, DIMM and cage
temperatures, the fan, the card's serial number, MAC addresses, name and the satellite controller's firmware version.
None of this is on the FPGA's own system monitor (fpga/u200/temp.sh), which sees the die and three core rails only.

    cms.py --dev N [--base 0x80000] [--check]

--dev N: the card's xdma device (fpga/u200/card.sh <card> xdma memtest). --check: exit status 1 unless the register
map answers, the satellite controller is in its normal mode, the rails are inside the limits below and nothing is
too hot.

Where the register offsets come from. Inside the subsystem's register map they are those of AMD's own Linux driver
for the same firmware (XRT, core/pcie/driver/linux/xocl/subdev/xmc.c: XMC_*_REG, the mailbox, the board-info keys),
read 2026-12-03. Three words a sensor: maximum, average, instantaneous (mV, mA, degrees C, RPM). The subsystem's own
layout (the MicroBlaze reset at 0x2_0000, the register map at 0x2_8000) is PG348's as I remember it and has not
been read against a card: the map's first word must read 0x74736574, which is the check.
What this tool writes: the MicroBlaze reset release, and one mailbox request (board information). Nothing else: no
firmware update, no QSFP control, no power or clock throttling settings.
The limits are mine (rail +-5 %, the 12 V inputs +-8 %, FPGA below 85 C, anything else below 80 C), not AMD's."""
import argparse
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

MB_RESETN, REGMAP = 0x20000, 0x28000
MAGIC, VERSION, STATUS, ERROR, CONTROL = 0x0, 0x4, 0x8, 0xC, 0x18
HOST_MSG_OFFSET, HOST_MSG_ERROR, STATUS2, CORE_VERSION = 0x300, 0x304, 0x30C, 0xC4C
VALID_ID = 0x74736574
PKT_OWNER, PKT_ERR = 1 << 5, 1 << 26
OP_BOARD_INFO = 0x4
SC_MODES = {0: "unknown", 1: "normal", 2: "bootloader, not synchronised", 3: "bootloader, synchronised", 4: "bootloader, not upgradable",
            5: "normal, not upgradable", 6: "(6)", 7: "(7)"}                # xmc.c enum sc_mode; 1 and 5 are its "ready"
# name, offset of the three words, unit, nominal (None: reported only), tolerance
SENSORS = [
    ("12V_PEX", 0x20, "mV", 12000, 0.08), ("3V3_PEX", 0x2C, "mV", 3300, 0.08), ("3V3_AUX", 0x38, "mV", 3300, 0.08),
    ("12V_AUX", 0x44, "mV", 12000, 0.08), ("DDR4_VPP_BTM", 0x50, "mV", 2500, 0.05), ("SYS_5V5", 0x5C, "mV", 5500, 0.08),
    ("VCC1V2_TOP", 0x68, "mV", 1200, 0.05), ("VCC1V8", 0x74, "mV", 1800, 0.05), ("VCC0V85", 0x80, "mV", 850, 0.05),
    ("DDR4_VPP_TOP", 0x8C, "mV", 2500, 0.05), ("MGT0V9AVCC", 0x98, "mV", 900, 0.05), ("12V_SW", 0xA4, "mV", 12000, 0.08),
    ("MGTAVTT", 0xB0, "mV", 1200, 0.05), ("VCC1V2_BTM", 0xBC, "mV", 1200, 0.05), ("12V_PEX_I_IN", 0xC8, "mA", None, 0),
    ("12V_AUX_I_IN", 0xD4, "mA", None, 0), ("VCCINT", 0xE0, "mV", 850, 0.05), ("VCCINT_I", 0xEC, "mA", None, 0),
    ("FPGA_TEMP", 0xF8, "C", None, 85), ("FAN_TEMP", 0x104, "C", None, 80), ("DIMM_TEMP0", 0x110, "C", None, 80),
    ("DIMM_TEMP1", 0x11C, "C", None, 80), ("DIMM_TEMP2", 0x128, "C", None, 80), ("DIMM_TEMP3", 0x134, "C", None, 80),
    ("SE98_TEMP0", 0x140, "C", None, 80), ("SE98_TEMP1", 0x14C, "C", None, 80), ("SE98_TEMP2", 0x158, "C", None, 80),
    ("FAN_SPEED", 0x164, "RPM", None, 0), ("CAGE_TEMP0", 0x170, "C", None, 80), ("CAGE_TEMP1", 0x17C, "C", None, 80),
    ("VCCINT_TEMP", 0x2CC, "C", None, 100),
]
MUST_READ = ("12V_PEX", "3V3_PEX", "VCCINT", "FPGA_TEMP")      # a card whose controller answers reads these as non-zero
BDINFO = {0x21: "serial number", 0x22: "MAC 0", 0x23: "MAC 1", 0x24: "MAC 2", 0x25: "MAC 3", 0x26: "revision", 0x27: "name",
          0x28: "satellite firmware version", 0x29: "maximum power", 0x2A: "fan presence", 0x2B: "configuration mode", 0x4B: "MAC block"}


def board_info(rd, wr):
    """The board-information packet (xmc.c: xmc_send_pkt / xmc_recv_pkt, XPO_BOARD_INFO): {key: bytes}."""
    mbx = rd(REGMAP + HOST_MSG_OFFSET)
    if mbx in (0, 0xDEADFA11):
        raise OSError(f"mailbox not ready (HOST_MSG_OFFSET reads 0x{mbx:x})")
    wr(REGMAP + mbx, OP_BOARD_INFO << 24)
    wr(REGMAP + CONTROL, rd(REGMAP + CONTROL) | PKT_OWNER)
    t0 = time.time()
    while rd(REGMAP + CONTROL) & PKT_OWNER:
        if time.time() - t0 > 10:
            raise OSError("mailbox: the controller did not take the request in 10 s")
        time.sleep(0.05)
    if rd(REGMAP + ERROR) & PKT_ERR:
        raise OSError(f"mailbox: packet error {rd(REGMAP + HOST_MSG_ERROR)}")
    hdr = rd(REGMAP + mbx)
    n = hdr & 0xFFF
    if hdr >> 24 != OP_BOARD_INFO or n == 0:
        raise OSError(f"mailbox: answer header 0x{hdr:08x} is not a board-information packet")
    raw = b"".join(rd(REGMAP + mbx + 4 + 4 * i).to_bytes(4, "little") for i in range((n + 3) // 4))[:n]
    info, i = {}, 0
    while i + 2 <= len(raw):                      # key, length, value
        key, ln = raw[i], raw[i + 1]
        info[key] = raw[i + 2:i + 2 + ln]
        i += 2 + ln
    return info


def show_info(info, out):
    for key, val in info.items():
        name = BDINFO.get(key, f"key 0x{key:02x}")
        if key in (0x22, 0x23, 0x24, 0x25) and len(val) == 6:
            text = ":".join(f"{b:02x}" for b in val)
        elif key == 0x4B and len(val) == 8:
            text = f"{int.from_bytes(val[:2], 'little')} addresses from " + ":".join(f"{b:02x}" for b in val[2:])
        elif key in (0x29, 0x2A, 0x2B) and len(val) <= 2:
            text = " ".join(f"0x{b:02x}" for b in val) + (f" ('{chr(val[0])}')" if val and 32 < val[0] < 127 else "")
        else:
            text = val.rstrip(b"\0").decode("ascii", "replace")
        out(f"board info, {name}: {text}")


def read(rd, wr, base=0, wait=30, out=print):
    """Everything, printed; returns the list of reasons the card is not sound by --check's rules (empty: sound)."""
    rd0, wr0 = rd, wr
    rd, wr = (lambda a: rd0(base + a)), (lambda a, v: wr0(base + a, v))
    bad = []
    rst = rd(MB_RESETN)
    if not rst & 1:
        wr(MB_RESETN, 1)
        out(f"MicroBlaze reset register read 0x{rst:x}: released")
    t0 = time.time()
    while True:
        magic, st2 = rd(REGMAP + MAGIC), rd(REGMAP + STATUS2)
        if magic == VALID_ID and st2 & 1:
            break
        if time.time() - t0 > wait:
            if magic != VALID_ID:
                out(f"register map id reads 0x{magic:08x} after {wait} s, not 0x74736574: the subsystem does not answer")
                return ["the card management subsystem's register map does not answer"]
            out(f"sensor data not marked ready after {wait} s (STATUS2 0x{st2:x}); reading on")
            break
        time.sleep(0.2)
    ver, st, err, core = rd(REGMAP + VERSION), rd(REGMAP + STATUS), rd(REGMAP + ERROR), rd(REGMAP + CORE_VERSION)
    sc_mode = st >> 28 & 7
    out(f"register map id 0x{magic:08x}, firmware version 0x{ver:08x}, core version 0x{core:08x}, status 0x{st:08x} "
        f"(satellite controller mode {sc_mode}: {SC_MODES[sc_mode]}; protocol version {st >> 24 & 15}), error 0x{err:08x}")
    if sc_mode not in (1, 5):
        bad.append(f"satellite controller mode {sc_mode} ({SC_MODES[sc_mode]})")
    time.sleep(2)                                   # a moment of readings for the averages
    for name, off, unit, nominal, tol in SENSORS:
        mx, avg, ins = rd(REGMAP + off), rd(REGMAP + off + 4), rd(REGMAP + off + 8)
        note = ""
        if ins == 0 and mx == 0:
            note = "  (reads 0: not fitted on this card, or not reported)"
            if name in MUST_READ:
                bad.append(f"{name} reads 0")
        elif unit == "mV" and nominal and abs(ins - nominal) > nominal * tol:
            note = f"  OUT OF RANGE ({nominal} mV +-{tol * 100:.0f} %)"
            bad.append(f"{name} {ins} mV")
        elif unit == "C" and tol and ins >= tol:
            note = f"  TOO HOT (limit {tol} C)"
            bad.append(f"{name} {ins} C")
        out(f"{name:13s} now {ins:6d} {unit:3s} average {avg:6d} maximum {mx:6d}{note}")
    i12 = rd(REGMAP + 0xC8 + 8) * rd(REGMAP + 0x20 + 8) + rd(REGMAP + 0xD4 + 8) * rd(REGMAP + 0x44 + 8)
    out(f"power from the two 12 V inputs now: {i12 / 1e6:.1f} W")
    try:
        show_info(board_info(rd, wr), out)
    except OSError as e:
        out(f"board info: {e}")
        bad.append("no board information from the satellite controller")
    return bad


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dev", type=int, required=True, metavar="N", help="the card's xdma device: /dev/xdmaN_user")
    ap.add_argument("--base", type=lambda s: int(s, 0), default=0x80000, help="the subsystem's offset in BAR0 (the test image: 0x80000)")
    ap.add_argument("--check", action="store_true", help="exit status 1 when something is out of its limits")
    a = ap.parse_args()
    from xdma import XdmaRegs
    regs = XdmaRegs(a.dev, span=0x100000)
    s = regs.rd(0)
    if s >> 16 != 0x4D54:
        sys.exit(f"cms: BAR0 word 0 reads 0x{s:08x}, not the test image's status word: the subsystem is in the test image only")
    bad = read(regs.rd, regs.wr, a.base)
    print("cms: " + ("every reading inside its limits" if not bad else "NOT SOUND: " + "; ".join(bad)))
    sys.exit(1 if a.check and bad else 0)


if __name__ == "__main__":
    main()
