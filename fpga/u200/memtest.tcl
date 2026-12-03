# memtest.tcl: the card's test image (build.sh --design memtest), for the day a card arrives (docs/u250-arrival.md,
# bin/card_arrival.sh). No decoder in it. A block design with
#   - XDMA exactly as the decoder's image has it (bd_pcie.tcl), under the card's memtest subsystem id (cards.txt);
#   - ALL FOUR DDR4 banks, each its own controller with the board preset (16 GB RDIMM, 72 bits with ECC), behind
#     XDMA's memory-mapped master: the host writes and reads every byte of the 64 GB (tools/host/memtest.py). The
#     decoder's image uses bank 1 alone, so only this image says whether the other three are sound;
#   - a status word: the four calibration-complete bits and the four controllers' reset outputs, readable whether or
#     not a bank calibrated (a transfer to a bank that did not calibrate hangs, so the host reads this first);
#   - each controller's ECC registers (PG150): a stuck data bit is CORRECTED by the 72-bit code and the data compare
#     alone would pass, so the host reads the corrected-error counters around its passes;
#   - AMD's card management subsystem (cms_subsystem 4.0, no licence needed, U200_CMS=1): a MicroBlaze that talks to the
#     card's satellite controller over the UART the board routes to the FPGA, and shows the board's rails, currents,
#     temperatures, fan presence, serial number and MAC addresses as registers (tools/host/cms.py). Its 50 MHz clock
#     is made from XDMA's 250 MHz, not from a DDR4 controller: it must answer when a memory bank does not;
#   - the JTAG-to-AXI master on the same registers (the status word without a working PCIe link).
#
# Address maps:
#   host BAR0 (/dev/xdma<N>_user) and JTAG:  0x0_0000  status (AXI GPIO: 0x0 the status word, 0x8 a scratch register)
#                                            0x1_0000, 0x2_0000, 0x3_0000, 0x4_0000  ECC registers of banks 0..3
#                                            0x8_0000 .. 0xB_FFFF  card management subsystem (its own map: PG348)
#   host DMA (/dev/xdma<N>_h2c_0, _c2h_0):   bank n at n x 16 GB (0x0, 0x4_0000_0000, 0x8_0000_0000, 0xC_0000_0000)
#   status word: [3:0] calibration complete, bank 0..3; [7:4] controller still in reset (its 300 MHz clock or its
#                MMCM is not there), bank 0..3; [15:8] the card (0x20 = U200, 0x25 = U250); [31:16] 0x4D54 ("MT")
# Driven by build.sh like build.tcl: U200_ROOT, U200_OUT, U200_CARD, U200_BOARD_REPO, U200_STRATEGY, U200_THREADS, U200_CMS.
set root $::env(U200_ROOT)
set out  $::env(U200_OUT)
set cms  $::env(U200_CMS)
set design memtest
source $root/fpga/u200/card_project.tcl   ;# the card: its part and board files, the project, $subsys
set_property target_language Verilog [current_project]
add_files -fileset constrs_1 -norecurse $root/fpga/u200/memtest.xdc
set_property USED_IN {implementation} [get_files $root/fpga/u200/memtest.xdc]
if {$cms} {
    add_files -fileset constrs_1 -norecurse $root/fpga/u200/memtest_cms.xdc
    set_property USED_IN {implementation} [get_files $root/fpga/u200/memtest_cms.xdc]
}
puts "placement: no boxes (a test image: four controllers in four places)"

# ---------------------------------------------------------------- the block design
create_bd_design sys
source $root/fpga/u200/bd_pcie.tcl      ;# XDMA (xdma), its reference clock buffer and ports

# the controllers' reset: PERST, as in the decoder's image
set rst_pcie [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_pcie]
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins rst_pcie/slowest_sync_clk]
connect_bd_net [get_bd_ports pcie_perstn] [get_bd_pins rst_pcie/ext_reset_in]

