`timescale 1ns / 1ps
//exposure correction for the hdmi path, module reference in video/vivado/bd_ec_hdmi.tcl:
//  dvi2rgb (hdmi in) -> vid_in -> ec_hdmi_io -> ec_core -> ec_hdmi_io -> vid_out -> rgb2dvi (hdmi out)
//                                                     \-> ec_preview -> m_axis (pixel clock) -> fifo -> dma
//registers (ec_regs) in the axi clock domain, everything else on the recovered pixel clock.
//aux status: AUX0 = preview frames sent, AUX1 = [31] pixel clock locked, [30:0] preview beats dropped

module ec_hdmi_top
(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET aresetn" *)
    input aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input aresetn,
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 pclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF m_axis_preview" *)
    input pclk,
    input plocked,

    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_in DATA" *)
    input [23:0] vid_in_data,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_in ACTIVE_VIDEO" *)
    input vid_in_de,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_in HSYNC" *)
    input vid_in_hs,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_in VSYNC" *)
    input vid_in_vs,

    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_out DATA" *)
    output [23:0] vid_out_data,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_out ACTIVE_VIDEO" *)
    output vid_out_de,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_out HSYNC" *)
    output vid_out_hs,
    (* X_INTERFACE_INFO = "xilinx.com:interface:vid_io:1.0 vid_out VSYNC" *)
    output vid_out_vs,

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

    output [31:0] m_axis_preview_tdata,
    output m_axis_preview_tvalid,
    input m_axis_preview_tready,
    output m_axis_preview_tlast
);
    //pixel domain reset: held while the pixel clock is not locked
    (* ASYNC_REG = "TRUE" *) reg [2:0] lk;
    reg prst_lock;
    always @(posedge pclk) begin
        lk <= {lk[1:0], plocked};
        prst_lock <= !lk[2];
    end
    wire c_srst;
    wire prst = prst_lock | c_srst;

    wire c_enable, c_freeze, c_auto_shift, c_line, c_sync, c_fmt, c_preq;
    wire [3:0] c_shift;
    wire [8:0] c_alpha;
    wire [2:0] c_smooth;
    wire [11:0] c_split, c_width, c_height, c_slice;

    wire in_valid, in_sof, in_eol, in_eof;
    wire [23:0] in_rgb;
    wire out_valid, out_sof, out_eol;
    wire [23:0] out_rgb;
    wire stats_busy, init_busy, st_tbank;
    wire [31:0] st_frames, st_tables, st_overruns, st_period, pv_frames, pv_drops;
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
        .core_clk(pclk), .core_rst(prst_lock),
        .c_enable(c_enable), .c_freeze(c_freeze), .c_auto_shift(c_auto_shift), .c_line(c_line),
        .c_shift(c_shift), .c_sync(c_sync), .c_fmt(c_fmt), .c_alpha(c_alpha), .c_smooth(c_smooth),
        .c_split(c_split), .c_width(c_width), .c_height(c_height), .c_slice(c_slice),
        .c_preq(c_preq), .c_srst(c_srst),
        .s_frames(st_frames), .s_tables(st_tables), .s_overruns(st_overruns),
        .s_stats_cycles(st_stats_cycles), .s_shift(st_shift), .s_tbank(st_tbank), .s_busy(stats_busy),
        .s_width(st_width), .s_height(st_height), .s_period(st_period), .s_latency(st_latency),
        .s_npix(st_npix), .s_aux0(pv_frames), .s_aux1({!prst_lock, pv_drops[30:0]}),
        .lut_re(lut_re), .lut_ra(lut_ra), .lut_rd(lut_rd));

    ec_hdmi_io u_hdmi(.pclk(pclk), .prst(prst),
        .in_rbg(vid_in_data), .in_de(vid_in_de), .in_hs(vid_in_hs), .in_vs(vid_in_vs),
        .out_rbg(vid_out_data), .out_de(vid_out_de), .out_hs(vid_out_hs), .out_vs(vid_out_vs),
        .c_valid(in_valid), .c_sof(in_sof), .c_eol(in_eol), .c_rgb(in_rgb), .c_eof(in_eof),
        .c_out_valid(out_valid), .c_out_rgb(out_rgb));

    ec_core u_core(.clk(pclk), .rst(prst),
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

    ec_preview u_pv(.clk(pclk), .rst(prst), .req(c_preq), .cfg_width(c_width), .cfg_height(c_height),
        .in_valid(out_valid), .in_sof(out_sof), .in_eol(out_eol), .in_rgb(out_rgb),
        .m_tdata(m_axis_preview_tdata), .m_tvalid(m_axis_preview_tvalid), .m_tready(m_axis_preview_tready),
        .m_tlast(m_axis_preview_tlast), .st_frames(pv_frames), .st_drops(pv_drops));
endmodule
