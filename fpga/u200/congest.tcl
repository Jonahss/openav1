# congest.tcl: congestion and placement census of a routed U200 checkpoint (WF-34, 2026-11-29). Read-only: opens the
# checkpoint, writes reports, saves nothing back.
#   DCP=<routed.dcp> OUT=<dir> [NPATHS=50] vivado -mode batch -nojournal -log <dir>/congest.log -source fpga/u200/congest.tcl
# Run it through ramq (an opened 4K checkpoint is tens of GB): bin/congest.sh does that.
# Writes into OUT:
#   congestion.rpt   report_design_analysis -congestion (placer + router windows, the cells in each window)
#   complexity1.rpt  report_design_analysis -complexity, one row per block of u_dec (Rent, average fanout)
#   complexity2.rpt  the same one level down
#   util_slr.rpt     report_utilization -slr (per SLR, and the super-long-line crossings)
#   hfn.rpt          report_high_fanout_nets, the 40 largest nets above fanout 1000, with slack
#   paths_all.rpt    report_design_analysis -timing for the NPATHS worst setup paths of the whole design
#   paths_dec.rpt    the same for the NPATHS worst setup paths between the decoder's clocks (clkgen clk_out1/clk_out2)
#   census.txt       lines with a fixed first word, for grep:
#     REGION   per clock region: used / sites for LUT, FF, RAMB36 (RAMB18 = half), URAM, DSP, and the 3 largest blocks
#     BLOCK    per block (decoder depth 1 and 2, other top blocks): cells by type, clock-region bounding box, regions
#              occupied, SLR split, the regions holding most of it
#     MEM      per memory owner (decoder depth 3): RAMB36/RAMB18/URAM by clock region
#     PATH     per path (all + decoder): slack, data path, net share, levels, source / sink block, regions, SLRs, the
#              straight-line and the travelled distance in RPM units (site grid), and the largest fanout on the path
#     SLL      the 40 largest groups of SLR-crossing nets: driver block -> load blocks (SLRs crossed), net count
#     PBLOCK   the pblocks and their ranges
set dcp $::env(DCP); set out $::env(OUT)
set np 50; if {[info exists ::env(NPATHS)]} { set np $::env(NPATHS) }
file mkdir $out
set t0 [clock seconds]
proc stamp {what} { global t0; puts "CENSUS_STEP $what [expr {[clock seconds] - $t0}] s" }
open_checkpoint $dcp
stamp open
set fh [open $out/census.txt w]
puts $fh "DCP $dcp"

set dec [get_cells -hier -filter {NAME =~ */u_dec && !IS_PRIMITIVE}]
if {[llength $dec] != 1} { puts "CENSUS_FAILED: u_dec found [llength $dec] times"; exit 1 }
puts $fh "DEC_ROOT $dec"
set nd [llength [split $dec /]]
set hier [get_cells -hier -filter "!IS_PRIMITIVE && NAME =~ $dec/*"]
set b1 {}; set b2 {}
foreach c $hier {
    set d [expr {[llength [split $c /]] - $nd}]
    if {$d == 1} { lappend b1 $c } elseif {$d == 2} { lappend b2 $c }
}
puts $fh "DEC_BLOCKS depth1 [llength $b1] depth2 [llength $b2]"

# --- vendor reports ---------------------------------------------------------------------------------------------
report_design_analysis -congestion -file $out/congestion.rpt
stamp congestion
if {[catch {report_design_analysis -complexity -cells [get_cells $b1] -file $out/complexity1.rpt} e]} { puts "COMPLEXITY1 $e" }
if {[catch {report_design_analysis -complexity -cells [get_cells $b2] -file $out/complexity2.rpt} e]} { puts "COMPLEXITY2 $e" }
stamp complexity
report_utilization -slr -file $out/util_slr.rpt
if {[catch {report_high_fanout_nets -fanout_greater_than 1000 -max_nets 40 -timing -load_types -file $out/hfn.rpt} e]} {
    report_high_fanout_nets -fanout_greater_than 1000 -max_nets 40 -file $out/hfn.rpt
}
stamp slr_hfn

