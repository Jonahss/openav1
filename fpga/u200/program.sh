#!/usr/bin/env bash
# Program an Alveo card over its JTAG (the micro-USB on the bracket) from the host it sits in, then make the host
# see the new PCIe function without a reboot:
#   fpga/u200/program.sh [--card u200|u250] [--dry-run] <sys_wrapper.bit> [hw_server url, default localhost:3121]
# The card (default u200) is found by NAME, never by position: on JTAG the device Vivado names after the card's part
# (xcu250*), on whichever cable it is; on PCIe the function with the card's subsystem id (cards.txt, card.sh). A second
# card in the machine is not touched: its device is not programmed and its PCIe function is not removed.
# A bitstream under an image directory of another card (~/openav1-synth/u200-... for --card u250) is refused.
# Needs Vivado (or Vivado Lab) on PATH and a running hw_server (`hw_server -s tcp::3121 &`). After programming,
# the card's PCIe function that was enumerated before (if any) is removed and the bus rescanned (root); if the card was not
# enumerated at boot (slot empty of config at power-up: no bitstream in flash), a rescan alone finds it only if the
# root port trained the link, which needs the bitstream present at power-up or a warm reboot: `fpga/u200/program.sh`
# then `sudo reboot` is the dependable day-one path (UG1289: "the host must be rebooted after programming").
# What is removed before the rescan: the functions 10ee:a710 with this card's subsystem ids, and, only when there is
# none of those (a card fresh from its flash: the factory image or a previous owner's), the Xilinx functions that are
# not another card's of cards.txt. Each removal is printed.
# --dry-run: finds the card on JTAG and on PCIe and prints what would be programmed and which functions would be
# removed; programs nothing, removes nothing, needs no root.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
card=u200; dry=0
while [ $# -gt 0 ]; do case "$1" in --card) card=$2; shift 2;; --dry-run) dry=1; shift;; -*) echo "program.sh: unknown option $1" >&2; exit 2;; *) break;; esac; done
bit=${1:?bitstream}; url=${2:-localhost:3121}
part=$("$here/card.sh" "$card" field part); dev=${part%%-*}
[ -f "$bit" ] || { echo "program.sh: no bitstream $bit" >&2; exit 1; }
for other in $(grep -v '^#' "$here/cards.txt" | cut -d' ' -f1); do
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
if {$dry} { puts "WOULD PROGRAM \$dev on [file tail \$found] with $bit"; close_hw_target; disconnect_hw_server; close_hw_manager; exit }
set_property PROGRAM.FILE {$bit} \$dev
program_hw_devices \$dev
puts "PROGRAMMED [get_property PROGRAM.FILE \$dev]"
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
# PCIe: drop the card's stale function and rescan
mine=" $("$here/card.sh" "$card" field decoder) $("$here/card.sh" "$card" field memtest) "
others=" "; for other in $(grep -v '^#' "$here/cards.txt" | cut -d' ' -f1); do
    [ "$other" = "$card" ] || others="$others$("$here/card.sh" "$other" field decoder) $("$here/card.sh" "$other" field memtest) "
done
own=""; unknown=""
for d in /sys/bus/pci/devices/*; do
    [ "$(cat "$d/vendor" 2>/dev/null)" = "0x10ee" ] || continue
    s=$(cat "$d/subsystem_device"); s=${s#0x}
    if [ "$(cat "$d/device")" = 0xa710 ] && [ "${mine/ $s /}" != "$mine" ]; then own="$own $d"
    elif [ "$(cat "$d/device")" = 0xa710 ] && [ "${others/ $s /}" != "$others" ]; then echo "leaving $(basename "$d") (a710 subsystem $s: another card)"
    else unknown="$unknown $d"; fi
done
[ -n "$own" ] || { own=$unknown; [ -z "$unknown" ] || echo "no function with the $card's subsystem ids: taking the Xilinx function(s) that are no other card's"; }
for d in $own; do
    if [ $dry = 1 ]; then echo "would remove $(basename "$d") ($(cat "$d/device") subsystem $(cat "$d/subsystem_device")), then rescan"; continue; fi
    echo "removing $(basename "$d") ($(cat "$d/device") subsystem $(cat "$d/subsystem_device"))"; echo 1 | sudo tee "$d/remove" >/dev/null
done
[ $dry = 0 ] || exit 0
sleep 1
echo 1 | sudo tee /sys/bus/pci/rescan >/dev/null
sleep 1
# bind the XDMA driver to the new function (its ID table lacks a710; the udev rule does the same on the add event):
# /usr/local/sbin/openav1-xdma-bind.sh on atium (modprobe, new_id, bind, chmod), allowed without a password
[ -x /usr/local/sbin/openav1-xdma-bind.sh ] && sudo /usr/local/sbin/openav1-xdma-bind.sh
if n=$("$here/card.sh" "$card" xdma 2>/dev/null); then echo "xdma bound: /dev/xdma${n}_user ($card, $("$here/card.sh" "$card" design) image at $("$here/card.sh" "$card" pci))"
else echo "no xdma device for the $card: $("$here/card.sh" "$card" xdma 2>&1 || true)"; fi
lspci -d 10ee: -vv 2>/dev/null | grep -E "^[0-9a-f]|LnkSta:|Region 0" || echo "no Xilinx PCIe function visible (reboot the host with the card programmed)"
