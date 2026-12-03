# The test image (memtest.tcl): the bitstream / configuration bank settings of sys.xdc (the same five lines: sys.xdc
# also carries the decoder's clock exceptions, which have no clocks here). The pins come from the board interfaces,
# but for the card management subsystem's (memtest_cms.xdc).
set_property CFGBVS GND [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS true [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLUP [current_design]
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
