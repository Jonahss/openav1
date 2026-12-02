# skewfix.tcl: repair of the skew checks between two data inputs of a DDR4 PHY bitslice (BUG-19), on the routed design
# in memory. Sourced by postroute.tcl, and by every build as the hook after route_design (build.tcl), so that the
# step's checkpoint, the reports and the bitstream all have it.
#
# The check (report_pulse_width: "Min Skew Slow RXTX_BITSLICE/D[1] RXTX_BITSLICE/D[2] required 0.090 ...") failed in
# about one build in ten since October, always in the DDR4 controller's PHY, by 0.001 to 0.560 ns, and made an
# otherwise clean 80 MHz image unusable (u200-k4wf80-3578cb9, 2026-12-01: WNS 0.002, WPWS -0.110).
# What it asks, read from three probes of that image's routed checkpoint (atium ~/logs/skew_probe.out, skew_try.out,
# skew_try2.out): the FIRST-named input must arrive LATER than the second by the required time; "actual" followed
# min delay of the first - max delay of the second (1356 - 1347 ps: -0.020; after a plain reroute 1041 - 1347:
# -0.335). The two inputs come from one flip-flop of the calibration logic; the router gives the first a longer
# branch and sometimes not long enough. phys_opt_design does not treat these checks, a plain reroute made it worse,
# and routing both for the smallest delay moved the miss to a neighbouring bitslice.
# The repair: the second input routed for the smallest delay, the first with a minimum delay above it (required +
# a margin that grows by 150 ps a pass), then the check read again; a repair can disturb a neighbour, so up to eight
# passes. On that image: three passes (X1Y361, then X1Y335, then X1Y465), then clean, WNS and WHS unchanged.
proc skewfix_viol {} {
    set v {}
    foreach line [split [report_pulse_width -min_skew -max_skew -all_violators -return_string] "\n"] {
        if {[regexp {^(Min|Max) Skew +(\S+) +RXTX_BITSLICE/(\S+) +RXTX_BITSLICE/(\S+) +(\S+) +(\S+) +(-[0-9.]+) +(BITSLICE_RX_TX_\S+)} $line -> kind corner a b req act slack site]} {
            puts "SKEWFIX: $kind Skew $corner $a $b required $req actual $act slack $slack at $site"
            if {$kind eq "Min"} { lappend v [list $site $a $b $req] } else { puts "SKEWFIX: a Max Skew violation is not repaired here" }
        }
    }
    return [lsort -unique $v]
}
proc skewfix_pd {p} {
    set d [lindex [get_net_delays -of_objects [get_nets -of_objects $p] -to $p] 0]
    return "[get_property SLOW_MIN $d]..[get_property SLOW_MAX $d]"
}
proc skewfix {} {
    set margin 150
    for {set pass 1} {$pass <= 8} {incr pass} {
        set v [skewfix_viol]
        if {[llength $v] == 0} { puts "SKEWFIX: no failing bitslice skew check after [expr {$pass - 1}] repair pass(es)"; return 0 }
        foreach x $v {
            lassign $x site a b req
            set c [get_cells -of_objects [get_sites $site]]
            set pa [get_pins $c/$a]; set pb [get_pins $c/$b]
            set n [lsort -unique [get_nets -of_objects [list $pa $pb]]]
            set before "$a [skewfix_pd $pa] $b [skewfix_pd $pb]"
            route_design -unroute -nets $n
            route_design -pin $pb -delay
            set bmax [lindex [split [skewfix_pd $pb] .] end]
            set want [expr {int($bmax + $req * 1000 + $margin)}]
            if {[catch {route_design -pin $pa -min_delay $want -max_delay [expr {$want + 600}]} e]} { puts "SKEWFIX: route_design -pin $a with a minimum delay failed: $e" }
            route_design -nets $n
            puts "SKEWFIX pass $pass $site: $before -> $a [skewfix_pd $pa] $b [skewfix_pd $pb] ps (slow min..max; asked $a >= $want)"
        }
        incr margin 150
    }
    set left [llength [skewfix_viol]]
    puts "SKEWFIX: $left bitslice skew check(s) still failing after eight passes"
    return $left
}
set skewfix_left [skewfix]
puts "SKEWFIX end: $skewfix_left failing, unrouted nets [llength [get_nets -hierarchical -filter {ROUTE_STATUS == UNROUTED}]]"
