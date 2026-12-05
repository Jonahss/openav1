#!/usr/bin/env python3
"""Unit test of fpga/u200/pci_stale.py on stand-in sysfs trees (directories of ordinary files): no PCI device is read.
    python3 fpga/u200/test_pci_stale.py        (or pytest fpga/u200/test_pci_stale.py)"""
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pci_stale  # noqa: E402

TABLE = {"u200": (0x0001, 0x0002), "u250": (0x0250, 0x0252)}


def config(vendor, device, sub, bar0=0, header=0, bar1=0):
    b = bytearray(64)
    b[0:2], b[2:4] = vendor.to_bytes(2, "little"), device.to_bytes(2, "little")
    b[0x0E] = header
    b[0x10:0x14], b[0x14:0x18] = bar0.to_bytes(4, "little"), bar1.to_bytes(4, "little")
    b[0x2C:0x2E], b[0x2E:0x30] = vendor.to_bytes(2, "little"), sub.to_bytes(2, "little")
    return bytes(b)


def function(root, addr, rec, live="same", region=0xF0000000, cls=0x040001, driver=None, mem64=False):
    """A function's directory. rec: (vendor, device, subsystem) of the record. live: "same" (a working device),
    "dead" (all ones), "none" (no config file), or the bytes it answers."""
    d = os.path.join(root, addr)
    os.makedirs(d)
    for name, v in (("vendor", rec[0]), ("device", rec[1]), ("subsystem_device", rec[2])):
        open(os.path.join(d, name), "w").write(f"0x{v:04x}\n")
    open(os.path.join(d, "class"), "w").write(f"0x{cls:06x}\n")
    open(os.path.join(d, "resource"), "w").write(f"0x{region:016x} 0x{region + 0xFFFFF if region else 0:016x} 0x0000000000040200\n" + "0x0 0x0 0x0\n" * 5)
    if live == "same":
        live = config(*rec, bar0=(region & 0xFFFFFFFF) | (4 if mem64 else 0), bar1=region >> 32)
    elif live == "dead":
        live = b"\xff" * 64
    if live != "none":
        open(os.path.join(d, "config"), "wb").write(live)
    if driver:
        os.makedirs(os.path.join(root, "..", "drivers", driver), exist_ok=True)
        os.symlink(os.path.join("..", "..", "drivers", driver), os.path.join(d, "driver"))
    return d


def tree(tmp):
    root = os.path.join(tmp, "devices")
    os.makedirs(root)
    # what a machine has besides the cards: none of it may ever be removed
    function(root, "0000:01:00.0", (0x144D, 0xA80A, 0xA801), region=0xD0000000, cls=0x010802, driver="nvme", mem64=True)
    function(root, "0000:21:00.0", (0x10DE, 0x1F82, 0x1262), region=0xE0000000, cls=0x030000, driver="nouveau")
    function(root, "0000:22:00.0", (0x8086, 0x1533, 0x0000), region=0xE1000000, cls=0x020000)              # no driver, working
    function(root, "0000:23:00.0", (0x1B21, 0x2142, 0x0000), region=0, cls=0x0C0330)                      # no driver, no region
    function(root, "0000:40:03.1", (0x1022, 0x1483, 0x0000), live=config(0x1022, 0x1483, 0, header=1), region=0, cls=0x060400, driver="pcieport")
    return root


def decide(root, card):
    return [(v, a) for v, a, _ in pci_stale.decide(root, card, TABLE)], {a: w for _, a, w in pci_stale.decide(root, card, TABLE)}


def test_the_night_of_2026_12_05_a_foreign_record_in_the_u250_s_slot():
    # the previous owner's 1c9d:0103 record; our test image now answers there; the U200 runs its decoder beside it
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:42:00.0", (0x10EE, 0xA710, 0x0001), driver="xdma")
        function(root, "0000:61:00.0", (0x1C9D, 0x0103, 0x0000), live=config(0x10EE, 0xA710, 0x0252), cls=0x070000)
        got, why = decide(root, "u250")
        assert got == [("remove", "0000:61:00.0")], got
        assert "the record says 1c9d:0103" in why["0000:61:00.0"] and "now answers 10ee:a710 subsystem 0252" in why["0000:61:00.0"]


def test_a_foreign_record_whose_link_is_down_or_whose_config_is_gone():
    for live in ("dead", "none"):
        with tempfile.TemporaryDirectory() as tmp:
            root = tree(tmp)
            function(root, "0000:42:00.0", (0x10EE, 0xA710, 0x0001), driver="xdma")
            function(root, "0000:61:00.0", (0x1C9D, 0x0103, 0x0000), live=live, cls=0x070000)
            got, _ = decide(root, "u250")
            assert got == [("remove", "0000:61:00.0")], (live, got)


