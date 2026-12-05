# Vivado (batch) build of the Alveo U200 bitstream: a block design with the PCIe endpoint + DMA (XDMA), one of
# the card's DDR4 banks, an MMCM making the decoder clock and its 2x, the phase generator, and dec_host (the
# AXI-Lite register file around the decoder) reached from the host through XDMA's AXI-Lite master (BAR0) and from
# the Vivado hardware manager through a JTAG-to-AXI master. The decoder's AXI write/read master (picture flush,
# reference fetch) and XDMA's AXI memory-mapped master (the host reading pictures, loading streams) share the
# DDR4 bank. Driven by build.sh, which sets U200_ROOT (repo), U200_OUT (work dir), U200_SOURCES (the rtl list),
# U200_BOARD_REPO (AMD's au200 board files) and what a build may choose: U200_FB, U200_MHZ, U200_TE, U200_REF_RING, U200_HW8, U200_RCH2, U200_PK10, U200_ITXU,
# U200_STRATEGY (empty: Vivado's default), U200_THREADS. The decoder's geometry is written below (one configuration).
#
# Address maps (docs/u200-bringup.md):
#   host (BAR0, /dev/xdma0_user) and JTAG master:  0x0000_0000 .. 0x0000_0FFF  dec_host registers (as on the KV260)
#                                                  0x0001_0000 .. 0x0001_FFFF  DDR4 controller ECC status (PG150)
#   host DMA (/dev/xdma0_h2c_0, _c2h_0) and the decoder's m_axi / m_rf_axi:  0x0_0000_0000 .. 0x3_FFFF_FFFF  the 16 GB DDR4 bank
set root $::env(U200_ROOT)
set out  $::env(U200_OUT)
set mhz  $::env(U200_MHZ)
# U200_TWIN=1: the Tiny Tapeout twin (tt_twin_v behind an AXI GPIO) in place of the decoder; tt-msac fpga/u200/build.sh
set twin [expr {[info exists ::env(U200_TWIN)] && $::env(U200_TWIN) eq "1"}]
set part xcu200-fsgd2104-2-e
set_param general.maxThreads [expr {[info exists ::env(U200_THREADS)] ? $::env(U200_THREADS) : 8}]   ;# Vivado caps most phases at 8; 16 helps synthesis
set_param board.repoPaths [list $::env(U200_BOARD_REPO)]
create_project -force u200 $out/proj -part $part
set bp [lindex [lsort -dictionary [get_board_parts xilinx.com:au200:part0:*]] end]
if {$bp eq ""} { error "no au200 board part found under $::env(U200_BOARD_REPO)" }
puts "board part: $bp"
set_property board_part $bp [current_project]
set_property target_language Verilog [current_project]
add_files -norecurse $::env(U200_SOURCES)
set_property file_type SystemVerilog [get_files -filter {NAME =~ *.sv}]
set_property file_type Verilog [get_files -filter {NAME =~ *_v.v}]
add_files -fileset constrs_1 -norecurse $root/fpga/u200/sys.xdc
# sys.xdc names the MMCM's clocks, which exist only once the block design is linked: read at synthesis it failed
# evaluation (Vivado 12-1008, Project 1-498) and was read again afterwards. Implementation only (2026-11-16).
set_property USED_IN {implementation} [get_files $root/fpga/u200/sys.xdc]
# XDMA kept in the PCIe clock regions: the 100 MHz builds' only misses without it were the PCIe core's 500 MHz paths
add_files -fileset constrs_1 -norecurse $root/fpga/u200/pcie_pblock.xdc
set_property USED_IN {implementation} [get_files $root/fpga/u200/pcie_pblock.xdc]
puts "placement: XDMA kept in the PCIe clock regions (pcie_pblock.xdc)"
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- the block design
create_bd_design sys

