`timescale 1ns / 1ps
//exposure correction for the dma path: axi-lite registers (ec_regs) + axi-stream in/out (ec_axis)
//around ec_core, one clock. used as a module reference in video/vivado/bd_ec_dma.tcl:
//  dma mm2s -> s_axis -> ec_axis -> ec_core -> ec_axis -> m_axis -> dma s2mm

module ec_dma_top
(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:s_axis:m_axis, ASSOCIATED_RESET aresetn" *)
    input aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input aresetn,

    input [11:0] s_axi_awaddr,
    input s_axi_awvalid,
    output s_axi_awready,
    input [31:0] s_axi_wdata,
    input [3:0] s_axi_wstrb,
    input s_axi_wvalid,
    output s_axi_wready,
    output [1:0] s_axi_bresp,
    output s_axi_bvalid,
    input s_axi_bready,
    input [11:0] s_axi_araddr,
    input s_axi_arvalid,
    output s_axi_arready,
    output [31:0] s_axi_rdata,
    output [1:0] s_axi_rresp,
    output s_axi_rvalid,
    input s_axi_rready,

    input [31:0] s_axis_tdata,
    input s_axis_tvalid,
    output s_axis_tready,
    input s_axis_tlast,

    output [31:0] m_axis_tdata,
    output m_axis_tvalid,
    input m_axis_tready,
    output m_axis_tlast
);
    reg rst_axi;
    always @(posedge aclk) rst_axi <= !aresetn;
    wire c_srst;
    wire rst = rst_axi | c_srst;      //RESET register: core + stream logic, the registers keep their values

    wire c_enable, c_freeze, c_auto_shift, c_line, c_sync, c_fmt;
    wire [3:0] c_shift;
    wire [8:0] c_alpha;
    wire [2:0] c_smooth;
    wire [11:0] c_split, c_width, c_height, c_slice;

    wire in_valid, in_sof, in_eol, in_eof;
    wire [23:0] in_rgb;
    wire out_valid, out_sof, out_eol;
    wire [23:0] out_rgb;
    wire stats_busy, init_busy, st_tbank;
    wire [31:0] st_frames, st_tables, st_overruns, st_period, st_beats_in, st_beats_out;
    wire [15:0] st_stats_cycles, st_latency;
    wire [3:0] st_shift;
    wire [23:0] st_npix;
    wire [11:0] st_width, st_height;
    wire lut_re;
    wire [7:0] lut_ra;
    wire [31:0] lut_rd;

    ec_regs u_regs(.aclk(aclk), .aresetn(aresetn),
        .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
        .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid),
        .s_axi_wready(s_axi_wready), .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid),
        .s_axi_bready(s_axi_bready), .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid),
        .s_axi_arready(s_axi_arready), .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
        .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
        .core_clk(aclk), .core_rst(rst_axi),
        .c_enable(c_enable), .c_freeze(c_freeze), .c_auto_shift(c_auto_shift), .c_line(c_line),
        .c_shift(c_shift), .c_sync(c_sync), .c_fmt(c_fmt), .c_alpha(c_alpha), .c_smooth(c_smooth),
        .c_split(c_split), .c_width(c_width), .c_height(c_height), .c_slice(c_slice),
        .c_preq(), .c_srst(c_srst),
        .s_frames(st_frames), .s_tables(st_tables), .s_overruns(st_overruns),
        .s_stats_cycles(st_stats_cycles), .s_shift(st_shift), .s_tbank(st_tbank), .s_busy(stats_busy),
        .s_width(st_width), .s_height(st_height), .s_period(st_period), .s_latency(st_latency),
        .s_npix(st_npix), .s_aux0(st_beats_in), .s_aux1(st_beats_out),
        .lut_re(lut_re), .lut_ra(lut_ra), .lut_rd(lut_rd));

    ec_axis u_axis(.clk(aclk), .rst(rst),
        .s_tdata(s_axis_tdata), .s_tvalid(s_axis_tvalid), .s_tready(s_axis_tready), .s_tlast(s_axis_tlast),
        .m_tdata(m_axis_tdata), .m_tvalid(m_axis_tvalid), .m_tready(m_axis_tready), .m_tlast(m_axis_tlast),
        .cfg_fmt(c_fmt), .cfg_sync(c_sync), .cfg_width(c_width), .cfg_height(c_height), .cfg_slice(c_slice),
        .c_valid(in_valid), .c_sof(in_sof), .c_eol(in_eol), .c_rgb(in_rgb), .c_eof(in_eof),
        .c_out_valid(out_valid), .c_out_sof(out_sof), .c_out_eol(out_eol), .c_out_rgb(out_rgb),
        .c_stats_busy(stats_busy), .st_beats_in(st_beats_in), .st_beats_out(st_beats_out));

    ec_core u_core(.clk(aclk), .rst(rst),
        .in_valid(in_valid), .in_sof(in_sof), .in_eol(in_eol), .in_rgb(in_rgb), .in_eof(in_eof),
        .out_valid(out_valid), .out_sof(out_sof), .out_eol(out_eol), .out_rgb(out_rgb),
        .cfg_enable(c_enable), .cfg_freeze(c_freeze), .cfg_auto_shift(c_auto_shift), .cfg_shift(c_shift),
        .cfg_alpha(c_alpha), .cfg_smooth(c_smooth), .cfg_split(c_split), .cfg_line(c_line),
        .stats_busy(stats_busy), .init_busy(init_busy),
        .st_frames(st_frames), .st_tables(st_tables), .st_overruns(st_overruns),
        .st_stats_cycles(st_stats_cycles), .st_shift(st_shift), .st_npix(st_npix),
        .st_width(st_width), .st_height(st_height), .st_period(st_period), .st_latency(st_latency),
        .st_tbank(st_tbank),
        .lut_clk(aclk), .lut_re(lut_re), .lut_ra(lut_ra), .lut_rd(lut_rd));
endmodule