# --- block x clock region census --------------------------------------------------------------------------------
# keys of a cell: decoder depth 1 and depth 2 and depth 3 (a cell sitting directly in a block counts as "<block>/.");
# outside the decoder: its first two levels (sys_i/xdma, sys_i/ddr, ...), with the rest of dec_host as sys_i/host:other.
# Each key at most once per cell.
proc keys {name} {
    global dec nd
    set p [split $name /]
    set n [llength $p]
    if {[string first "$dec/" $name] == 0} {
        if {$n == $nd + 1} { return [list "$dec/."] }
        set k1 [join [lrange $p 0 $nd] /]
        if {$n == $nd + 2} { return [list $k1 "$k1/."] }
        set k2 [join [lrange $p 0 [expr {$nd + 1}]] /]
        if {$n == $nd + 3} { return [list $k1 $k2 "$k2/."] }
        return [list $k1 $k2 [join [lrange $p 0 [expr {$nd + 2}]] /]]
    }
    if {[string first "sys_i/host/" $name] == 0} { return [list sys_i/host:other] }
    return [list [join [lrange $p 0 1] /]]
}
# LUT = a physical LUT (site + letter: a LUT5 and a LUT6 sharing one counts once, as report_utilization does);
# DSP = one DSP48E2 (its DSP_OUTPUT leaf); RAMB18 = half a RAMB36 site
proc kind {ref} {
    switch -glob -- $ref {
        LUT[1-6] - RAM[DS]* - SRL* { return LUT }
        FD* { return FF }
        RAMB36* { return R36 }
        RAMB18* { return R18 }
        URAM288* { return URAM }
        DSP_OUTPUT { return DSP }
        CARRY8 { return CARRY }
        default { return OTHER }
    }
}
proc bump {a} { upvar #0 cnt cnt; if {[info exists cnt($a)]} { incr cnt($a) } else { set cnt($a) 1 } }
if {[catch {
set kinds {LUT FF R36 R18 URAM DSP CARRY}
array set cnt {}; array set cap {}; array set seen {}
set regions [get_clock_regions]
foreach cr $regions {
    set sites [get_sites -quiet -of_objects $cr]
    set slices [filter -quiet $sites {SITE_TYPE =~ SLICE*}]
    set cap($cr,CLB)  [llength $slices]
    set cnt(ALL,$cr,CLB) [llength [filter -quiet $slices {IS_USED}]]
    set cap($cr,LUT)  [expr {8 * $cap($cr,CLB)}]
    set cap($cr,FF)   [expr {2 * $cap($cr,LUT)}]
    set cap($cr,R36)  [llength [filter -quiet $sites {NAME =~ RAMB36_*}]]
    set cap($cr,URAM) [llength [filter -quiet $sites {NAME =~ URAM288_*}]]
    set cap($cr,DSP)  [llength [filter -quiet $sites {NAME =~ DSP48E2_*}]]
    set cells [get_cells -quiet -of_objects $sites]
    if {[llength $cells] == 0} continue
    array unset lut
    foreach n [get_property NAME $cells] r [get_property REF_NAME $cells] loc [get_property LOC $cells] bel [get_property BEL $cells] {
        set k [kind $r]
        if {$k eq "OTHER"} continue
        set ks [keys $n]
        if {$k eq "LUT"} {
            set phys "$loc/[string index [lindex [split $bel .] end] 0]"
            set nk {}
            foreach key $ks { if {![info exists lut($key,$phys)]} { set lut($key,$phys) 1; lappend nk $key } }
            set ks $nk
            if {![info exists lut(ALL,$phys)]} { set lut(ALL,$phys) 1; bump ALL,$cr,LUT }
        } else { bump ALL,$cr,$k }
        foreach key $ks { bump $key,$cr,$k; set seen($key) 1 }
    }
}
} e]} { puts "CENSUS_ERR regions: $e"; puts $::errorInfo }
stamp regions
if {[catch {
proc g {key cr k} { global cnt; if {[info exists cnt($key,$cr,$k)]} { return $cnt($key,$cr,$k) }; return 0 }
proc pct {a b} { if {$b == 0} { return "-" }; return [format %.1f [expr {100.0 * $a / $b}]] }
# blocks that count as "blocks" in the REGION top-3 list: decoder depth 1 and the non-decoder tops
set tops {}
foreach key [array names seen] { if {[string first "$dec/" $key] != 0 || [llength [split $key /]] == $nd + 1} { lappend tops $key } }
foreach cr $regions {
    set r36 [expr {[g ALL $cr R36] + [g ALL $cr R18] / 2.0}]
    set best {}
    foreach key $tops { set v [g $key $cr LUT]; if {$v > 0} { lappend best [list $v $key] } }
    set best [lrange [lsort -integer -decreasing -index 0 $best] 0 2]
    set bs {}; foreach b $best { lappend bs "[string map [list "$dec/" {}] [lindex $b 1]]:[lindex $b 0]" }
    puts $fh [format "REGION %-6s CLB %5d/%5d %5s%%  LUT %6d/%6d %5s%%  FF %6d/%6d %5s%%  RAMB36 %5.1f/%3d %5s%%  URAM %3d/%3d %5s%%  DSP %3d/%3d %5s%%  top %s" \
        $cr [g ALL $cr CLB] $cap($cr,CLB) [pct [g ALL $cr CLB] $cap($cr,CLB)] [g ALL $cr LUT] $cap($cr,LUT) [pct [g ALL $cr LUT] $cap($cr,LUT)] [g ALL $cr FF] $cap($cr,FF) [pct [g ALL $cr FF] $cap($cr,FF)] \
        $r36 $cap($cr,R36) [pct $r36 $cap($cr,R36)] [g ALL $cr URAM] $cap($cr,URAM) [pct [g ALL $cr URAM] $cap($cr,URAM)] \
        [g ALL $cr DSP] $cap($cr,DSP) [pct [g ALL $cr DSP] $cap($cr,DSP)] [join $bs { }]]
}
proc crxy {cr} { regexp {X(\d+)Y(\d+)} $cr - x y; return [list $x $y] }
foreach key [lsort [array names seen]] {
    set tot {}; foreach k $kinds { set t($k) 0 }
    set x0 99; set x1 -1; set y0 99; set y1 -1; set nreg 0; set slr {0 0 0}; set hist {}
    foreach cr $regions {
        set any 0; set w 0
        foreach k $kinds { set v [g $key $cr $k]; incr t($k) $v; if {$v} { set any 1 } }
        if {!$any} continue
        incr nreg
        lassign [crxy $cr] x y
        if {$x < $x0} { set x0 $x }; if {$x > $x1} { set x1 $x }; if {$y < $y0} { set y0 $y }; if {$y > $y1} { set y1 $y }
        set w [expr {[g $key $cr LUT] + 300 * ([g $key $cr R36] + [g $key $cr URAM]) + 150 * [g $key $cr R18]}]
        lset slr [expr {$y / 5}] [expr {[lindex $slr [expr {$y / 5}]] + $w}]
        lappend hist [list $w "$cr:L[g $key $cr LUT]/B[expr {[g $key $cr R36] + [g $key $cr R18] / 2.0}]/U[g $key $cr URAM]"]
    }
    set hist [lsort -integer -decreasing -index 0 $hist]
    set hs {}; foreach h [lrange $hist 0 7] { lappend hs [lindex $h 1] }
    set ws [expr {max(1, [lindex $slr 0] + [lindex $slr 1] + [lindex $slr 2])}]
    set tag BLOCK; if {[string first "$dec/" $key] == 0 && [llength [split $key /]] == $nd + 3} { set tag MEM }
    if {$tag eq "MEM" && $t(R36) + $t(R18) + $t(URAM) == 0} continue
    puts $fh [format "%s %s LUT %d FF %d RAMB36 %d RAMB18 %d URAM %d DSP %d box X%d-%dY%d-%d regions %d SLR0/1/2 %s%%/%s%%/%s%% most %s" \
        $tag [string map [list "$dec/" "u_dec/"] $key] $t(LUT) $t(FF) $t(R36) $t(R18) $t(URAM) $t(DSP) $x0 $x1 $y0 $y1 $nreg \
        [pct [lindex $slr 0] $ws] [pct [lindex $slr 1] $ws] [pct [lindex $slr 2] $ws] [join $hs { }]]
}
} e]} { puts "CENSUS_ERR blocks: $e"; puts $::errorInfo }
stamp blocks

# --- paths ------------------------------------------------------------------------------------------------------
proc blk {cell} { set k [keys $cell]; global dec; set b [lindex $k 1]; if {$b eq ""} { set b [lindex $k 0] }; return [string map [list "$dec/" "u_dec/"] $b] }
proc site_of {cell} { return [get_sites -quiet -of_objects [get_cells $cell]] }
proc path_line {tag p} {
    set sp [get_property STARTPOINT_PIN $p]; set ep [get_property ENDPOINT_PIN $p]
    set dp [get_property DATAPATH_DELAY $p]
    if {[catch {set nt [get_property DATAPATH_NET_DELAY $p]}]} { set nt [expr {$dp - [get_property DATAPATH_LOGIC_DELAY $p]}] }
    set share [expr {$dp > 0 ? 100.0 * $nt / $dp : 0}]
    # cells along the path in order, their sites; travelled = sum of hops between consecutive placed cells
    set prev {}; set trav 0; set crs {}; set slrs {}; set maxfo 0; set first {}; set last {}
    foreach pin [get_pins -quiet -of_objects $p] {
        set c [get_cells -of_objects $pin]
        set s [site_of $c]
        if {$s eq ""} continue
        set xy [list [get_property RPM_X $s] [get_property RPM_Y $s]]
        if {$first eq ""} { set first $xy }
        set last $xy
        if {$prev ne "" && $xy ne $prev} { incr trav [expr {abs([lindex $xy 0] - [lindex $prev 0]) + abs([lindex $xy 1] - [lindex $prev 1])}] }
        set prev $xy
        set cr [get_property CLOCK_REGION $s]; if {[lindex $crs end] ne $cr} { lappend crs $cr }
    }
    foreach n [get_nets -quiet -of_objects $p] { set f [get_property FLAT_PIN_COUNT $n]; if {$f > $maxfo} { set maxfo $f } }
    set direct [expr {$first eq "" ? 0 : abs([lindex $last 0] - [lindex $first 0]) + abs([lindex $last 1] - [lindex $first 1])}]
    set slr [lsort -unique [lmap c $crs { expr {[lindex [crxy $c] 1] / 5} }]]
    return [format "PATH %s slack %.3f req %.3f data %.3f net %.3f share %.1f%% levels %d from %s to %s regions %s SLR %s direct %d travelled %d maxfanout %d | %s -> %s" \
        $tag [get_property SLACK $p] [get_property REQUIREMENT $p] $dp $nt $share [get_property LOGIC_LEVELS $p] \
        [blk [get_cells -of_objects $sp]] [blk [get_cells -of_objects $ep]] [join $crs ,] [join $slr ,] $direct $trav $maxfo $sp $ep]
}
if {[catch {
set pall [get_timing_paths -setup -max_paths $np -nworst 1]
foreach p $pall { puts $fh [path_line all $p] }
report_design_analysis -timing -of_timing_paths $pall -file $out/paths_all.rpt
set c1 [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *clkgen/clk_out1}]]
set c2 [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *clkgen/clk_out2}]]
puts $fh "DEC_CLOCKS $c1 $c2 periods [get_property PERIOD $c1] [get_property PERIOD $c2]"
set pdec [get_timing_paths -setup -max_paths $np -nworst 1 -from [get_clocks [list $c1 $c2]] -to [get_clocks [list $c1 $c2]]]
foreach p $pdec { puts $fh [path_line dec $p] }
report_design_analysis -timing -of_timing_paths $pdec -file $out/paths_dec.rpt
} e]} { puts "CENSUS_ERR paths: $e"; puts $::errorInfo }
stamp paths

