#!/usr/bin/env bash
# Program an Alveo card over its JTAG (the micro-USB on the bracket) from the host it sits in, then make the host
# see the new PCIe function without a reboot:
#   fpga/u200/program.sh [--card u200|u250] [--dry-run] <sys_wrapper.bit> [hw_server url, default localhost:3121]
#   fpga/u200/program.sh [--card u200|u250] [--dry-run] --cool [hw_server url]
# The card (default u200) is found by NAME, never by position: on JTAG the device Vivado names after the card's part
# (xcu250*), on whichever cable it is; on PCIe the function with the card's subsystem id (cards.txt, card.sh). A second
# card in the machine is not touched: its device is not programmed and its PCIe function is not removed.
# A bitstream under an image directory of another card (~/openav1-synth/u200-... for --card u250) is refused.
# Needs Vivado (or Vivado Lab) on PATH and a running hw_server (`hw_server -s tcp::3121 &`). After programming,
# the card's PCIe function that was enumerated before (if any) is removed and the bus rescanned (root); if the card was not
# enumerated at boot (slot empty of config at power-up: no bitstream in flash), a rescan alone finds it only if the
# root port trained the link, which needs the bitstream present at power-up or a warm reboot: `fpga/u200/program.sh`
# then `sudo reboot` is the dependable day-one path (UG1289: "the host must be rebooted after programming").
# What is removed before the rescan (pci_stale.py, which says why at length): the functions 10ee:a710 with this
# card's subsystem ids, and every function without a driver of its own whose record no longer matches what its
# configuration space answers (a card fresh from its flash, whatever vendor's image that was: on 2026-12-05 the
# previous owner's 1c9d:0103 stayed in the U250's slot and hid our image from the rescan). Each removal is printed.
# --cool: instead of a bitstream, Vivado's own flash-access helper image for the card's configuration flash (cards.txt)
# is loaded: a near-empty design with no PCIe, the card's lowest-power state short of power-off. The U250 with no fans
# rested at 42 C under it and fell from 54 C within a minute (2026-12-05), where it climbs about 2 C a minute under
# any real image. The FLASH IS NOT WRITTEN OR READ: the helper is only loaded. The card then has no PCIe function
# (its record is removed); program.sh <bitstream> brings an image back.
# --dry-run: finds the card on JTAG and on PCIe and prints what would be programmed and which functions would be
# removed as things stand BEFORE programming (a record that only goes stale by the programming is not among them);
# programs nothing, removes nothing, needs no root.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
card=u200; dry=0; cool=0
while [ $# -gt 0 ]; do case "$1" in --card) card=$2; shift 2;; --dry-run) dry=1; shift;; --cool) cool=1; shift;; -*) echo "program.sh: unknown option $1" >&2; exit 2;; *) break;; esac; done
if [ $cool = 1 ]; then bit=""; url=${1:-localhost:3121}; else bit=${1:?bitstream (or --cool)}; url=${2:-localhost:3121}; fi
part=$("$here/card.sh" "$card" field part); dev=${part%%-*}; flash=$("$here/card.sh" "$card" field flash)
[ $cool = 1 ] || [ -f "$bit" ] || { echo "program.sh: no bitstream $bit" >&2; exit 1; }
if [ $cool = 1 ] && { [ -z "$flash" ] || [ "$flash" = - ]; }; then echo "program.sh: no flash part for the $card in cards.txt" >&2; exit 1; fi
[ $cool = 1 ] || for other in $(grep -v '^#' "$here/cards.txt" | cut -d' ' -f1); do
    [ "$other" = "$card" ] && continue
    case "$(readlink -f "$bit")" in */openav1-synth/$other-*) echo "program.sh: $bit is an image for the $other, not the $card" >&2; exit 1;; esac