def test_a_foreign_design_reprogrammed_with_the_same_ids_is_seen_by_its_reset_register():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:61:00.0", (0x10EE, 0xD000, 0x000E), live=config(0x10EE, 0xD000, 0x000E, bar0=0))
        got, why = decide(root, "u250")
        assert got == [("remove", "0000:61:00.0")] and "reads unassigned" in why["0000:61:00.0"], (got, why)


def test_the_card_s_own_function_always_goes_and_the_other_card_s_never():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:42:00.0", (0x10EE, 0xA710, 0x0001), driver="xdma")
        function(root, "0000:61:00.0", (0x10EE, 0xA710, 0x0252), driver="xdma")
        assert decide(root, "u250")[0] == [("remove", "0000:61:00.0")]
        assert decide(root, "u200")[0] == [("remove", "0000:42:00.0")]


def test_the_other_card_s_function_is_left_even_when_it_does_not_answer():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:42:00.0", (0x10EE, 0xA710, 0x0001), live="dead", driver="xdma")
        function(root, "0000:61:00.0", (0x10EE, 0xA710, 0x0250), driver="xdma")
        got, why = decide(root, "u250")
        assert got == [("leave", "0000:42:00.0"), ("remove", "0000:61:00.0")], got
        assert "the u200's function" in why["0000:42:00.0"]


def test_the_other_card_on_its_factory_image_is_not_touched():
    # until 2026-12-05 program.sh took "the Xilinx functions that are no other card's" when the card had none of its own
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:42:00.0", (0x10EE, 0xD000, 0x000E))            # the U200 from its flash, working
        assert decide(root, "u250")[0] == []


def test_no_working_device_is_ever_named():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        for card in TABLE:
            assert decide(root, card)[0] == [], card


def test_a_device_with_another_driver_is_left_whatever_it_reads():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:02:00.0", (0x144D, 0xA80A, 0xA801), live="dead", cls=0x010802, driver="nvme")
        got, why = decide(root, "u250")
        assert got == [("leave", "0000:02:00.0")] and "driver nvme is bound" in why["0000:02:00.0"], (got, why)


def test_a_port_is_never_judged():
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:60:03.1", (0x1022, 0x1483, 0x0000), live="dead", region=0, cls=0x060400)
        assert decide(root, "u250")[0] == []


def test_a_virtual_function_and_a_translated_address_are_working_devices():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "devices")
        os.makedirs(root)
        d = function(root, "0000:05:00.1", (0x15B3, 0x1018, 0x0001), live="dead", cls=0x020000)             # a virtual function reads ffff
        os.symlink("../0000:05:00.0", os.path.join(d, "physfn"))
        function(root, "0002:01:00.0", (0x1DE4, 0x0001, 0x0000), region=0x1F00410000, cls=0x020000,
                 live=config(0x1DE4, 0x0001, 0x0000, bar0=0x410000))                                    # the Raspberry Pi's RP1, read 2026-12-05
        assert decide(root, "u250")[0] == []


def test_a_64_bit_region_above_4_gb_agrees_with_its_record():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "devices")
        os.makedirs(root)
        function(root, "0000:05:00.0", (0x15B3, 0x1017, 0x0001), region=0x38000000000, cls=0x020000, mem64=True)
        function(root, "0000:06:00.0", (0x15B3, 0x1017, 0x0001), region=0x1000, cls=0x020000,
                 live=config(0x15B3, 0x1017, 0x0001, bar0=0x1001))                                      # an I/O region
        assert decide(root, "u250")[0] == []


def test_the_command_line_prints_what_program_sh_reads():
    import subprocess
    with tempfile.TemporaryDirectory() as tmp:
        root = tree(tmp)
        function(root, "0000:42:00.0", (0x10EE, 0xA710, 0x0001), driver="xdma")
        function(root, "0000:61:00.0", (0x1C9D, 0x0103, 0x0000), live=config(0x10EE, 0xA710, 0x0252), cls=0x070000)
        here = os.path.dirname(os.path.abspath(__file__))
        out = subprocess.run([sys.executable, os.path.join(here, "pci_stale.py"), "--card", "u250", "--sysfs", root],
                             capture_output=True, text=True, check=True).stdout.splitlines()
        assert len(out) == 1 and out[0].startswith("remove 0000:61:00.0 the record says 1c9d:0103"), out


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            print(f"PASS {name}")
            n += 1
    print(f"{n} tests passed")
