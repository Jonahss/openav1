# near-critical census of a routed image: every endpoint of the decoder clocks (path groups o0 = clk, o1 = clk2x;
# a clk -> clk2x path is in o1) with setup slack under a threshold (default 0.30 ns), one line each:
#   slack levels startpin endpin logic_delay net_delay requirement start_clock end_clock end_cell_ref fo_first fo_max
# fo_first = fan-out of the net leaving the start register, fo_max = the largest fan-out of any net on the path
# (FLAT_PIN_COUNT - 1). Read-only: nothing is written back to the checkpoint.
# usage: vivado -mode batch -nojournal -nolog -source near_crit.tcl -tclargs <routed.dcp> <out.txt> [threshold_ns]
set dcp [lindex $argv 0]
set out [lindex $argv 1]
set thr [expr {[llength $argv] > 2 ? [lindex $argv 2] : 0.30}]
open_checkpoint $dcp
set fh [open $out w]
puts $fh "# $dcp threshold $thr"
foreach g {o0 o1} {
    if {[llength [get_path_groups -quiet $g]] == 0} { puts $fh "# group $g: absent"; continue }
    set paths [get_timing_paths -group $g -setup -max_paths 20000 -nworst 1 -slack_lesser_than $thr]
    puts $fh "# group $g: [llength $paths] endpoints under $thr ns"
    foreach p $paths {
        set fos {}
        foreach n [get_nets -quiet -of_objects $p] { lappend fos [expr {[get_property FLAT_PIN_COUNT $n] - 1}] }
        set fo1 [expr {[llength $fos] ? [lindex $fos 0] : 0}]
        set fomax [expr {[llength $fos] ? [tcl::mathfunc::max {*}$fos] : 0}]
        set ec [get_cells -of_objects [get_property ENDPOINT_PIN $p]]
        puts $fh [format "%.3f %s %s %s %.3f %.3f %.3f %s %s %s %d %d" [get_property SLACK $p] [get_property LOGIC_LEVELS $p] \
            [get_property STARTPOINT_PIN $p] [get_property ENDPOINT_PIN $p] \
            [get_property DATAPATH_LOGIC_DELAY $p] [get_property DATAPATH_NET_DELAY $p] [get_property REQUIREMENT $p] \
            [get_property STARTPOINT_CLOCK $p] [get_property ENDPOINT_CLOCK $p] [get_property REF_NAME $ec] $fo1 $fomax]
    }
}
close $fh
puts "NEAR_CRIT_DONE"
exit
