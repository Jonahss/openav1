# The pins of the card management subsystem in the test image (memtest.tcl with CMS): the satellite controller's UART
# and its four GPIO lines. The locations and standards are those of AMD's own example design for cms_subsystem 4.0
# (open_example_project on the IP, Vivado 2025.2.1: the generated cms_exdes.xdc is the same for xcu200 and xcu250 but
# for the PCIe block's site).
set_property PACKAGE_PIN BA19 [get_ports satellite_uart_rxd]
set_property IOSTANDARD LVCMOS12 [get_ports satellite_uart_rxd]
set_property PACKAGE_PIN BB19 [get_ports satellite_uart_txd]
set_property -dict {IOSTANDARD LVCMOS12 DRIVE 4} [get_ports satellite_uart_txd]
set_property PACKAGE_PIN AR20 [get_ports {satellite_gpio[0]}]
set_property PACKAGE_PIN AM20 [get_ports {satellite_gpio[1]}]
set_property PACKAGE_PIN AM21 [get_ports {satellite_gpio[2]}]
set_property PACKAGE_PIN AN21 [get_ports {satellite_gpio[3]}]
set_property IOSTANDARD LVCMOS12 [get_ports {satellite_gpio[*]}]
