# pre_place.tcl (hook before place_design, set by build.tcl): when pb_pcie excludes other cells (EXCLUDE_PLACEMENT),
# the cells whose sites are forced into its clock regions join it:
# - the debug hub: inserted by opt_design, after the constraint files are read; its BSCANE2 can only sit in
#   CONFIG_SITE_X0Y1 (the master SLR, inside the box): placement failed at initialisation without this
#   (Place 30-1100, u200-sfx90-21728ac, 2026-11-29);
# - a BUFG driven by a clock-capable input in a clock region of the box (rule_gclkio_bufg: same region): the DDR4
#   controller's sys clock comes in at IOB_X1Y281 (Place 30-675 in the smoke on the same opt checkpoint).
# (a card without boxes, cards.txt, has no pb_pcie: nothing to do)
if {[llength [get_pblocks -quiet pb_pcie]] && [get_property EXCLUDE_PLACEMENT [get_pblocks pb_pcie]]} {
    set box {}
    foreach r [get_property GRID_RANGES [get_pblocks pb_pcie]] {
        if {![regexp {CLOCKREGION_X(\d+)Y(\d+):CLOCKREGION_X(\d+)Y(\d+)} $r - x0 y0 x1 y1]} continue
        for {set x $x0} {$x <= $x1} {incr x} { for {set y $y0} {$y <= $y1} {incr y} { lappend box X${x}Y$y } }
    }
    set add [get_cells -quiet dbg_hub]
    foreach b [get_cells -quiet -hier -filter {REF_NAME =~ BUFG*}] {
        set drv [get_cells -quiet -of_objects [get_pins -quiet -leaf -filter {DIRECTION == OUT} -of_objects [get_nets -quiet -of_objects [get_pins -quiet $b/I]]]]
        if {[llength $drv] != 1 || ![string match IBUFCTRL* [get_property REF_NAME $drv]]} continue
        set s [get_sites -quiet -of_objects $drv]
        if {$s ne "" && [lsearch -exact $box [get_property CLOCK_REGION $s]] >= 0} { lappend add $b }
    }
    if {[llength $add]} { add_cells_to_pblock [get_pblocks pb_pcie] $add }
    puts "PRE_PLACE: box [join $box ,]; added to pb_pcie: [join $add { }]"
}