# --- SLR crossings: nets that cross an SLR boundary, by driver block -> load blocks -------------------------------
if {[catch {
array set sll {}
set xn [get_nets -quiet -hier -top_net_of_hierarchical_group -filter {CROSSING_SLRS != ""}]
puts $fh "SLL_NETS [llength $xn]"
foreach n $xn {
    set drv [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == OUT}]
    if {$drv eq ""} continue
    set db [blk [get_cells -of_objects [lindex $drv 0]]]
    set lb {}
    foreach c [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == IN}]] { lappend lb [blk $c] }
    set lb [lsort -unique $lb]
    set k "$db -> [join $lb ,] ([get_property CROSSING_SLRS $n])"
    if {[info exists sll($k)]} { incr sll($k) } else { set sll($k) 1 }
}
set rows {}; foreach k [array names sll] { lappend rows [list $sll($k) $k] }
foreach r [lrange [lsort -integer -decreasing -index 0 $rows] 0 39] { puts $fh "SLL [lindex $r 0] [lindex $r 1]" }
} e]} { puts "CENSUS_ERR sll: $e"; puts $::errorInfo }
stamp sll

foreach pb [get_pblocks] { puts $fh "PBLOCK $pb [get_property GRID_RANGES $pb] cells [llength [get_cells -quiet -of_objects $pb]]" }
close $fh
stamp done
puts "CENSUS_DONE $out"
exit