# PCIe: XDMA, Gen3 x16, 512-bit AXI at 250 MHz, one H2C and one C2H channel, AXI-Lite master for BAR0 (the
# register file), no interrupts. The GT quad / PCIe block location, the reference clock and PERST pins come from
# the board interfaces (pci_express_x16, pcie_refclk, pcie_perstn: the IP's own constraints carry the LOCs).
set xdma [create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.2 xdma]
set_property -dict [list \
    CONFIG.PCIE_BOARD_INTERFACE {pci_express_x16} CONFIG.SYS_RST_N_BOARD_INTERFACE {pcie_perstn} \
    CONFIG.pl_link_cap_max_link_width {X16} CONFIG.pl_link_cap_max_link_speed {8.0_GT/s} \
    CONFIG.axi_data_width {512_bit} CONFIG.axisten_freq {250} \
    CONFIG.xdma_axi_intf_mm {AXI_Memory_Mapped} CONFIG.xdma_rnum_chnl {1} CONFIG.xdma_wnum_chnl {1} \
    CONFIG.axilite_master_en {true} CONFIG.axilite_master_size {1} CONFIG.axilite_master_scale {Megabytes} \
    CONFIG.pf0_msix_enabled {false} CONFIG.xdma_num_usr_irq {1} \
    CONFIG.pf0_device_id {A710} CONFIG.pf0_subsystem_id {0001} CONFIG.pf0_class_code_base {04} CONFIG.pf0_class_code_sub {00}] $xdma
set pcie_mgt [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pci_express_x16]
set pcie_refclk [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 pcie_refclk]
set_property CONFIG.FREQ_HZ 100000000 $pcie_refclk
set pcie_perstn [create_bd_port -dir I -type rst pcie_perstn]
set_property CONFIG.POLARITY ACTIVE_LOW $pcie_perstn
set refbuf [create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 refbuf]
set_property -dict [list CONFIG.C_BUF_TYPE {IBUFDSGTE} CONFIG.DIFF_CLK_IN_BOARD_INTERFACE {pcie_refclk} CONFIG.USE_BOARD_FLOW {true}] $refbuf
connect_bd_intf_net $pcie_mgt [get_bd_intf_pins xdma/pcie_mgt]
connect_bd_intf_net $pcie_refclk [get_bd_intf_pins refbuf/CLK_IN_D]
connect_bd_net [get_bd_pins refbuf/IBUF_DS_ODIV2] [get_bd_pins xdma/sys_clk]
connect_bd_net [get_bd_pins refbuf/IBUF_OUT] [get_bd_pins xdma/sys_clk_gt]
connect_bd_net [get_bd_ports pcie_perstn] [get_bd_pins xdma/sys_rst_n]
set irq0 [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 irq0]
set_property -dict [list CONFIG.CONST_VAL {0} CONFIG.CONST_WIDTH {1}] $irq0
connect_bd_net [get_bd_pins irq0/dout] [get_bd_pins xdma/usr_irq_req]

# DDR4: bank 1 (the bank whose pins and 300 MHz clock sit in the PCIe SLR), the board preset
# (MTA18ASF2G72PZ-2G3 RDIMM, 72-bit with ECC, DDR4-2400, 512-bit AXI at 300 MHz), plus a 100 MHz user clock
# (addn_ui_clkout1) that feeds the decoder's MMCM exactly as pl_clk0 does on the Kria.
set bank 1                        ;# the DDR4 bank in the PCIe SLR
set ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr]
set_property -dict [list CONFIG.C0_DDR4_BOARD_INTERFACE ddr4_sdram_c$bank CONFIG.C0_CLOCK_BOARD_INTERFACE default_300mhz_clk$bank] $ddr
set_property -dict [list CONFIG.ADDN_UI_CLKOUT1_FREQ_HZ {100} CONFIG.C0.DDR4_AxiSelection {true} CONFIG.C0.DDR4_AxiDataWidth {512} CONFIG.C0.DDR4_AxiAddressWidth {34}] $ddr
set ddr_if [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0 ddr4_sdram_c$bank]
connect_bd_intf_net $ddr_if [get_bd_intf_pins ddr/C0_DDR4]
set sysclk [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 default_300mhz_clk$bank]
set_property CONFIG.FREQ_HZ 300000000 $sysclk
connect_bd_intf_net $sysclk [get_bd_intf_pins ddr/C0_SYS_CLK]
# the controller's reset: PERST (through a reset block; sys_rst is active high, asynchronous)
set rst_pcie [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_pcie]
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins rst_pcie/slowest_sync_clk]
connect_bd_net [get_bd_ports pcie_perstn] [get_bd_pins rst_pcie/ext_reset_in]
connect_bd_net [get_bd_pins rst_pcie/peripheral_reset] [get_bd_pins ddr/sys_rst]
# the AXI side of the controller in its own clock domain (c0_ddr4_ui_clk), reset from its sync reset
set rst_ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ddr]
connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk] [get_bd_pins rst_ddr/slowest_sync_clk]
connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk_sync_rst] [get_bd_pins rst_ddr/ext_reset_in]
connect_bd_net [get_bd_pins rst_ddr/peripheral_aresetn] [get_bd_pins ddr/c0_ddr4_aresetn]

