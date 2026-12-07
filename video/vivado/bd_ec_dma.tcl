# ethernet / dma path: ps7 -> axi dma mm2s -> ec_dma_top (exposure correction) -> axi dma s2mm -> ps7
# control: gp0 -> dma registers + ec registers (ec_regs.v map). 100 MHz everywhere.

source [file dirname [info script]]/ps7_common.tcl
source [file dirname [info script]]/rtl_files.tcl
add_files -norecurse [rtl_files dma]
update_compile_order -fileset sources_1

set dma [create_bd_cell -type ip -vlnv [ip_vlnv axi_dma] dma]
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_sg_length_width {23} \
    CONFIG.c_m_axi_mm2s_data_width {64} \
    CONFIG.c_m_axis_mm2s_tdata_width {32} \
    CONFIG.c_mm2s_burst_size {64} \
    CONFIG.c_m_axi_s2mm_data_width {64} \
    CONFIG.c_s2mm_burst_size {64}] $dma

create_bd_cell -type module -reference ec_dma_top ec
connect_bd_intf_net [get_bd_intf_pins dma/M_AXIS_MM2S] [get_bd_intf_pins ec/s_axis]
connect_bd_intf_net [get_bd_intf_pins ec/m_axis] [get_bd_intf_pins dma/S_AXIS_S2MM]

ps7_gp0_to [list dma/S_AXI_LITE ec/s_axi]
ps7_hp0_from [list dma/M_AXI_MM2S dma/M_AXI_S2MM]
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
    [get_bd_pins dma/s_axi_lite_aclk] [get_bd_pins dma/m_axi_mm2s_aclk] \
    [get_bd_pins dma/m_axi_s2mm_aclk] [get_bd_pins ec/aclk]
connect_bd_net [get_bd_pins rst_fclk0/peripheral_aresetn] \
    [get_bd_pins dma/axi_resetn] [get_bd_pins ec/aresetn]

assign_bd_address
set_property range 4K [get_bd_addr_segs {ps7/Data/SEG_ec_reg0}]
