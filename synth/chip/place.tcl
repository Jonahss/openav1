# Placement of one module's repaired netlist (bin/chip_synth.sh --place, nangate45 only), to measure how much the
# pre-layout clock moves once wires exist: floorplan at 50 % utilisation, pins on the edge, global and detailed
# placement, wire parasitics estimated from the placement (metal3 signal, metal5 clock: OpenROAD-flow-scripts'
# nangate45 choice), then the resizer's repair as a real flow runs it after placement. Ideal clock (no tree). Writes
# place_summary.txt. Environment as repair.tcl, plus PL_SITE, PL_NETLIST.
read_lef $::env(RP_TECH_LEF)
foreach l $::env(RP_LEFS) { read_lef $l }
foreach l $::env(RP_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF -resistance kOhm -distance um
read_verilog $::env(PL_NETLIST)
link_design $::env(RP_TOP)
set p $::env(RP_PERIOD)
create_clock -name clk -period $p [get_ports clk]
# ideal clocks reach every flip-flop with this transition (a clock tree's leaf slew), not with the slew of one
# input port driving all of them: on the decoder that put the setup lookup off the table (-2.0e37 ns, 2026-12-05)
set_clock_transition $::env(RP_CLK_SLEW) [all_clocks]
set ins [list]
foreach port [all_inputs] { set n [get_full_name $port]; if {$n ne "clk"} { lappend ins $port } }
set_input_delay 0 -clock clk $ins
set_output_delay 0 -clock clk [all_outputs]
set_dont_use $::env(RP_DONT_USE)
set_max_fanout 16 [current_design]
set_wire_rc -signal -layer metal3
set_wire_rc -clock -layer metal5
set f [open $::env(RP_OUT)/place_summary.txt w]
proc r2r {} { set p [lindex [find_timing_paths -from [all_registers -edge_triggered -clock_pins] -to [all_registers -edge_triggered -data_pins] -group_path_count 1] 0]; return [get_property $p slack] }
puts $f "unplaced (pin loads only): wns_ns [sta::format_time [sta::worst_slack_cmd max] 3] reg2reg_slack_ns [r2r]"
initialize_floorplan -utilization 50 -aspect_ratio 1 -core_space 2 -site $::env(PL_SITE)
make_tracks
place_pins -hor_layers metal3 -ver_layers metal2
global_placement -density 0.6
detailed_placement
estimate_parasitics -placement
puts $f "placed, before repair: wns_ns [sta::format_time [sta::worst_slack_cmd max] 3] reg2reg_slack_ns [r2r]"
repair_design
repair_timing -setup -repair_tns 0
detailed_placement
estimate_parasitics -placement
puts $f "placed, after repair_design + repair_timing: wns_ns [sta::format_time [sta::worst_slack_cmd max] 3] reg2reg_slack_ns [r2r] core_area_um2 [format %.0f [expr {[rsz::design_area] * 1e12}]]"
close $f