# The decoder clocks: a hand-instantiated MMCM, as on the KV260 (docs/kv260-bringup.md; clk and clk2x exactly 2:1 from one
# VCO; the clock wizard does not honour the ratio), from the DDR4 controller's 100 MHz user clock.
set m 0
for {set cand 16} {$cand >= 8} {incr cand -1} {
    set vco [expr {100.0 * $cand}]
    set q [expr {$vco / (2.0 * $mhz)}]
    if {$q == int($q) && $vco >= 800 && $vco <= 1550} { set m $cand; break }
}
# (VCO capped at 1550: the DDR4 controller's "100 MHz" is 300.12 / 3 = 100.04 MHz, DDR4-2400 at 3332 ps, and the
# -2 speed grade's VCO limit is 1600; a x16 MMCM failed the DRC at 1600.64 MHz on the first build, 2026-10-23)
if {$m == 0} { error "no integer MMCM dividers for $mhz MHz from a 100 MHz input" }
set d2 [expr {int(100 * $m / (2 * $mhz))}]
set d1 [expr {2 * $d2}]
set f1 [expr {100000000 * $m / $d1}]
set f2 [expr {100000000 * $m / $d2}]
puts "MMCM: VCO [expr {100 * $m}] MHz, clk = VCO/$d1 = $f1 Hz, clk2x = VCO/$d2 = $f2 Hz"
set fin [get_property CONFIG.FREQ_HZ [get_bd_pins ddr/addn_ui_clkout1]]
puts "MMCM input: addn_ui_clkout1 at $fin Hz"
set fh [open $out/work/clkgen_v.v w]
puts $fh "// Generated by fpga/u200/build.tcl: the decoder clocks from one MMCM, exactly 2:1 (clk = VCO/$d1, clk2x = VCO/$d2, VCO = 100 MHz x $m)."
puts $fh "module clkgen_v ("
puts $fh "    (* X_INTERFACE_INFO = \"xilinx.com:signal:clock:1.0 clk_in1 CLK\" *) (* X_INTERFACE_PARAMETER = \"FREQ_HZ $fin\" *) input  wire clk_in1,"
puts $fh "    (* X_INTERFACE_INFO = \"xilinx.com:signal:clock:1.0 clk_out1 CLK\" *) (* X_INTERFACE_PARAMETER = \"FREQ_HZ $f1\" *) output wire clk_out1,"
puts $fh "    (* X_INTERFACE_INFO = \"xilinx.com:signal:clock:1.0 clk_out2 CLK\" *) (* X_INTERFACE_PARAMETER = \"FREQ_HZ $f2\" *) output wire clk_out2,"
puts $fh "    output wire locked);"
puts $fh "    wire fb, fbbuf, o0, o1;"
puts $fh "    MMCME4_ADV #(.CLKFBOUT_MULT_F([format %.3f $m]), .DIVCLK_DIVIDE(1), .CLKIN1_PERIOD(10.000), .CLKOUT0_DIVIDE_F([format %.3f $d1]), .CLKOUT1_DIVIDE($d2),"
puts $fh "                 .CLKOUT0_PHASE(0.000), .CLKOUT1_PHASE(0.000), .CLKOUT0_DUTY_CYCLE(0.500), .CLKOUT1_DUTY_CYCLE(0.500), .COMPENSATION(\"AUTO\"), .STARTUP_WAIT(\"FALSE\"))"
puts $fh "        mmcm (.CLKIN1(clk_in1), .CLKIN2(1'b0), .CLKINSEL(1'b1), .CLKFBIN(fbbuf), .CLKFBOUT(fb), .CLKFBOUTB(), .CLKOUT0(o0), .CLKOUT0B(), .CLKOUT1(o1), .CLKOUT1B(),"
puts $fh "              .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(), .LOCKED(locked), .RST(1'b0), .PWRDWN(1'b0),"
puts $fh "              .DADDR(7'd0), .DCLK(1'b0), .DEN(1'b0), .DI(16'd0), .DWE(1'b0), .DO(), .DRDY(), .PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE(),"
puts $fh "              .CDDCREQ(1'b0), .CDDCDONE(), .CLKINSTOPPED(), .CLKFBSTOPPED());"
puts $fh "    BUFG b_fb (.I(fb), .O(fbbuf));"
puts $fh "    BUFG b_0 (.I(o0), .O(clk_out1));"
puts $fh "    BUFG b_1 (.I(o1), .O(clk_out2));"
puts $fh "endmodule"
close $fh
add_files -norecurse $out/work/clkgen_v.v
set_property file_type Verilog [get_files $out/work/clkgen_v.v]
update_compile_order -fileset sources_1
set clkgen [create_bd_cell -type module -reference clkgen_v clkgen]
connect_bd_net [get_bd_pins ddr/addn_ui_clkout1] [get_bd_pins clkgen/clk_in1]

