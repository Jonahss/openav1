#!/usr/bin/env bash
# The FPGA temperature and supply rails of the Alveo cards on JTAG, read from each device's system monitor
# (non-intrusive: the design keeps running):
#   fpga/u200/temp.sh [--card u200|u250] [--id] [-n COUNT] [-s SECONDS] [--stop-file FILE] [--hold-file FILE] [hw_server url, default localhost:3121]
# One line a card a reading: "<time> <cable> <device> temp <C> max <C> vccint <V> vccaux <V> vccbram <V>". -n 1 by
# default; -n 0 reads until killed (the watch for a passive card's first hours under load). A passive card has no fan
# of its own: its satellite controller turns it off when the FPGA gets too hot, so this is watched, not assumed.
# --card: that card alone, found on whichever cable it is by its device name (xcu250*: Vivado names a device from its
# IDCODE), and no reading of it is an error. Without --card: every xcu* device on every cable.
# --id: before the readings, a line a device "ID <cable> <device> idcode <hex> dna <SLR0 hex> [<SLR1 hex> ...] done <0|1>"
# (the IDCODE as the chain returns it, revision in the top digit; the DNA is the device's serial number, one an SLR).
# --stop-file FILE: the readings end when FILE exists (looked at before each one): how a long watch is ended without
# killing a Vivado that holds the JTAG cable (bin/card_arrival.sh soak).
# --hold-file FILE: while FILE exists no reading is made and no JTAG target is opened (looked at before each one): a
# programming run next to a long watch has the cable to itself (bin/card_arrival.sh makes the file while one runs).
# Needs Vivado (or Vivado Lab) on PATH and a running hw_server.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
n=1; s=10; card=; id=0; stop=; hold=
while [ $# -gt 0 ]; do case "$1" in -n) n=$2; shift 2;; -s) s=$2; shift 2;; --card) card=$2; shift 2;; --id) id=1; shift;; --stop-file) stop=$2; shift 2;; --hold-file) hold=$2; shift 2;; -*) echo "temp.sh: unknown option $1" >&2; exit 2;; *) break;; esac; done
url=${1:-localhost:3121}
pat='xcu*'; if [ -n "$card" ]; then part=$("$here/card.sh" "$card" field part); pat="${part%%-*}*"; fi
tcl=$(mktemp)
cat > "$tcl" <<TCL
open_hw_manager
connect_hw_server -url $url
after 2000
refresh_hw_server
set seen 0
for {set i 0} {$n == 0 || \$i < $n} {incr i} {
    if {\$i > 0} { after [expr {$s * 1000}] }
    if {{$stop} ne "" && [file exists {$stop}]} break
    if {{$hold} ne "" && [file exists {$hold}]} continue
    foreach t [get_hw_targets] {
        if {[catch {open_hw_target \$t} e]} { puts "TEMP [clock format [clock seconds] -format %H:%M:%S] \$t: cannot open (\$e)"; continue }
        foreach d [get_hw_devices -quiet $pat] {
            if {$id && \$i == 0} {
                set dna {}
                foreach p [lsort [list_property \$d REGISTER.DNA.*]] { lappend dna [get_property \$p \$d] }
                puts "TEMP ID [file tail \$t] \$d idcode [get_property IDCODE_HEX \$d] dna [join \$dna { }] done [get_property REGISTER.IR.BIT05_DONE \$d]"
            }
            set m [get_hw_sysmons -quiet -of_objects \$d]
            if {\$m eq ""} { puts "TEMP [clock format [clock seconds] -format %H:%M:%S] [file tail \$t] \$d: no system monitor"; continue }
            refresh_hw_sysmon \$m
            puts [format "TEMP %s %s %s temp %s max %s vccint %s vccaux %s vccbram %s" [clock format [clock seconds] -format %H:%M:%S] [file tail \$t] \$d \
                [get_property TEMPERATURE \$m] [get_property MAX_TEMPERATURE \$m] [get_property VCCINT \$m] [get_property VCCAUX \$m] [get_property VCCBRAM \$m]]
            incr seen
        }
        close_hw_target \$t
    }
}
set all {}
foreach t [get_hw_targets -quiet] { lappend all [file tail \$t] }
disconnect_hw_server
close_hw_manager
if {\$seen == 0} { puts "TEMP no reading of $pat: cables \$all"; exit 1 }
exit
TCL
rc=0
vivado -mode batch -nojournal -nolog -source "$tcl" | grep --line-buffered -E "^TEMP|ERROR" | sed -u 's/^TEMP //' || rc=$?
rm -f "$tcl"
exit $rc
