# The tag guard (WF-65), shared by repair.tcl, sta.tcl and place.tcl (source'd after their constraints).
# OpenSTA as built into LibreLane 3.0.14 (OpenROAD dcf36133, 2026-02-17) times a design 6 to 19 times slower when its
# number of timing tags is exactly a power of two (measured at 2048, 4096 and 8192 on tile_syntax, 2026-12-16; the
# table and what was ruled out: docs/chip-figures.md, "The tag guard"). With these constraints a design has four tags
# for each input port with an input delay and eight for each clock. The timer's own count (sta::tag_count) exists
# only after a full timing, which is the slow thing, so the count is worked out from the ports here; tag_guard_check
# reads the real one afterwards and says so loudly if the sum was wrong.
# When the sum is a power of two (1024 or more: the cost grows with the count and was 6 times at 2048), one input gets
# a second, equal input delay from a virtual clock of the clk period: eight more tags and no arrival changed (the
# base tile_syntax repaired to the same -1.347 ns and the same 760 / 25 / 232 moves with it as without). Otherwise
# nothing is added and nothing is printed.
set ::tag_guard_on 0
proc tag_guard {top period ins} {
    set n [expr {4 * [llength $ins] + 8 * [llength [all_clocks]]}]
    if {$n >= 1024 && ($n & ($n - 1)) == 0 && [llength $ins] > 0} {
        set ::tag_guard_on 1
        set ::tag_guard_pin [lindex $ins 0]
        tag_guard_period $period
        puts "TAG_GUARD $top: $n timing tags, neutral constraint added (WF-65)"
    }
}
# the virtual clock follows the clk period (place.tcl's retarget changes it)
proc tag_guard_period {period} {
    if {!$::tag_guard_on} { return }
    create_clock -name tag_guard -period $period
    set_input_delay 0 -clock tag_guard -add_delay $::tag_guard_pin
}
# after a full timing: the timer's own count
proc tag_guard_check {top} {
    if {[catch {set n [sta::tag_count]}]} { return }
    if {$n >= 1024 && ($n & ($n - 1)) == 0} {
        puts "TAG_GUARD_MISSED $top: the timer holds $n timing tags, a power of two, guard [expr {$::tag_guard_on ? "on" : "off"}]: this run was slow and synth/chip/tag_guard.tcl's sum is wrong for this design (WF-65)"
    }
}