# The decoder: dec_host + phase generator in the clk domain, reset while the PCIe side is in reset or the MMCM
# is not locked (so a host-side reset of the card resets the decoder too)
set rst_dec [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_dec]
connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins rst_dec/slowest_sync_clk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins rst_dec/ext_reset_in]
connect_bd_net [get_bd_pins clkgen/locked] [get_bd_pins rst_dec/dcm_locked]
if {$twin} {
    # The Tiny Tapeout twin instead of the decoder (U200_TWIN=1, driven by tt-msac fpga/u200/build.sh): tt_twin_v, the chip
    # behind its 24 pins on two 32-bit GPIO words exactly as the chip repo's KV260 build wired it,
    # chip clock and GPIO clock = clkgen/clk_out1 (U200_MHZ=50: the chip's 50 MHz), at BAR0 offset 0 (twin.py --dev
    # /dev/xdma0_user --base 0). 2026-11-07, the KV260 having died the same day.
    set gpio [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio:2.0 gpio]
    set_property -dict [list CONFIG.C_IS_DUAL {1} CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_OUTPUTS {1} CONFIG.C_DOUT_DEFAULT {0x00000000} \
        CONFIG.C_GPIO2_WIDTH {32} CONFIG.C_ALL_INPUTS_2 {1}] $gpio
    set tt [create_bd_cell -type module -reference tt_twin_v tt]
    connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins gpio/s_axi_aclk] [get_bd_pins tt/chip_clk]
    connect_bd_net [get_bd_pins rst_dec/peripheral_aresetn] [get_bd_pins gpio/s_axi_aresetn]
    connect_bd_net [get_bd_pins gpio/gpio_io_o] [get_bd_pins tt/gpio_o]
    connect_bd_net [get_bd_pins tt/gpio_i] [get_bd_pins gpio/gpio2_io_i]
    puts "tiny tapeout twin: tt_twin_v and its GPIO on clk_out1 ($mhz MHz), BAR0 offset 0"
} else {
    set host [create_bd_cell -type module -reference dec_host_v host]
    # the one configuration: fb0 a window of 5 superblock rows, fb2 a ring of 3, both superblock sizes; the picture size
    # (U200_FB: 11 = 1080p, 12 = 4K) is build.sh's --size
    set fbx $::env(U200_FB); set fby $fbx; set win 5; set win2 3; set sb128 1
    set te $::env(U200_TE); set ring $::env(U200_REF_RING); set hw8 $::env(U200_HW8); set rch2 $::env(U200_RCH2); set pk10 $::env(U200_PK10); set itxu $::env(U200_ITXU); set ipl $::env(U200_IPL)
    set_property -dict [list CONFIG.FBX $fbx CONFIG.FBY $fby CONFIG.ITX_LANES {2} CONFIG.FRAME_URAM {1} CONFIG.FRAME_WIN $win \
                             CONFIG.FRAME_WIN2 $win2 CONFIG.SB128 $sb128 CONFIG.TE $te CONFIG.REF_RING $ring CONFIG.HW8 $hw8 CONFIG.RCH2 $rch2 CONFIG.PK10 $pk10 CONFIG.ITX_UNROLL $itxu CONFIG.IP_LANES $ipl] $host
    puts "decoder: FBX $fbx FBY $fby FRAME_WIN $win fb2 $win2 SB128 $sb128 TE $te REF_RING $ring HW8 $hw8 RCH2 $rch2 PK10 $pk10[expr {$itxu ? " ITX_UNROLL $itxu" : ""}][expr {$ipl != 4 ? " IP_LANES $ipl" : ""}]"
    set pg [create_bd_cell -type module -reference phase_gen_v pg]
    connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins host/clk] [get_bd_pins pg/clk]
    connect_bd_net [get_bd_pins clkgen/clk_out2] [get_bd_pins host/clk2x] [get_bd_pins pg/clk2x]
    connect_bd_net [get_bd_pins rst_dec/peripheral_aresetn] [get_bd_pins host/aresetn]
    connect_bd_net [get_bd_pins rst_dec/peripheral_reset] [get_bd_pins pg/rst_in]
    connect_bd_net [get_bd_pins pg/phase] [get_bd_pins host/phase]
}

