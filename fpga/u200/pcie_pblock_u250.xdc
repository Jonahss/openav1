# The U250's placement boxes (cards.txt). The U200's are pcie_pblock.xdc; the reasons for each rule are written there.
#
# pb_pcie: the PCIe endpoint + DMA (sys_i/xdma) in the eight clock regions X6Y4 .. X7Y7 of SLR1, around the PCIe hard
# block (PCIE40E4_X0Y1 in X7Y4) and its transceivers (X7Y4 .. X7Y7). Drawn from the first routed U250 decoder image,
# u250-k4r90-29e9807 (2026-12-04, no boxes): 73,815 of XDMA's 119,990 cells were placed in SLR0, and the image missed
# on three paths of the 500 MHz core clock from interface registers in X7Y3 (SLR0) to the hard block in X7Y4 (SLR1),
# -0.062 ns, no logic levels, 1.6 ns of routing; the decoder's clocks met.
# Size, read from the device: the box has 102,720 LUTs and 144 RAMB36; XDMA is 54,508 LUTs and 76 RAMB36 (the test
# image u250-mt-9a84dec, where it was placed freely in X2..X7 of these four rows). The decoder had about 26,000 cells
# in these eight regions in k4r90. The configuration site of SLR1, the master SLR (CONFIG_SITE_X0Y1, X7Y5: the debug
# hub's BSCAN, pre_place.tcl), is inside it.
# The DDR4 controller (bank 1: X4Y4 .. X4Y7; X4Y5 .. X4Y7, 45,204 of its 45,206 cells there in k4r90, 2 in X4Y4) is two columns away:
# the box does not touch X4 or X5 (the U200's first box sat on the controller, 2026-11-23).
create_pblock pb_pcie
add_cells_to_pblock [get_pblocks pb_pcie] [get_cells -quiet sys_i/xdma]
resize_pblock [get_pblocks pb_pcie] -add {CLOCKREGION_X6Y4:CLOCKREGION_X7Y7}
set_property EXCLUDE_PLACEMENT 1 [get_pblocks pb_pcie]
# pb_ddr: the controller held where the free placement had it, so that what the exclusive box pushes out cannot
# spread it (the U200's u200-k4nx80-4e5da8d, 2026-11-30). Not exclusive. X4Y4 belongs to it: the controller's 300 MHz
# clock comes in at IOB_X0Y229 there, and the two BUFGs it drives must sit in the pin's own clock region (the "2
# cells in X4Y4" of the free placement). The first boxed build, u250-k4rb90-9d47a97, had the box start at X4Y5 and
# the placer stopped at once (Place 30-675, rule_gclkio_bufg), 42 minutes in.
create_pblock pb_ddr
add_cells_to_pblock [get_pblocks pb_ddr] [get_cells -quiet sys_i/ddr]
resize_pblock [get_pblocks pb_ddr] -add {CLOCKREGION_X4Y4:CLOCKREGION_X4Y7}
