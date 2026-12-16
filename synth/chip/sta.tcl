# OpenSTA over the chip netlist (bin/chip_synth.sh runs it in the LibreLane container, which carries OpenSTA).
# Environment: STA_LIBS (liberty files, space separated), STA_NETLIST, STA_TOP, STA_PERIOD (ns, the clk period),
# STA_WLM (a wire-load model of the library, or empty), STA_OUT (directory for the reports).
# Ideal clocks (no skew, no clock-tree delay), every input arriving at the clock edge, every output due at the next:
# the pre-layout view. Reported twice: gate delays with pin loads only (no wires: the optimistic bound), then, when
# the library has one, with its wire-load model (files *_wlm.txt). clk2x (the frame memory's double-pumped clock on
# the FPGA) is half the clk period when the design has it; clk <-> clk2x paths are analysed at the clk2x period (no
# multicycle exception) and fall in their own path groups.
foreach l $::env(STA_LIBS) { read_liberty $l }
# commands and reports in ns whatever the libraries' own unit (asap7's is ps)
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST)
link_design $::env(STA_TOP)
set p $::env(STA_PERIOD)
create_clock -name clk -period $p [get_ports clk]
set has2x [expr {[llength [get_ports -quiet clk2x]] > 0}]
if {$has2x} { create_clock -name clk2x -period [expr {$p / 2.0}] [get_ports clk2x] }
# ideal clocks reach every flip-flop with this transition (a clock tree's leaf slew), not with the slew of one
# input port driving all of them: on the decoder that put the setup lookup off the table (-2.0e37 ns, 2026-12-05)
set_clock_transition $::env(STA_CLK_SLEW) [all_clocks]
set ins [list]
foreach port [all_inputs] {
    set n [get_full_name $port]
    if {$n ne "clk" && $n ne "clk2x"} { lappend ins $port }
}
set_input_delay 0 -clock clk $ins
set_output_delay 0 -clock clk [all_outputs]
source [file join [file dirname [info script]] tag_guard.tcl]
tag_guard $::env(STA_TOP) $p $ins
set out $::env(STA_OUT)
proc reports {out sfx} {
    # the ten worst paths of each clock group, in full (cells, fanout, delays)
    report_checks -path_delay max -group_path_count 10 -endpoint_path_count 1 -fields {fanout} -digits 3 > $out/sta_paths$sfx.txt
    # the worst path of every endpoint: slack per endpoint (tools/chip_figures.py's block census parses this)
    report_checks -path_delay max -group_path_count 1000000 -endpoint_path_count 1 -format end -digits 3 > $out/sta_ends$sfx.txt
    # flip-flop to flip-flop only (no ports; the macros are not sequential cells in macros.lib): the figure for one module synthesised as a top,
    # whose ports would be registers or other logic in the decoder
    report_checks -path_delay max -from [all_registers -edge_triggered -clock_pins] -to [all_registers -edge_triggered -data_pins] -group_path_count 1 -fields {fanout} -digits 3 > $out/sta_reg2reg$sfx.txt
    set f [open $out/sta_summary$sfx.txt w]
    puts $f "wns_ns [sta::format_time [sta::worst_slack_cmd max] 3]"
    puts $f "tns_ns [sta::format_time [sta::total_negative_slack_cmd max] 3]"
    close $f
}
reports $out ""
tag_guard_check $::env(STA_TOP)
if {$::env(STA_WLM) ne ""} {
    set_wire_load_mode top
    set_wire_load_model -name $::env(STA_WLM)
    reports $out _wlm
}
