# hdmi path: hdmi in (dvi2rgb, 720p edid) -> ec_hdmi_top (exposure correction) -> hdmi out (rgb2dvi)
#            + 640x360 preview of the corrected video -> async fifo -> axi dma s2mm -> ddr (for the ethernet)
# clocks: fclk0 100 MHz (axi), fclk1 200 MHz (dvi2rgb idelay reference), pixel clock recovered from hdmi in
# needs the digilent ip: video/vivado/get_ip.sh

set ext [file normalize [file dirname [info script]]/../build/ext/vivado-library]
if {![file exists $ext/ip/dvi2rgb]} { error "digilent ip missing, run video/vivado/get_ip.sh" }
set_property ip_repo_paths [list $ext] [current_project]
update_ip_catalog

source [file dirname [info script]]/ps7_common.tcl
set_property -dict [list CONFIG.PCW_EN_CLK1_PORT {1} CONFIG.PCW_FPGA1_PERIPHERAL_FREQMHZ {200}] [get_bd_cells ps7]
source [file dirname [info script]]/rtl_files.tcl
add_files -norecurse [rtl_files hdmi]
update_compile_order -fileset sources_1

proc dig_vlnv {name} {
    set defs [lsort -dictionary [get_ipdefs -all "digilentinc.com:ip:$name:*"]]
    if {[llength $defs] == 0} { error "digilent ip $name not found" }
    return [lindex $defs end]
}

# board ports (names match video/vivado/xdc_ec_hdmi.xdc)
create_bd_intf_port -mode Slave  -vlnv digilentinc.com:interface:tmds_rtl:1.0 hdmi_in
create_bd_intf_port -mode Master -vlnv digilentinc.com:interface:tmds_rtl:1.0 hdmi_out
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:iic_rtl:1.0 hdmi_in_ddc
create_bd_port -dir O -from 0 -to 0 hdmi_in_hpd

# fclk1 reset (dvi2rgb async reset)
create_bd_cell -type ip -vlnv [ip_vlnv proc_sys_reset] rst_fclk1
connect_bd_net [get_bd_pins ps7/FCLK_CLK1] [get_bd_pins rst_fclk1/slowest_sync_clk]
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_fclk1/ext_reset_in]

# hdmi in
set rx [create_bd_cell -type ip -vlnv [dig_vlnv dvi2rgb] dvi2rgb]
set_property -dict [list CONFIG.kEdidFileName {dgl_720p_cea.data} CONFIG.kClkRange {2} \
    CONFIG.kRstActiveHigh {true} CONFIG.kAddBUFG {true} CONFIG.kEmulateDDC {true}] $rx
connect_bd_intf_net [get_bd_intf_ports hdmi_in] [get_bd_intf_pins dvi2rgb/TMDS]
connect_bd_intf_net [get_bd_intf_ports hdmi_in_ddc] [get_bd_intf_pins dvi2rgb/DDC]
connect_bd_net [get_bd_pins ps7/FCLK_CLK1] [get_bd_pins dvi2rgb/RefClk]
connect_bd_net [get_bd_pins rst_fclk1/peripheral_reset] [get_bd_pins dvi2rgb/aRst]
set c0 [create_bd_cell -type ip -vlnv [ip_vlnv xlconstant] const0]
set_property -dict [list CONFIG.CONST_VAL {0}] $c0
connect_bd_net [get_bd_pins const0/dout] [get_bd_pins dvi2rgb/pRst]
set c1 [create_bd_cell -type ip -vlnv [ip_vlnv xlconstant] const1]
connect_bd_net [get_bd_pins const1/dout] [get_bd_ports hdmi_in_hpd]

# hdmi out (serial clock generated inside rgb2dvi from the pixel clock)
set tx [create_bd_cell -type ip -vlnv [dig_vlnv rgb2dvi] rgb2dvi]
set_property -dict [list CONFIG.kGenerateSerialClk {true} CONFIG.kClkPrimitive {MMCM} \
    CONFIG.kClkRange {2} CONFIG.kRstActiveHigh {true}] $tx
connect_bd_intf_net [get_bd_intf_pins rgb2dvi/TMDS] [get_bd_intf_ports hdmi_out]
connect_bd_net [get_bd_pins dvi2rgb/PixelClk] [get_bd_pins rgb2dvi/PixelClk]
set nl [create_bd_cell -type ip -vlnv [ip_vlnv util_vector_logic] not_locked]
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {not}] $nl
connect_bd_net [get_bd_pins dvi2rgb/pLocked] [get_bd_pins not_locked/Op1]
connect_bd_net [get_bd_pins not_locked/Res] [get_bd_pins rgb2dvi/aRst]

# exposure correction
create_bd_cell -type module -reference ec_hdmi_top ec
connect_bd_intf_net [get_bd_intf_pins dvi2rgb/RGB] [get_bd_intf_pins ec/vid_in]
connect_bd_intf_net [get_bd_intf_pins ec/vid_out] [get_bd_intf_pins rgb2dvi/RGB]
connect_bd_net [get_bd_pins dvi2rgb/PixelClk] [get_bd_pins ec/pclk]
connect_bd_net [get_bd_pins dvi2rgb/pLocked] [get_bd_pins ec/plocked]

# preview: pixel clock -> async fifo -> dma s2mm (100 MHz)
create_bd_cell -type ip -vlnv [ip_vlnv proc_sys_reset] rst_pclk
connect_bd_net [get_bd_pins dvi2rgb/PixelClk] [get_bd_pins rst_pclk/slowest_sync_clk]
connect_bd_net [get_bd_pins dvi2rgb/pLocked] [get_bd_pins rst_pclk/ext_reset_in]
set fifo [create_bd_cell -type ip -vlnv [ip_vlnv axis_data_fifo] pv_fifo]
set_property -dict [list CONFIG.FIFO_DEPTH {4096} CONFIG.IS_ACLK_ASYNC {1}] $fifo
connect_bd_intf_net [get_bd_intf_pins ec/m_axis_preview] [get_bd_intf_pins pv_fifo/S_AXIS]
connect_bd_net [get_bd_pins dvi2rgb/PixelClk] [get_bd_pins pv_fifo/s_axis_aclk]
connect_bd_net [get_bd_pins rst_pclk/peripheral_aresetn] [get_bd_pins pv_fifo/s_axis_aresetn]
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins pv_fifo/m_axis_aclk]

set dma [create_bd_cell -type ip -vlnv [ip_vlnv axi_dma] dma]
set_property -dict [list CONFIG.c_include_sg {0} CONFIG.c_sg_length_width {23} \
    CONFIG.c_include_mm2s {0} CONFIG.c_include_s2mm {1} \
    CONFIG.c_m_axi_s2mm_data_width {64} CONFIG.c_s2mm_burst_size {64}] $dma
connect_bd_intf_net [get_bd_intf_pins pv_fifo/M_AXIS] [get_bd_intf_pins dma/S_AXIS_S2MM]

ps7_gp0_to [list dma/S_AXI_LITE ec/s_axi]
ps7_hp0_from [list dma/M_AXI_S2MM]
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
    [get_bd_pins dma/s_axi_lite_aclk] [get_bd_pins dma/m_axi_s2mm_aclk] [get_bd_pins ec/aclk]
connect_bd_net [get_bd_pins rst_fclk0/peripheral_aresetn] [get_bd_pins dma/axi_resetn] [get_bd_pins ec/aresetn]

assign_bd_address
set_property range 4K [get_bd_addr_segs {ps7/Data/SEG_ec_reg0}]
