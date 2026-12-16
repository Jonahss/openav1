# OpenROAD over the chip netlist, before any placement (bin/chip_synth.sh, in the LibreLane container): fanout and
# slew repair (buffering) and then setup repair (gate sizing, buffering) at the target clock, with pin loads only,
# so that the timer sees what a synthesis tool's own buffering and sizing would give and not ABC's unbuffered
# flip-flop outputs. Environment: RP_TECH_LEF, RP_LEFS, RP_LIBS, RP_NETLIST, RP_TOP, RP_PERIOD (ns), RP_DONT_USE,
# RP_OUT, RP_TIMING (1: also repair_timing).
read_lef $::env(RP_TECH_LEF)
foreach l $::env(RP_LEFS) { read_lef $l }
foreach l $::env(RP_LIBS) { read_liberty $l }
# commands in ns / pF / kohm / um whatever the libraries' own units (asap7's are ps and fF)
set_cmd_units -time ns -capacitance pF -resistance kOhm -distance um
read_verilog $::env(RP_NETLIST)
link_design $::env(RP_TOP)
set p $::env(RP_PERIOD)
create_clock -name clk -period $p [get_ports clk]
if {[llength [get_ports -quiet clk2x]] > 0} { create_clock -name clk2x -period [expr {$p / 2.0}] [get_ports clk2x] }
# ideal clocks reach every flip-flop with this transition (a clock tree's leaf slew), not with the slew of one
# input port driving all of them: on the decoder that put the setup lookup off the table (-2.0e37 ns, 2026-12-05)
set_clock_transition $::env(RP_CLK_SLEW) [all_clocks]
set ins [list]
foreach port [all_inputs] { set n [get_full_name $port]; if {$n ne "clk" && $n ne "clk2x"} { lappend ins $port } }
set_input_delay 0 -clock clk $ins
set_output_delay 0 -clock clk [all_outputs]
source [file join [file dirname [info script]] tag_guard.tcl]
tag_guard $::env(RP_TOP) $p $ins
set_dont_use $::env(RP_DONT_USE)
set_max_fanout 16 [current_design]
# the resizer insists on a wire resistance; with no placement every wire is of length 0, so these figures (about
# nangate45's metal3 per micron) only satisfy it
set_wire_rc -signal -resistance 0.0036 -capacitance 0.00008
set_wire_rc -clock -resistance 0.0036 -capacitance 0.00008
set out $::env(RP_OUT)
set f [open $out/repair_summary.txt w]
proc line {f what} { puts $f "$what: wns_ns [sta::format_time [sta::worst_slack_cmd max] 3] cells [llength [get_cells -hierarchical *]] area_um2 [format %.1f [expr {[rsz::design_area] * 1e12}]]"; flush $f }
line $f synth
tag_guard_check $::env(RP_TOP)
# unplaced, plain repair_design can size but not buffer (1,141 fanout violations left on the decoder, an OA21 driving
# 1,296 flip-flops timed at 5.2 ns in ASAP7): -pre_placement buffers by gain (logical effort) without locations
repair_design -pre_placement -buffer_gain 4.0
line $f repair_design
write_verilog $out/netlist_rd.v
if {$::env(RP_TIMING) eq "1"} {
    repair_timing -setup -repair_tns 0
    line $f repair_timing
    write_verilog $out/netlist_rt.v
}
close $f