# the status word and the scratch register
set st [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio:2.0 st]
set_property -dict [list CONFIG.C_IS_DUAL {1} CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_INPUTS {1} CONFIG.C_GPIO2_WIDTH {32} CONFIG.C_ALL_OUTPUTS_2 {1}] $st
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins st/s_axi_aclk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins st/s_axi_aresetn]
set stw [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat:2.1 stw]
set_property CONFIG.NUM_PORTS {10} $stw
set idc [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 idc]
set_property -dict [list CONFIG.CONST_WIDTH {8} CONFIG.CONST_VAL [dict get {u200 0x20 u250 0x25} $card]] $idc
set idm [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 idm]
set_property -dict [list CONFIG.CONST_WIDTH {16} CONFIG.CONST_VAL {0x4D54}] $idm
connect_bd_net [get_bd_pins idc/dout] [get_bd_pins stw/In8]
connect_bd_net [get_bd_pins idm/dout] [get_bd_pins stw/In9]
connect_bd_net [get_bd_pins stw/dout] [get_bd_pins st/gpio_io_i]

# the JTAG-to-AXI master
set jtag [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag]
set_property -dict [list CONFIG.PROTOCOL {2} CONFIG.M_AXI_ADDR_WIDTH {32}] $jtag
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins jtag/aclk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins jtag/aresetn]

# the interconnects: registers = {XDMA's AXI-Lite master, JTAG} -> {status, four ECC register sets, card management};
# memory = XDMA's 512-bit master -> the four banks. Every clock a smartconnect sees is on its aclk pins.
set sc_regs [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_regs]
set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI [expr {5 + $cms}] CONFIG.NUM_CLKS [expr {5 + $cms}]] $sc_regs
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins sc_regs/aclk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins sc_regs/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma/M_AXI_LITE] [get_bd_intf_pins sc_regs/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag/M_AXI] [get_bd_intf_pins sc_regs/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_regs/M00_AXI] [get_bd_intf_pins st/S_AXI]
set sc_mem [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_mem]
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {4} CONFIG.NUM_CLKS {5}] $sc_mem
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins sc_mem/aclk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins sc_mem/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma/M_AXI] [get_bd_intf_pins sc_mem/S00_AXI]

# the four DDR4 banks: the board preset of each (as bank 1 in the decoder's image, without its extra user clock)
for {set b 0} {$b < 4} {incr b} {
    set ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr$b]
    set_property -dict [list CONFIG.C0_DDR4_BOARD_INTERFACE ddr4_sdram_c$b CONFIG.C0_CLOCK_BOARD_INTERFACE default_300mhz_clk$b] $ddr
    set_property -dict [list CONFIG.C0.DDR4_AxiSelection {true} CONFIG.C0.DDR4_AxiDataWidth {512} CONFIG.C0.DDR4_AxiAddressWidth {34}] $ddr
    set ddr_if [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0 ddr4_sdram_c$b]
    connect_bd_intf_net $ddr_if [get_bd_intf_pins ddr$b/C0_DDR4]
    set sysclk [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 default_300mhz_clk$b]
    set_property CONFIG.FREQ_HZ 300000000 $sysclk
    connect_bd_intf_net $sysclk [get_bd_intf_pins ddr$b/C0_SYS_CLK]
    connect_bd_net [get_bd_pins rst_pcie/peripheral_reset] [get_bd_pins ddr$b/sys_rst]
    set r [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ddr$b]
    connect_bd_net [get_bd_pins ddr$b/c0_ddr4_ui_clk] [get_bd_pins rst_ddr$b/slowest_sync_clk]
    connect_bd_net [get_bd_pins ddr$b/c0_ddr4_ui_clk_sync_rst] [get_bd_pins rst_ddr$b/ext_reset_in] [get_bd_pins stw/In[expr {4 + $b}]]
    connect_bd_net [get_bd_pins rst_ddr$b/peripheral_aresetn] [get_bd_pins ddr$b/c0_ddr4_aresetn]
    connect_bd_net [get_bd_pins ddr$b/c0_init_calib_complete] [get_bd_pins stw/In$b]
    connect_bd_net [get_bd_pins ddr$b/c0_ddr4_ui_clk] [get_bd_pins sc_regs/aclk[expr {$b + 1}]] [get_bd_pins sc_mem/aclk[expr {$b + 1}]]
    connect_bd_intf_net [get_bd_intf_pins sc_regs/M0[expr {$b + 1}]_AXI] [get_bd_intf_pins ddr$b/C0_DDR4_S_AXI_CTRL]
    connect_bd_intf_net [get_bd_intf_pins sc_mem/M0${b}_AXI] [get_bd_intf_pins ddr$b/C0_DDR4_S_AXI]
}

