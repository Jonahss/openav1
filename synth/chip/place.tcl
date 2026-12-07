# Placement of one module's repaired netlist (bin/chip_synth.sh --place, nangate45 only), to measure how much the
# pre-layout clock moves once wires exist (docs/chip-layout.md): floorplan at 50 % utilisation, pins on the edge,
# global and detailed placement, wire parasitics estimated from the placement (metal3 signal, metal5 clock:
# OpenROAD-flow-scripts' nangate45 choice), then the resizer's repair as a real flow runs it after placement. Ideal
# clock (no tree) up to there. With PL_CTS=1 a clock tree is then built and the clock propagated through it (skew and
# insertion delay are in the figures from that line on), and setup repaired again; with PL_ROUTE=1 the design is
# then globally routed (no detailed routing) and timed with the parasitics of the routes, and repaired once more.
# Not here: power grid, tap cells, fill, real memory macros (each is a 10 x 10 um abstract with all its pins at one
# point, placed like a large cell; or, with PL_MACROS, an abstract of an assumed size), hold repair, detailed routing, extraction, variation margins.
# Writes place_summary.txt (one line a stage), place_path_<stage>.txt (the worst internal path, in full) and
# place_resources.txt (run time and peak memory up to each stage).
# Environment as repair.tcl, plus PL_SITE, PL_NETLIST, PL_CTS, PL_ROUTE, PL_RETARGET and PL_RAW (see below), PL_TD, PL_MACROS (1: the
# macro LEF has sized abstracts, bin/chip_synth.sh --macro-um2).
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
# Wire resistance and capacitance per micron of each layer: OpenROAD-flow-scripts' nangate45 setRC.tcl (master,
# read 2026-12-06; there in kOhm and fF, here in the command units kOhm and pF). Without it OpenROAD derives them
# from the technology LEF, which gives metal3 0.052 fF/um against 0.104 here: half the wire load.
foreach {layer r c} {metal1 5.4286e-03 7.41819e-02  metal2 3.57167e-03 8.33611e-02  metal3 3.57147e-03 1.03981e-01
                     metal4 1.50001e-03 1.19150e-01  metal5 1.50000e-03 1.09256e-01  metal6 1.50000e-03 1.14168e-01
                     metal7 1.87501e-04 1.17491e-01  metal8 1.87501e-04 9.45346e-02  metal9 3.74996e-05 1.06091e-01
                     metal10 3.75000e-05 7.37095e-01} {
    set_layer_rc -layer $layer -resistance $r -capacitance [expr {$c * 1e-3}]
}
set_wire_rc -signal -layer metal3
set_wire_rc -clock -layer metal5
set out $::env(RP_OUT)
set f [open $out/place_summary.txt w]
# The internal paths: neither end at a port (a module's ports are registers or logic of its neighbours in the
# decoder, and a port's place on the die edge is this run's, not the decoder's). Flip-flops and memory macros at
# both ends; reg2reg is the flip-flop to flip-flop part of it (the macros are not sequential cells in macros.lib).
set mck [list]; set mdin [list]
foreach c [concat [get_cells -quiet -filter "ref_name =~ csram_*" *] [get_cells -quiet -filter "ref_name =~ crom_*" *]] {
    foreach pin [get_pins -of_objects $c] {
        if {[get_property $pin direction] ne "input"} { continue }
        if {[string match *_CLK [get_property $pin lib_pin_name]]} { lappend mck $pin } else { lappend mdin $pin }
    }
}
set srcs [concat [all_registers -edge_triggered -clock_pins] $mck]
set dsts [concat [all_registers -edge_triggered -data_pins] $mdin]
proc r2r {} { set p [lindex [find_timing_paths -from [all_registers -edge_triggered -clock_pins] -to [all_registers -edge_triggered -data_pins] -group_path_count 1] 0]; return [get_property $p slack] }
proc internal {} { set p [lindex [find_timing_paths -from $::srcs -to $::dsts -group_path_count 1] 0]; return [get_property $p slack] }
proc hold_r2r {} { set p [lindex [find_timing_paths -path_delay min -from [all_registers -edge_triggered -clock_pins] -to [all_registers -edge_triggered -data_pins] -group_path_count 1] 0]; return [get_property $p slack] }
set t0 [clock seconds]
set rf [open $out/place_resources.txt w]
proc stage {tag what {extra ""}} {
    # run time so far and this process's peak resident memory (docker runs outside ramq's control group)
    set hwm ?; set s [open /proc/self/status]; regexp {VmHWM:\s+(\d+)} [read $s] -> hwm; close $s
    puts $::rf "$tag: elapsed_s [expr {[clock seconds] - $::t0}] peak_rss_kb $hwm instances [llength [[ord::get_db_block] getInsts]]"; flush $::rf
    puts $::f "$what: wns_ns [sta::format_time [sta::worst_slack_cmd max] 3] reg2reg_slack_ns [r2r] internal_slack_ns [internal] period_ns $::p$extra"
    flush $::f
    report_checks -path_delay max -from $::srcs -to $::dsts -group_path_count 1 -fields {fanout input_pins} -digits 3 > $::out/place_path_$tag.txt
}
proc areas {} {
    set r [[ord::get_db_block] getCoreArea]
    set core [expr {[ord::dbu_to_microns [$r dx]] * [ord::dbu_to_microns [$r dy]]}]
    set inst [expr {[rsz::design_area] * 1e12}]
    return " inst_area_um2 [format %.0f $inst] core_um2 [format %.0f $core] utilisation [format %.3f [expr {$inst / $core}]]"
}
puts "place.tcl: [llength $mck] macro clock pins, [llength $mdin] macro inputs"
stage unplaced "unplaced (pin loads only)"
if {$::env(PL_RAW) ne ""} {
    # PL_NETLIST is the synthesis netlist, before any fanout buffering (bin/chip_synth.sh --place-raw T): the clock
    # is T ns, the port paths are out, and all buffering and sizing happens after placement, where a net's buffers
    # can follow its loads. (The pre-placement repair's buffering by gain strings a high-fanout net's loads on a
    # chain of buffers, 15 loads a link, and the placement inherits the chain: docs/chip-layout.md.)
    set p $::env(PL_RAW)
    create_clock -name clk -period $p [get_ports clk]
    set_clock_transition $::env(RP_CLK_SLEW) [all_clocks]
    set_false_path -from $ins
    set_false_path -to [all_outputs]
    set tns {}
} elseif {$::env(PL_RETARGET) ne "0"} {
    # From here on the clock is PL_RETARGET (0.9) x the one the module's worst internal path needs as synthesised,
    # the port paths are out of the analysis, and the setup repair is run once more before placement. At the 1 ns
    # every path misses, repair_timing works on the one worst endpoint, and where that is a port path the internal
    # paths get no repair at all (lr_wiener_v, 2026-12-06: placed 1.383 ns with its internal path untouched, 1.258 ns
    # two repair passes later). At a clock just out of reach it works on every endpoint near the worst, before
    # placement and after it alike, so the two figures are the same effort with and without wires.
    set p [format %.3f [expr {$::env(PL_RETARGET) * ($p - [internal])}]]
    create_clock -name clk -period $p [get_ports clk]
    set_clock_transition $::env(RP_CLK_SLEW) [all_clocks]
    set_false_path -from $ins
    set_false_path -to [all_outputs]
    stage retarget0 "unplaced, retargeted, before repair"
    repair_timing -setup
    stage retarget "unplaced, retargeted, after repair_timing"
    set tns {}
} else {
    set tns {-repair_tns 0}
}
initialize_floorplan -utilization 50 -aspect_ratio 1 -core_space 2 -site $::env(PL_SITE)
make_tracks
place_pins -hor_layers metal3 -ver_layers metal2
if {$::env(PL_MACROS) eq "1" && [llength $mck] > 0} {
    # Sized memory abstracts (bin/chip_synth.sh --macro-um2): packed in rows from the bottom of the core, tallest
    # first, 4 um apart, and fixed there; the cells go in what is left (above them). A floorplan of the simplest
    # kind, not a tuned one: OpenROAD's macro placer (rtl_macro_placer) ends with signal 11 on these flat netlists
    # (coef_rd, 2026-12-06).
    set block [ord::get_db_block]
    set core [$block getCoreArea]
    set ms [list]
    foreach inst [$block getInsts] { set m [$inst getMaster]; if {[$m isBlock]} { lappend ms [list [$m getHeight] [$m getWidth] $inst] } }
    set ms [lsort -decreasing -integer -index 0 $ms]
    set site 380; set row 2800; set gap [expr {21 * $site}]
    set x [$core xMin]; set y [$core yMin]; set rowh 0
    foreach e $ms {
        lassign $e h w inst
        if {$x + $w > [$core xMax] && $x > [$core xMin]} { set x [$core xMin]; set y [expr {$y + (($rowh + 4000 + $row - 1) / $row) * $row}]; set rowh 0 }
        $inst setLocation $x $y
        $inst setPlacementStatus FIRM
        set x [expr {$x + (($w + $gap + $site - 1) / $site) * $site}]
        if {$h > $rowh} { set rowh $h }
    }
    puts "place.tcl: [llength $ms] macros fixed, up to y [ord::dbu_to_microns [expr {$y + $rowh}]] um of core [ord::dbu_to_microns [$core yMin]] .. [ord::dbu_to_microns [$core yMax]] um"
    if {$y + $rowh > [$core yMax]} { error "place.tcl: the macros do not fit in the core" }
    # no cell rows under a macro or within 4 um of one: cells left in the channels between macros could not be
    # legalised (tile_syntax, 2026-12-06: DPL-0036)
    cut_rows -halo_width_x 4 -halo_width_y 4
}
# PL_TD=1 (bin/chip_synth.sh --timing-driven): the placer weights the nets of the worst paths (the resizer buffers
# them virtually between placement rounds), as OpenROAD-flow-scripts does by default
# PL_KEEP: nets the resizer must leave alone (--keep-nets), the way round OpenROAD ending in "[CRITICAL RSZ-2007/2008]
# buffering pin ...: wire step options empty" on a net during timing-driven placement
# "@macros" in the list: every net on a memory's input, for the global placement only
set keepm {}
if {[info exists ::env(PL_KEEP)]} {
    foreach n $::env(PL_KEEP) {
        if {$n eq "@macros"} { set keepm [get_nets -of_objects $mdin]; set_dont_touch $keepm } else { set_dont_touch [get_nets $n] }
    }
}
# PL_TDOPTS: further global_placement options for the timing-driven mode (--timing-driven-opts)
if {$::env(PL_TD) eq "1"} {
    global_placement -density 0.6 -timing_driven {*}[expr {[info exists ::env(PL_TDOPTS)] ? $::env(PL_TDOPTS) : ""}]
} else { global_placement -density 0.6 }
if {[llength $keepm]} { unset_dont_touch $keepm }
detailed_placement
estimate_parasitics -placement
stage placed0 "placed, before repair"
repair_design
repair_timing -setup {*}$tns
detailed_placement
estimate_parasitics -placement
stage placed "placed, after repair_design + repair_timing" [areas]
if {$::env(PL_CTS) eq "1"} {
    # OpenROAD-flow-scripts' nangate45 clock buffer; sinks clustered as its cts.tcl does
    clock_tree_synthesis -root_buf BUF_X4 -buf_list BUF_X4 -sink_clustering_enable
    set_propagated_clock [all_clocks]
    repair_clock_nets
    detailed_placement
    estimate_parasitics -placement
    stage cts0 "clock tree, before repair" " hold_reg2reg_slack_ns [hold_r2r]"
    repair_timing -setup {*}$tns
    detailed_placement
    estimate_parasitics -placement
    stage cts "clock tree, after repair_timing" " hold_reg2reg_slack_ns [hold_r2r][areas]"
    report_clock_skew -setup > $out/place_skew.txt
}
if {$::env(PL_ROUTE) eq "1"} {
    # OpenROAD-flow-scripts' nangate45 layers (config.mk: signal metal2-metal10, clock metal4-metal10) and track
    # reductions (fastroute.tcl: half of metal2 and metal3, a quarter of the layers above)
    set_routing_layers -signal metal2-metal10 -clock metal4-metal10
    set_global_routing_layer_adjustment metal2-metal3 0.5
    set_global_routing_layer_adjustment metal4-metal10 0.25
    global_route -verbose -congestion_iterations 10 -allow_congestion -congestion_report_file $out/place_congestion.rpt
    estimate_parasitics -global_routing
    stage route0 "global route, before repair"
    global_route -start_incremental -allow_congestion
    repair_timing -setup {*}$tns
    detailed_placement
    global_route -end_incremental -verbose -allow_congestion -congestion_iterations 10 -congestion_report_file $out/place_congestion.rpt
    estimate_parasitics -global_routing
    stage route "global route, after repair_timing" [areas]
}
close $f
close $rf
