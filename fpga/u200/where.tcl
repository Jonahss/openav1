# where.tcl: where the DDR4 controller, XDMA and the decoder sit in a routed checkpoint (cells by SLR and by clock region), the
# failing setup paths with their regions, and the pblocks. Read it after the first image that misses timing inside
# vendor IP (2026-11-23, K60-85): DCP=<routed.dcp> vivado -mode batch -nojournal -log where.log -source fpga/u200/where.tcl
open_checkpoint $::env(DCP)
# the SLR of each clock region (the U200 has three SLRs of five region rows, the U250 four of four)
array set slr_of {}
foreach s [get_slrs] { foreach r [get_clock_regions -of_objects $s] { set slr_of($r) $s } }
proc hist {name cells} {
    global slr_of
    array set h {}; array set hs {}
    foreach c $cells {
        set s [get_sites -quiet -of_objects $c]
        if {$s eq ""} continue
        set r [get_property CLOCK_REGION [lindex $s 0]]
        if {![info exists h($r)]} { set h($r) 0 }
        incr h($r)
        set l $slr_of($r)
        if {![info exists hs($l)]} { set hs($l) 0 }
        incr hs($l)
    }
    set out {}
    foreach r [lsort -dictionary [array names h]] { lappend out "$r:$h($r)" }
    set outs {}
    foreach l [lsort [array names hs]] { lappend outs "$l:$hs($l)" }
    puts "WHERE $name ([llength $cells] cells): [join $outs { }] | [join $out { }]"
}
set ddr  [get_cells -hier -filter {PRIMITIVE_LEVEL == LEAF && NAME =~ sys_i/ddr*/*}]
set xdma [get_cells -hier -filter {PRIMITIVE_LEVEL == LEAF && NAME =~ sys_i/xdma/*}]
set host [get_cells -hier -filter {PRIMITIVE_LEVEL == LEAF && NAME =~ sys_i/host/*}]
hist ddr $ddr
hist xdma $xdma
hist host $host
set others [get_cells -hier -filter {PRIMITIVE_LEVEL == LEAF && NAME !~ sys_i/ddr*/* && NAME !~ sys_i/xdma/* && NAME !~ sys_i/host/*}]
hist others $others
# the other cells of the block design one by one (the bridge, the interconnects, a test image's four controllers), and
# the decoder's big blocks: every instance under the decoder with 20,000 leaf cells or more, to four levels below it
foreach c [lsort [get_cells -quiet sys_i/*]] {
    if {[lsearch {sys_i/xdma sys_i/host} $c] >= 0} continue
    set l [get_cells -quiet -hier -filter "PRIMITIVE_LEVEL == LEAF && NAME =~ $c/*"]
    if {[llength $l] >= 1000} { hist $c $l }
}
array set grp {}
foreach c $host {
    set p [split $c /]
    for {set d 3} {$d <= 6 && $d < [llength $p]} {incr d} { lappend grp([join [lrange $p 0 $d] /]) $c }
}
foreach g [lsort [array names grp]] { if {[llength $grp($g)] >= 20000 && [llength $grp($g)] < [llength $host]} { hist $g $grp($g) } }
foreach p [get_timing_paths -setup -max_paths 40 -nworst 1 -slack_lesser_than 0] {
    set sp [get_property STARTPOINT_PIN $p]; set ep [get_property ENDPOINT_PIN $p]
    set sc [get_cells -of_objects $sp]; set ec [get_cells -of_objects $ep]
    puts "FAIL [get_property SLACK $p] [get_property CLOCK_REGION [get_sites -of_objects $sc]] -> [get_property CLOCK_REGION [get_sites -of_objects $ec]] lvls [get_property LOGIC_LEVELS $p] [string range $sp 0 90] -> [string range $ep 0 90]"
}
puts "PBLOCKS [get_pblocks]"
foreach pb [get_pblocks] { puts "PBLOCK $pb [get_property GRID_RANGES $pb] exclude [get_property EXCLUDE_PLACEMENT $pb] contain_routing [get_property CONTAIN_ROUTING $pb]" }
puts "WHERE_DONE"
exit