# card management: the satellite controller's UART and its four GPIO lines are FPGA pins (memtest_cms.xdc: the locations of
# AMD's example design for this IP, the same on the U200 and the U250); the QSFP sideband inputs read "no module"
if {$cms} {
    set ck [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk50]
    set_property -dict [list CONFIG.PRIM_SOURCE {No_buffer} CONFIG.PRIM_IN_FREQ {250.000} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {50.000} \
                             CONFIG.USE_LOCKED {true} CONFIG.USE_RESET {false}] $ck
    connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins clk50/clk_in1]
    set rst_cms [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_cms]
    connect_bd_net [get_bd_pins clk50/clk_out1] [get_bd_pins rst_cms/slowest_sync_clk]
    connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins rst_cms/ext_reset_in]
    connect_bd_net [get_bd_pins clk50/locked] [get_bd_pins rst_cms/dcm_locked]
    set c [create_bd_cell -type ip -vlnv xilinx.com:ip:cms_subsystem:4.0 cms]
    connect_bd_net [get_bd_pins clk50/clk_out1] [get_bd_pins cms/aclk_ctrl] [get_bd_pins sc_regs/aclk5]
    connect_bd_net [get_bd_pins rst_cms/peripheral_aresetn] [get_bd_pins cms/aresetn_ctrl]
    connect_bd_intf_net [get_bd_intf_pins sc_regs/M05_AXI] [get_bd_intf_pins cms/s_axi_ctrl]
    set su [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:uart_rtl:1.0 satellite_uart]
    connect_bd_intf_net $su [get_bd_intf_pins cms/satellite_uart]
    set sg [create_bd_port -dir I -from 3 -to 0 satellite_gpio]
    connect_bd_net $sg [get_bd_pins cms/satellite_gpio]
    set one [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 one]
    set_property -dict [list CONFIG.CONST_VAL {1} CONFIG.CONST_WIDTH {1}] $one
    connect_bd_net [get_bd_pins one/dout] [get_bd_pins cms/qsfp0_int_l] [get_bd_pins cms/qsfp0_modprs_l] [get_bd_pins cms/qsfp1_int_l] [get_bd_pins cms/qsfp1_modprs_l]
}
puts "memtest: card $card, DDR4 banks 0..3 behind XDMA, CMS $cms"

