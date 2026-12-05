#!/usr/bin/env python3
"""Which PCIe records must go before a rescan after an Alveo card was programmed over JTAG.

    pci_stale.py --card u250 [--sysfs /sys/bus/pci/devices] [--cards fpga/u200/cards.txt]

Prints one line a function it has something to say about, and nothing else:
    remove <address> <why>      program.sh removes the record (echo 1 > .../remove), then rescans
    leave <address> <why>       something is odd about it and it is NOT removed
Reads only (vendor, device, subsystem_device, class, resource, the driver link and the first 64 bytes of config);
writes nothing, needs no root.

The kernel does not notice an FPGA being reconfigured: the record of the function that was in the slot stays, and a
rescan does not look behind a record it already has. On 2026-12-05 the U250 came up from its flash as 1c9d:0103 (the
previous owner's image) at 0000:61:00.0; after our test image was programmed that record was still there, the rescan
found nothing, and only removing it by hand let 10ee:a710 appear. program.sh until then looked for Xilinx's vendor id.

What is removed is found without knowing what the slot held, from the difference between the RECORD (what the kernel
read when it enumerated the function: the vendor, device, subsystem_device and resource files) and what the function's
CONFIGURATION SPACE answers now (the config file, read from the device each time):
  1. the card's own functions: record 10ee:a710 with one of this card's subsystem ids (cards.txt). The card was just
     programmed, so that record is of the image before, whatever it answers.
  2. a function with no driver, or the xdma driver, whose record and configuration space disagree:
       - the configuration space does not answer (reads all ones, or cannot be read): the link is down;
       - it answers with another vendor, device or subsystem id than the record has: a different design sits there;
       - its first base address register reads unassigned (address 0) where the record has a region: the function
         was reset (a newly configured design starts with empty registers; the kernel had written the old one's).
         Only "unassigned" counts, not "another address": the record holds the processor's address of the region
         and the register the bus's, and they differ on machines that translate (the Raspberry Pi's RP1 reads
         0x410000 against a record of 0x1f00410000, working).
     Such a record describes nothing that exists any more, whichever slot it is in: removing it loses nothing.
What is never removed:
  - a function whose record carries ANOTHER card's subsystem id (cards.txt), even when it disagrees: that card is
    somebody else's business ("leave", printed);
  - a function with any other driver bound (nvme, a display driver, a network driver): a disagreement there is printed
    ("leave") and nothing is done;
  - bridges and ports (class 0x0604, or a header that is not type 0): never looked at;
  - virtual functions (a physfn link): their configuration space reads all ones for the vendor by design;
  - a function whose record and configuration space agree: every working device, whatever its vendor, with or without
    a driver. The other card running its factory image or anybody's image is such a function.
NOT SEEN ON A CARD when written (2026-12-05): that the config file of a record whose device was reconfigured reads as
described is how PCI works, not something read on atium; fpga/u200/test_pci_stale.py runs on stand-in trees."""
import argparse
import os
import sys

XILINX, OURS = 0x10EE, 0xA710


def cards(path):
    """{card: (decoder subsystem id, memtest subsystem id)} of cards.txt."""
    out = {}
    for line in open(path):
        f = line.split()
        if f and not line.startswith("#"):
            out[f[0]] = (int(f[4], 16), int(f[5], 16))
    return out


def attr(d, name):
    try:
        return int(open(os.path.join(d, name)).read().strip(), 16)
    except (OSError, ValueError):
        return None


def record_bar0(d):
    """The start of the function's first region as the kernel recorded it (0: none assigned)."""
    try:
        return int(open(os.path.join(d, "resource")).readline().split()[0], 16)
    except (OSError, ValueError, IndexError):
        return 0


def live(d):
    """The first 64 bytes of the configuration space as the device answers now; None when it cannot be read."""
    try:
        with open(os.path.join(d, "config"), "rb") as f:
            b = f.read(64)
    except OSError:
        return None
    return b if len(b) == 64 else None


def le(b, off, n):
    return int.from_bytes(b[off:off + n], "little")


def disagreement(d):
    """Why the record and the configuration space of function d disagree, or None."""
    rec = (attr(d, "vendor"), attr(d, "device"), attr(d, "subsystem_device"))
    said = f"the record says {rec[0]:04x}:{rec[1]:04x} subsystem {rec[2]:04x}"
    b = live(d)
    if b is None:
        return f"its configuration space cannot be read ({said})"
    now = (le(b, 0, 2), le(b, 2, 2), le(b, 0x2E, 2))
    if now[0] == 0xFFFF:
        return f"its configuration space does not answer (reads all ones: the link is down; {said})"
    if b[0x0E] & 0x7F != 0:
        return None                     # not an endpoint's header: not ours to judge
    if now != rec:
        return f"{said}, the configuration space now answers {now[0]:04x}:{now[1]:04x} subsystem {now[2]:04x}"
    want = record_bar0(d)
    if want:
        bar = le(b, 0x10, 4)
        have = bar & ~0x3 if bar & 1 else bar & ~0xF
        if not bar & 1 and bar >> 1 & 3 == 2:
            have |= le(b, 0x14, 4) << 32
        if have == 0:
            return f"its first base address register reads unassigned where the record has a region at 0x{want:x}: the function was reset ({said})"
    return None


def decide(sysfs, card, table):
    """[(verb, address, why)] for the functions under sysfs, in address order."""
    mine = table[card]
    others = {s: c for c, ids in table.items() if c != card for s in ids}
    out = []
    for name in sorted(os.listdir(sysfs)):
        d = os.path.join(sysfs, name)
        vendor, device, sub, cls = attr(d, "vendor"), attr(d, "device"), attr(d, "subsystem_device"), attr(d, "class")
        if vendor is None or device is None or sub is None:
            continue
        if (cls is not None and cls >> 8 == 0x0604) or os.path.lexists(os.path.join(d, "physfn")):
            continue
        ours = vendor == XILINX and device == OURS
        if ours and sub in others:
            why = disagreement(d)
            if why:
                out.append(("leave", name, f"the {others[sub]}'s function (subsystem {sub:04x}), not the {card}'s, though {why}"))
            continue
        if ours and sub in mine:
            out.append(("remove", name, f"the {card}'s function before this programming (10ee:a710 subsystem {sub:04x})"))
            continue
        why = disagreement(d)
        if not why:
            continue
        drv = os.path.basename(os.path.realpath(os.path.join(d, "driver"))) if os.path.exists(os.path.join(d, "driver")) else None
        if drv not in (None, "xdma"):
            out.append(("leave", name, f"driver {drv} is bound to it, though {why}"))
            continue
        out.append(("remove", name, why))
    return out


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--card", required=True)
    ap.add_argument("--sysfs", default="/sys/bus/pci/devices")
    ap.add_argument("--cards", default=os.path.join(here, "cards.txt"))
    a = ap.parse_args()
    table = cards(a.cards)
    if a.card not in table:
        sys.exit(f"pci_stale: no card {a.card} in {a.cards}")
    for verb, addr, why in decide(a.sysfs, a.card, table):
        print(verb, addr, why)


if __name__ == "__main__":
    main()