done
tcl=$(mktemp)
cat > "$tcl" <<TCL
open_hw_manager
connect_hw_server -url $url
after 2000
refresh_hw_server
set found {}
foreach t [get_hw_targets] {
    if {[catch {open_hw_target \$t} e]} { puts "cannot open \$t: \$e"; continue }
    set d [get_hw_devices -quiet $dev*]
    if {[llength \$d] == 1 && \$found eq ""} { set found \$t } elseif {[llength \$d] >= 1} { puts "more than one $dev on JTAG (\$found, \$t): not programming"; exit 1 }
    close_hw_target \$t
}
if {\$found eq ""} { puts "no $dev on the JTAG chain: cables [get_hw_targets -quiet]"; exit 1 }
open_hw_target \$found
set dev [get_hw_devices $dev*]
current_hw_device \$dev
if {$dry} { puts "WOULD PROGRAM \$dev on [file tail \$found] with [expr {$cool ? {the flash-access helper for $flash} : {$bit}}]"; close_hw_target; disconnect_hw_server; close_hw_manager; exit }
if {$cool} {
    # the helper Vivado would load before reading or writing the flash; nothing here reads or writes the flash
    set cfg [lindex [get_cfgmem_parts {$flash}] 0]
    if {\$cfg eq ""} { puts "ERROR no cfgmem part $flash in this Vivado"; exit 1 }
    create_hw_cfgmem -hw_device \$dev \$cfg
    create_hw_bitstream -hw_device \$dev [get_property PROGRAM.HW_CFGMEM_BITFILE \$dev]
    program_hw_devices \$dev
    puts "PROGRAMMED the flash-access helper [get_property PROGRAM.HW_CFGMEM_BITFILE \$dev]"
} else {
    set_property PROGRAM.FILE {$bit} \$dev
    program_hw_devices \$dev
    puts "PROGRAMMED [get_property PROGRAM.FILE \$dev]"
}
# end the session before exit. Vivado's cs_server normally leaves by itself 20 s after its client; on 2026-11-18 one
# stayed and spun a core for 16 hours after a programming run (cause not established)
close_hw_target
disconnect_hw_server
close_hw_manager
exit
TCL
# (Vivado echoes each line of the script before running it, with "# " in front: those are not results)
log=$(vivado -mode batch -nojournal -nolog -source "$tcl" | grep -v "^#" | grep -E "PROGRAMMED|WOULD PROGRAM|ERROR|no $dev|more than one|cannot open" || true)
rm -f "$tcl"
echo "$log"
# not programmed: the PCIe side is left as it is (until 2026-12-03 the function was removed and the bus rescanned whatever happened)
case "$log" in *PROGRAMMED*) ;; *"WOULD PROGRAM"*) ;; *) echo "program.sh: the $card was not programmed" >&2; exit 1;; esac
# PCIe: drop the records that describe what is no longer there, then rescan. Which ones: pci_stale.py (the card's own
# function before this run, and any driverless function whose record and configuration space disagree; never another
# card's, never a device with a driver of its own)
stale=$(python3 "$here/pci_stale.py" --card "$card") || { echo "program.sh: pci_stale.py failed: nothing removed, no rescan" >&2; exit 1; }
while read -r verb addr why; do
    [ -n "$verb" ] || continue
    if [ "$verb" != remove ]; then echo "leaving $addr ($why)"
    elif [ $dry = 1 ]; then echo "would remove $addr ($why), then rescan"
    else echo "removing $addr ($why)"; echo 1 | sudo tee "/sys/bus/pci/devices/$addr/remove" >/dev/null; fi
done <<< "$stale"
[ $dry = 0 ] || exit 0
sleep 1
echo 1 | sudo tee /sys/bus/pci/rescan >/dev/null
sleep 1
# bind the XDMA driver to the new function (its ID table lacks a710; the udev rule does the same on the add event):
# /usr/local/sbin/openav1-xdma-bind.sh on atium (modprobe, new_id, bind, chmod), allowed without a password
if [ $cool = 1 ]; then echo "the $card carries the flash-access helper: no PCIe function until an image is programmed"; exit 0; fi
[ -x /usr/local/sbin/openav1-xdma-bind.sh ] && sudo /usr/local/sbin/openav1-xdma-bind.sh
if n=$("$here/card.sh" "$card" xdma 2>/dev/null); then echo "xdma bound: /dev/xdma${n}_user ($card, $("$here/card.sh" "$card" design) image at $("$here/card.sh" "$card" pci))"
else echo "no xdma device for the $card: $("$here/card.sh" "$card" xdma 2>&1 || true)"; fi
lspci -d 10ee: -vv 2>/dev/null | grep -E "^[0-9a-f]|LnkSta:|Region 0" || echo "no Xilinx PCIe function visible (reboot the host with the card programmed)"
