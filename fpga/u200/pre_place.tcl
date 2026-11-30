# pre_place.tcl (hook before place_design, set by build.tcl): the debug hub joins pb_pcie. The hub is inserted by
# opt_design, after the constraint files are read, and its BSCANE2 can only sit in CONFIG_SITE_X0Y1 (the master SLR,
# inside pb_pcie); with the box excluding other cells, placement failed at initialisation without this
# (Place 30-1100, u200-sfx90-21728ac, 2026-11-29).
if {[llength [get_cells -quiet dbg_hub]] && [get_property EXCLUDE_PLACEMENT [get_pblocks pb_pcie]]} {
    add_cells_to_pblock [get_pblocks pb_pcie] [get_cells dbg_hub]
    puts "PRE_PLACE: dbg_hub added to pb_pcie"
}
