# shared by every bd_*.tcl: zynq ps with the pynq-z1 board preset, 100 MHz fclk0 + its reset,
# and two helpers that hang axi slaves off gp0 / axi masters onto hp0 through smartconnects.
# no pmod pins are used by any design here (pmod ja/jb belong to the ris dac boards)

set ps [create_bd_cell -type ip -vlnv [ip_vlnv processing_system7] ps7]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1"} $ps
set_property -dict [list \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ {100} \
    CONFIG.PCW_USE_S_AXI_HP0 {1} \
    CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64}] $ps

set rst [create_bd_cell -type ip -vlnv [ip_vlnv proc_sys_reset] rst_fclk0]
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins rst_fclk0/slowest_sync_clk]
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_fclk0/ext_reset_in]

# gp0 (ps is master) -> list of axi-lite slave interface pins, e.g. {dma/S_AXI_LITE regs/S_AXI}
proc ps7_gp0_to {slaves} {
    set sc [create_bd_cell -type ip -vlnv [ip_vlnv smartconnect] sc_gp0]
    set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI [llength $slaves]] $sc
    connect_bd_intf_net [get_bd_intf_pins ps7/M_AXI_GP0] [get_bd_intf_pins sc_gp0/S00_AXI]
    set i 0
    foreach s $slaves {
        connect_bd_intf_net [get_bd_intf_pins [format sc_gp0/M%02d_AXI $i]] [get_bd_intf_pins $s]
        incr i
    }
    connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins ps7/M_AXI_GP0_ACLK] [get_bd_pins sc_gp0/aclk]
    connect_bd_net [get_bd_pins rst_fclk0/interconnect_aresetn] [get_bd_pins sc_gp0/aresetn]
}

# list of axi master interface pins (dma ports) -> hp0 (ddr)
proc ps7_hp0_from {masters} {
    set sc [create_bd_cell -type ip -vlnv [ip_vlnv smartconnect] sc_hp0]
    set_property -dict [list CONFIG.NUM_SI [llength $masters] CONFIG.NUM_MI {1}] $sc
    set i 0
    foreach m $masters {
        connect_bd_intf_net [get_bd_intf_pins $m] [get_bd_intf_pins [format sc_hp0/S%02d_AXI $i]]
        incr i
    }
    connect_bd_intf_net [get_bd_intf_pins sc_hp0/M00_AXI] [get_bd_intf_pins ps7/S_AXI_HP0]
    connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins ps7/S_AXI_HP0_ACLK] [get_bd_pins sc_hp0/aclk]
    connect_bd_net [get_bd_pins rst_fclk0/interconnect_aresetn] [get_bd_pins sc_hp0/aresetn]
}
