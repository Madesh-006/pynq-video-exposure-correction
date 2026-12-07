# bring-up design: ps7 + axi dma + axis fifo loopback (mm2s -> fifo -> s2mm)
# proves vivado 2026.1 -> pynq v2.4 overlay loading, dma from python, and measures dma throughput
# everything is wired explicitly (no connection automation) so the script gives the same design every time

source [file dirname [info script]]/ps7_common.tcl

set dma [create_bd_cell -type ip -vlnv [ip_vlnv axi_dma] dma]
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_sg_length_width {23} \
    CONFIG.c_m_axi_mm2s_data_width {64} \
    CONFIG.c_m_axis_mm2s_tdata_width {32} \
    CONFIG.c_mm2s_burst_size {64} \
    CONFIG.c_m_axi_s2mm_data_width {64} \
    CONFIG.c_s2mm_burst_size {64}] $dma

set fifo [create_bd_cell -type ip -vlnv [ip_vlnv axis_data_fifo] fifo]
set_property -dict [list CONFIG.FIFO_DEPTH {1024}] $fifo
connect_bd_intf_net [get_bd_intf_pins dma/M_AXIS_MM2S] [get_bd_intf_pins fifo/S_AXIS]
connect_bd_intf_net [get_bd_intf_pins fifo/M_AXIS] [get_bd_intf_pins dma/S_AXIS_S2MM]

ps7_gp0_to [list dma/S_AXI_LITE]
ps7_hp0_from [list dma/M_AXI_MM2S dma/M_AXI_S2MM]
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
    [get_bd_pins dma/s_axi_lite_aclk] [get_bd_pins dma/m_axi_mm2s_aclk] \
    [get_bd_pins dma/m_axi_s2mm_aclk] [get_bd_pins fifo/s_axis_aclk]
connect_bd_net [get_bd_pins rst_fclk0/peripheral_aresetn] \
    [get_bd_pins dma/axi_resetn] [get_bd_pins fifo/s_axis_aresetn]

assign_bd_address