# Address maps
foreach as {xdma/M_AXI_LITE jtag/Data} {
    set sp [get_bd_addr_spaces $as]
    assign_bd_address -offset 0x00000000 -range 64K -target_address_space $sp [get_bd_addr_segs st/S_AXI/Reg]
    for {set b 0} {$b < 4} {incr b} {
        assign_bd_address -offset [format 0x%08X [expr {0x10000 * ($b + 1)}]] -range 64K -target_address_space $sp [get_bd_addr_segs ddr$b/C0_DDR4_MEMORY_MAP_CTRL/C0_REG]
    }
    if {$cms} { assign_bd_address -offset 0x00080000 -range 256K -target_address_space $sp [get_bd_addr_segs cms/s_axi_ctrl/Mem] }
}
for {set b 0} {$b < 4} {incr b} {
    assign_bd_address -offset [format 0x%X [expr {$b * 0x400000000}]] -range 16G -target_address_space [get_bd_addr_spaces xdma/M_AXI] [get_bd_addr_segs ddr$b/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK]
}
foreach sg [get_bd_addr_segs -of_objects [get_bd_addr_spaces {xdma/M_AXI xdma/M_AXI_LITE}]] {
    puts "memory map: $sg [get_property OFFSET $sg] [get_property RANGE $sg]"
}
validate_bd_design
set clks "axi_aclk = [get_property CONFIG.FREQ_HZ [get_bd_pins xdma/axi_aclk]] Hz"
for {set b 0} {$b < 4} {incr b} { append clks ", ui_clk$b = [get_property CONFIG.FREQ_HZ [get_bd_pins ddr$b/c0_ddr4_ui_clk]] Hz" }
if {$cms} { append clks ", cms = [get_property CONFIG.FREQ_HZ [get_bd_pins clk50/clk_out1]] Hz" }
puts "clk = $clks"
save_bd_design
if {[info exists ::env(U200_BD_ONLY)]} { puts "BD_ONLY_DONE"; exit 0 }   ;# build.sh --bd-only
set bd [get_files sys.bd]
generate_target all $bd
make_wrapper -files $bd -top
add_files -norecurse [file join $out proj u200.gen sources_1 bd sys hdl sys_wrapper.v]
set_property top sys_wrapper [current_fileset]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- runs (as build.tcl's, without the decoder's hooks)
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
if {[info exists ::env(U200_STRATEGY)] && $::env(U200_STRATEGY) ne ""} {
    set_property strategy $::env(U200_STRATEGY) [get_runs impl_1]
    puts "impl strategy: $::env(U200_STRATEGY)"
}
add_files -fileset utils_1 -norecurse [list $root/fpga/u200/msg_limit.tcl $root/fpga/u200/skewfix.tcl]
# after route_design: the DDR4 PHYs' bitslice skew checks repaired (BUG-19; four PHYs here)
set_property STEPS.ROUTE_DESIGN.TCL.POST $root/fpga/u200/skewfix.tcl [get_runs impl_1]
set nlim 0
foreach r [get_runs -filter {IS_SYNTHESIS}] { set_property STEPS.SYNTH_DESIGN.TCL.PRE $root/fpga/u200/msg_limit.tcl $r; incr nlim }
set_property STEPS.INIT_DESIGN.TCL.PRE $root/fpga/u200/msg_limit.tcl [get_runs impl_1]
puts "MSG_LIMIT hook on $nlim synthesis runs and impl_1"
launch_runs synth_1 -jobs 8
wait_on_run synth_1
foreach r [get_runs -filter {IS_SYNTHESIS && NAME != "synth_1"}] { wait_on_run $r }
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { puts "SYNTH_FAILED"; exit 1 }
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { puts "IMPL_FAILED"; exit 1 }
open_run impl_1
# the reports of build.tcl's reports.tcl, without the decoder's clk <-> clk2x hold gate (no such clocks here)
report_timing_summary -max_paths 10 -file $out/impl_timing.rpt
report_methodology -file $out/impl_methodology.rpt
report_utilization -file $out/impl_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file $out/impl_util_hier.rpt
report_utilization -slr -file $out/impl_util_slr.rpt
report_route_status -file $out/impl_route_status.rpt
foreach p [get_ports -filter {NAME =~ *refclk* || NAME =~ *perstn* || NAME =~ *300mhz* || NAME =~ *ddr4*_act_n || NAME =~ *ddr4*_reset_n || NAME =~ satellite*}] {
    puts "PIN $p [get_property PACKAGE_PIN $p] [get_property IOSTANDARD $p]"
}
puts "PCIE block: [get_property LOC [get_cells -hier -filter {REF_NAME =~ PCIE40E4* || REF_NAME =~ PCIE4CE4*}]]"
puts "BUILD_DONE"
exit