# JTAG-to-AXI master: the register file from the Vivado hardware manager (bring-up without the PCIe driver)
set jtag [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag]
set_property -dict [list CONFIG.PROTOCOL {2} CONFIG.M_AXI_ADDR_WIDTH {32}] $jtag
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins jtag/aclk]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins jtag/aresetn]

# Interconnect. Registers: XDMA's AXI-Lite master and the JTAG master (both at axi_aclk) -> dec_host (clk).
# Memory: XDMA's 512-bit master (axi_aclk) and the decoder's 64-bit master (clk: the frame-state loads and saves)
# -> smartconnect -> rf_ddr_bridge -> the DDR4 bank (ui_clk). The decoder's 512-bit master (clk: reference fetch's
# reads and, since K60-101, the picture flush's writes) does not go through the smartconnect: its slave-side converter takes one read address every 4
# decoder clocks whatever the port declares (memory twin and card, 2026-11-27, K60-108), and reference fetch issues
# a short burst per patch row. rf_ddr_bridge takes its addresses across to ui_clk in a FIFO of its own, shares the
# controller's read channel with the smartconnect by the controller's 1-bit ID, and brings the data back; the
# flush's write bursts cross whole in FIFOs of their own and share the write channel one burst at a time (K60-142).
# The decoder's second 512-bit read master (host/m_rf2_axi: the chroma lane's reference fetch with RCH2 = 1, K60-162)
# goes to the bridge's second read channel (rfb/s_rf1_axi) in every build; with RCH2 = 0 neither side drives it.
# The smartconnects do the width and clock conversions (every clock they see is listed on their aclk pins).
# (the ECC controller's AXI-Lite control port, which the IP insists is connected, is the second register target:
# ECC status / injection registers at 0x1_0000, PG150 "AXI4-Lite Slave Control/Status Register Interface")
set sc_regs [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_regs]
set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {3}] $sc_regs
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins sc_regs/aclk]
connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins sc_regs/aclk1]
connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk] [get_bd_pins sc_regs/aclk2]
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins sc_regs/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma/M_AXI_LITE] [get_bd_intf_pins sc_regs/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag/M_AXI] [get_bd_intf_pins sc_regs/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_regs/M00_AXI] [get_bd_intf_pins [expr {$twin ? "gpio/S_AXI" : "host/s_axi"}]]
connect_bd_intf_net [get_bd_intf_pins sc_regs/M01_AXI] [get_bd_intf_pins ddr/C0_DDR4_S_AXI_CTRL]
set sc_mem [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_mem]
set_property -dict [list CONFIG.NUM_SI [expr {$twin ? 1 : 2}] CONFIG.NUM_MI {1} CONFIG.NUM_CLKS [expr {$twin ? 2 : 3}]] $sc_mem
connect_bd_net [get_bd_pins xdma/axi_aclk] [get_bd_pins sc_mem/aclk]
if {$twin} {
    connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk] [get_bd_pins sc_mem/aclk1]    ;# one master (XDMA) at axi_aclk -> DDR at ui_clk
} else {
    connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins sc_mem/aclk1]
    connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk] [get_bd_pins sc_mem/aclk2]
}
connect_bd_net [get_bd_pins xdma/axi_aresetn] [get_bd_pins sc_mem/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma/M_AXI] [get_bd_intf_pins sc_mem/S00_AXI]
if {!$twin} {
    connect_bd_intf_net [get_bd_intf_pins host/m_axi] [get_bd_intf_pins sc_mem/S01_AXI]
    set rfb [create_bd_cell -type module -reference rf_ddr_bridge_v rfb]
    connect_bd_net [get_bd_pins clkgen/clk_out1] [get_bd_pins rfb/dclk]
    connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk] [get_bd_pins rfb/uclk]
    connect_bd_net [get_bd_pins ddr/c0_ddr4_ui_clk_sync_rst] [get_bd_pins rfb/urst]
    set_property CONFIG.RCH2 $rch2 $rfb
    connect_bd_intf_net [get_bd_intf_pins host/m_rf_axi] [get_bd_intf_pins rfb/s_rf_axi]
    connect_bd_intf_net [get_bd_intf_pins host/m_rf2_axi] [get_bd_intf_pins rfb/s_rf1_axi]
    connect_bd_intf_net [get_bd_intf_pins sc_mem/M00_AXI] [get_bd_intf_pins rfb/s_sc_axi]
    connect_bd_intf_net [get_bd_intf_pins rfb/m_axi] [get_bd_intf_pins ddr/C0_DDR4_S_AXI]
} else {
    connect_bd_intf_net [get_bd_intf_pins sc_mem/M00_AXI] [get_bd_intf_pins ddr/C0_DDR4_S_AXI]
}

