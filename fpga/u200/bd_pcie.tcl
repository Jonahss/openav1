# bd_pcie.tcl: the PCIe side of a block design of this flow (sourced by build.tcl and memtest.tcl inside the open block
# design; $subsys is the PCIe subsystem id of the card and design, from cards.txt through card_project.tcl: the host
# scripts tell the cards in the machine apart by it, fpga/u200/card.sh).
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
    CONFIG.pf0_device_id {A710} CONFIG.pf0_subsystem_id $subsys CONFIG.pf0_class_code_base {04} CONFIG.pf0_class_code_sub {00}] $xdma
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
