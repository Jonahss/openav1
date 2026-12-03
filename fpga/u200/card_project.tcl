# card_project.tcl: the card and the Vivado project (sourced by build.tcl and memtest.tcl, which have set $root, $out
# and $design = decoder or memtest). The card is U200_CARD, a line of fpga/u200/cards.txt: its part, AMD's board files,
# the PCIe subsystem id of this design on it ($subsys) and the file with the card's placement boxes ($place, "-" for
# none). The project is called u200 on every card: proj/u200.runs/... is the layout the host scripts know.
# (U200_CARD unset = u200: the Tiny Tapeout twin's build script, in its own repository, drives build.tcl without it)
set card [expr {[info exists ::env(U200_CARD)] ? $::env(U200_CARD) : "u200"}]
set part ""
set fh [open $root/fpga/u200/cards.txt r]
foreach line [split [read $fh] "\n"] {
    if {[string match "#*" $line] || [lindex $line 0] ne $card} continue
    lassign $line - part board idcode sub_decoder sub_memtest place
}
close $fh
if {$part eq ""} { error "no card $card in $root/fpga/u200/cards.txt" }
# (not through expr: 0250 there is an octal number)
if {$design eq "memtest"} { set subsys $sub_memtest } else { set subsys $sub_decoder }
set_param general.maxThreads [expr {[info exists ::env(U200_THREADS)] ? $::env(U200_THREADS) : 8}]   ;# Vivado caps most phases at 8; 16 helps synthesis
set_param board.repoPaths [list $::env(U200_BOARD_REPO)]
create_project -force u200 $out/proj -part $part
set bp [lindex [lsort -dictionary [get_board_parts xilinx.com:$board:part0:*]] end]
if {$bp eq ""} { error "no $board board part found under $::env(U200_BOARD_REPO)" }
puts "board part: $bp"
set_property board_part $bp [current_project]
puts "card: $card $part, PCIe subsystem id $subsys ($design)"