# Address maps
if {$twin} {
    assign_bd_address -offset 0x00000000 -range 64K -target_address_space [get_bd_addr_spaces xdma/M_AXI_LITE] [get_bd_addr_segs gpio/S_AXI/Reg]
    assign_bd_address -offset 0x00000000 -range 64K -target_address_space [get_bd_addr_spaces jtag/Data] [get_bd_addr_segs gpio/S_AXI/Reg]
} else {
    assign_bd_address -offset 0x00000000 -range 4K -target_address_space [get_bd_addr_spaces xdma/M_AXI_LITE] [get_bd_addr_segs host/s_axi/reg0]
    assign_bd_address -offset 0x00000000 -range 4K -target_address_space [get_bd_addr_spaces jtag/Data] [get_bd_addr_segs host/s_axi/reg0]
}
assign_bd_address -offset 0x00010000 -range 64K -target_address_space [get_bd_addr_spaces xdma/M_AXI_LITE] [get_bd_addr_segs ddr/C0_DDR4_MEMORY_MAP_CTRL/C0_REG]
assign_bd_address -offset 0x00010000 -range 64K -target_address_space [get_bd_addr_spaces jtag/Data] [get_bd_addr_segs ddr/C0_DDR4_MEMORY_MAP_CTRL/C0_REG]
if {$twin} {
    assign_bd_address -offset 0x00000000 -range 16G -target_address_space [get_bd_addr_spaces xdma/M_AXI] [get_bd_addr_segs ddr/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK]
} else {
    # the bridge is a module of ours: each of its slave interfaces is a 16 GB block, its master sees the bank
    foreach as {xdma/M_AXI host/m_axi} {
        assign_bd_address -offset 0x00000000 -range 16G -target_address_space [get_bd_addr_spaces $as] [get_bd_addr_segs rfb/s_sc_axi/reg0]
    }
    assign_bd_address -offset 0x00000000 -range 16G -target_address_space [get_bd_addr_spaces host/m_rf_axi] [get_bd_addr_segs rfb/s_rf_axi/reg0]
    assign_bd_address -offset 0x00000000 -range 16G -target_address_space [get_bd_addr_spaces host/m_rf2_axi] [get_bd_addr_segs rfb/s_rf1_axi/reg0]
    assign_bd_address -offset 0x00000000 -range 16G -target_address_space [get_bd_addr_spaces rfb/m_axi] [get_bd_addr_segs ddr/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK]
    foreach sg [get_bd_addr_segs -of_objects [get_bd_addr_spaces {xdma/M_AXI host/m_axi host/m_rf_axi host/m_rf2_axi rfb/m_axi}]] {
        puts "memory map: $sg [get_property OFFSET $sg] [get_property RANGE $sg]"
    }
}
validate_bd_design
puts "clk = [get_property CONFIG.FREQ_HZ [get_bd_pins clkgen/clk_out1]] Hz, clk2x = [get_property CONFIG.FREQ_HZ [get_bd_pins clkgen/clk_out2]] Hz, ui_clk = [get_property CONFIG.FREQ_HZ [get_bd_pins ddr/c0_ddr4_ui_clk]] Hz, axi_aclk = [get_property CONFIG.FREQ_HZ [get_bd_pins xdma/axi_aclk]] Hz"
save_bd_design
if {[info exists ::env(U200_BD_ONLY)]} { puts "BD_ONLY_DONE"; exit 0 }   ;# build.sh --bd-only
set bd [get_files sys.bd]
generate_target all $bd
make_wrapper -files $bd -top
add_files -norecurse [file join $out proj u200.gen sources_1 bd sys hdl sys_wrapper.v]
set_property top sys_wrapper [current_fileset]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------- runs
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
if {[info exists ::env(U200_STRATEGY)] && $::env(U200_STRATEGY) ne ""} {
    set_property strategy $::env(U200_STRATEGY) [get_runs impl_1]
    puts "impl strategy: $::env(U200_STRATEGY)"
}
# the implementation-time constraints (pre_opt.tcl: written for the KV260 block design, whose cell names this one keeps)
# the hook scripts belong to the project (Runs 36-537 otherwise)
add_files -fileset utils_1 -norecurse [list $root/fpga/u200/pre_opt.tcl $root/fpga/u200/msg_limit.tcl $root/fpga/u200/pre_place.tcl $root/fpga/u200/skewfix.tcl]
set_property STEPS.OPT_DESIGN.TCL.PRE $root/fpga/u200/pre_opt.tcl [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.TCL.PRE $root/fpga/u200/pre_place.tcl [get_runs impl_1]
# after route_design: the DDR4 PHY's bitslice skew checks repaired in the routed design, before the step writes its
# checkpoint (BUG-19; about one build in ten missed only there)
set_property STEPS.ROUTE_DESIGN.TCL.POST $root/fpga/u200/skewfix.tcl [get_runs impl_1]
# Every run prints every warning (2026-11-16): Vivado stops a message kind after 100 instances per run, which makes
# a warning census a lower bound (45 kinds were cut off in u200-fc3rf16te2e100p-c86eb7f). The limit is a parameter of
# the run's own Vivado process, so it is set in a hook of each run.
set nlim 0
foreach r [get_runs -filter {IS_SYNTHESIS}] { set_property STEPS.SYNTH_DESIGN.TCL.PRE $root/fpga/u200/msg_limit.tcl $r; incr nlim }
set_property STEPS.INIT_DESIGN.TCL.PRE $root/fpga/u200/msg_limit.tcl [get_runs impl_1]
puts "MSG_LIMIT hook on $nlim synthesis runs and impl_1"
launch_runs synth_1 -jobs 8
wait_on_run synth_1
# the out-of-context module runs (dec_host is the long one) must be done before implementation links the design: with
# the inter build, synth_1 finished first and opt_design found sys_host_0 as a black box (2026-10-24)
foreach r [get_runs -filter {IS_SYNTHESIS && NAME != "synth_1"}] { wait_on_run $r }
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { puts "SYNTH_FAILED"; exit 1 }
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { puts "IMPL_FAILED"; exit 1 }
open_run impl_1
source $root/fpga/u200/reports.tcl
puts "BUILD_DONE"
exit
