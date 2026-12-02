# footprint.tcl: footprint census of a routed U200 checkpoint (K60-146, 2026-12-01). Read-only: opens the checkpoint,
# writes reports, saves nothing back.
#   DCP=<routed.dcp> OUT=<dir> vivado -mode batch -nojournal -log <dir>/footprint.log -source fpga/u200/footprint.tcl
# Run it through ramq (bin/footprint.sh). Writes into OUT:
#   util_hier.rpt  report_utilization -hierarchical, full depth (LUT logic / LUTRAM / SRL / FF / RAMB / URAM / DSP)
#   ram_util.rpt   report_ram_utilization -detail (every inferred memory: its primitive, width x depth), if supported
#   cells.tsv      one line per primitive cell under the decoder: name, REF_NAME, site (tools/footprint.py turns it
#                  into CLB sites occupied per block)
set dcp $::env(DCP); set out $::env(OUT)
file mkdir $out
set t0 [clock seconds]
proc stamp {what} { global t0; puts "FOOTPRINT_STEP $what [expr {[clock seconds] - $t0}] s" }
open_checkpoint $dcp
stamp open
report_utilization -hierarchical -hierarchical_depth 40 -file $out/util_hier.rpt
stamp util_hier
if {[catch {report_ram_utilization -detail -file $out/ram_util.rpt} err]} { puts "FOOTPRINT_NOTE ram_util: $err" }
stamp ram_util
set cells [get_cells -hier -filter {IS_PRIMITIVE && NAME =~ sys_i/host/*}]
puts "FOOTPRINT_CELLS [llength $cells]"
set names [get_property NAME $cells]
set refs [get_property REF_NAME $cells]
set locs [get_property LOC $cells]
set fh [open $out/cells.tsv w]
foreach n $names r $refs l $locs { puts $fh "$n\t$r\t$l" }
close $fh
stamp cells
puts "FOOTPRINT_DONE"
