`timescale 1ns / 1ps
//real-time exposure correction core, one pixel per clock, never stalls
//
//pixel path (fixed latency, valid travels with the data):
//  s1  input regs, x position, frame bookkeeping (histogram bank swap, table bank swap)
//  s2  V = max(r,g,b) -> histogram read-modify-write + gain table read
//  s3  gain[V] (q8.10) out of the table
//  s4  r*g, g*g, b*g
//  s5  (c*gain + 512) >> 10, clip to 255, then bypass / split screen / split line -> out
//scaling r,g,b by the same gain keeps hue and saturation and makes V' = V*lut[V]/V = lut[V],
//so this is the hsv round trip of ec_tool.py without any hsv hardware.
//
//frame flow: frame N counts into histogram bank A. at the end of frame N (in_eof pulse, or the
//sof of frame N+1 if no eof came) the banks swap and ec_stats turns bank A into a new gain table in
//the shadow table bank (~14k clocks, fits in the vertical blanking of 720p60 ~4x). the next sof
//after the table is ready swaps the table banks, so frame N+1 is corrected with the statistics of
//frame N. if a frame ends while the stats engine is still busy the histogram just keeps counting
//(two frames merged) and st_overruns counts it.
//
//after reset: 256 clocks init (both gain banks = 1.0, both histogram banks = 0), video passes
//through unchanged meanwhile.

module ec_core #(parameter HIST_W = 22, XW = 12)
(
    input clk,
    input rst,
    //video in, {r,g,b}. sof on the first pixel of a frame, eol on the last pixel of each line
    input in_valid,
    input in_sof,
    input in_eol,
    input [23:0] in_rgb,
    input in_eof,                 //optional pulse, any time after the last pixel of a frame
    //video out, LAT clocks later
    output reg out_valid,
    output reg out_sof,
    output reg out_eol,
    output reg [23:0] out_rgb,
    //config
    input cfg_enable,             //0 = bypass
    input cfg_freeze,             //keep the current table
    input cfg_auto_shift,
    input [3:0] cfg_shift,
    input [8:0] cfg_alpha,        //strength, 256 = full
    input [2:0] cfg_smooth,       //temporal smoothing, 0 = off
    input [XW-1:0] cfg_split,     //pixels with x < split stay original
    input cfg_line,               //draw a 2 px white line at the split
    //status
    output stats_busy,
    output init_busy,
    output reg [31:0] st_frames,
    output reg [31:0] st_tables,
    output reg [31:0] st_overruns,
    output [15:0] st_stats_cycles,
    output [3:0] st_shift,
    output reg [23:0] st_npix,
    output reg [XW-1:0] st_width,
    output reg [XW-1:0] st_height,
    output reg [31:0] st_period,
    output reg [15:0] st_latency,
    output st_tbank,
    //lut readback, own clock (axi side)
    input lut_clk,
    input lut_re,
    input [7:0] lut_ra,
    output [31:0] lut_rd
);
    localparam [18:0] G_ONE = 19'd1024;

    //---------------------------------------------------------------------------------- init
    reg [8:0] init_cnt;
    assign init_busy = !init_cnt[8];
    always @(posedge clk) begin
        if (rst) init_cnt <= 9'd0;
        else if (init_busy) init_cnt <= init_cnt + 1'b1;
    end

    //---------------------------------------------------------------------------------- s1
    reg [XW-1:0] xcnt;
    wire [XW-1:0] x_in = in_sof ? {XW{1'b0}} : xcnt;
    always @(posedge clk) begin
        if (rst) xcnt <= 0;
        else if (in_valid) xcnt <= in_eol ? {XW{1'b0}} : x_in + 1'b1;
    end

    reg v1, sof1, eol1, eof1;
    reg [23:0] rgb1;
    reg [XW-1:0] x1;
    always @(posedge clk) begin
        if (rst) begin
            v1   <= 1'b0;
            eof1 <= 1'b0;
        end
        else begin
            v1   <= in_valid;
            eof1 <= in_eof;
        end
        sof1 <= in_sof;
        eol1 <= in_eol;
        rgb1 <= in_rgb;
        x1   <= x_in;
    end

    //frame bookkeeping
    reg hbank, tbank, table_ready, eof_seen;
    reg [23:0] npix_cur;
    wire stats_done;
    wire g_we;
    wire [7:0] g_a;
    wire [18:0] g_d;
    wire px1 = v1 & ~init_busy;
    wire frame_end = (eof1 | (v1 & sof1 & ~eof_seen)) & (npix_cur != 0);
    wire h_swap  = frame_end & ~stats_busy & ~init_busy;
    wire overrun = frame_end &  stats_busy;
    wire t_swap  = v1 & sof1 & table_ready & ~cfg_freeze;
    wire hb_px = h_swap ? ~hbank : hbank;
    wire tb_px = t_swap ? ~tbank : tbank;
    assign st_tbank = tbank;

    always @(posedge clk) begin
        if (rst) begin
            hbank       <= 1'b0;
            tbank       <= 1'b0;
            table_ready <= 1'b0;
            eof_seen    <= 1'b0;
            npix_cur    <= 24'd0;
            st_frames   <= 32'd0;
            st_tables   <= 32'd0;
            st_overruns <= 32'd0;
            st_npix     <= 24'd0;
        end
        else begin
            hbank <= hb_px;
            tbank <= tb_px;
            //the shadow bank is complete from 'done' until the engine starts overwriting it
            if (t_swap | g_we)   table_ready <= 1'b0;
            if (stats_done)      table_ready <= 1'b1;
            if (eof1)            eof_seen <= 1'b1;
            else if (v1 & sof1)  eof_seen <= 1'b0;
            npix_cur <= (h_swap ? 24'd0 : npix_cur) + (px1 && npix_cur != 24'hFFFFFF);
            if (h_swap)     st_npix <= npix_cur;
            if (v1 & sof1)  st_frames <= st_frames + 1'b1;
            if (stats_done) st_tables <= st_tables + 1'b1;
            if (overrun)    st_overruns <= st_overruns + 1'b1;
        end
    end

    //geometry / timing measurements
    reg [XW-1:0] lines;
    reg [31:0] pcnt;
    reg [15:0] lcnt;
    always @(posedge clk) begin
        if (rst) begin
            lines <= 0; st_width <= 0; st_height <= 0;
            pcnt <= 32'd0; st_period <= 32'd0; lcnt <= 16'hFFFF; st_latency <= 16'd0;
        end
        else begin
            if (v1 & eol1) st_width <= x1 + 1'b1;
            if (v1 & sof1) begin
                st_height <= lines;
                lines     <= eol1 ? 1 : 0;
            end
            else if (v1 & eol1) lines <= lines + 1'b1;
            if (v1 & sof1) begin
                st_period <= pcnt;
                pcnt      <= 32'd1;
            end
            else if (pcnt != 32'hFFFFFFFF) pcnt <= pcnt + 1'b1;
            //latency: input sof (s1) -> output sof
            if (v1 & sof1) lcnt <= 16'd1;
            else if (lcnt != 16'hFFFF) lcnt <= lcnt + 1'b1;
            if (out_valid & out_sof) st_latency <= lcnt;
        end
    end

    //---------------------------------------------------------------------------------- s2
    reg v2, sof2, eol2, tb2, hb2;
    reg [23:0] rgb2;
    reg [7:0] V2;
    reg [XW-1:0] x2;
    wire [7:0] r1 = rgb1[23:16], g1 = rgb1[15:8], b1 = rgb1[7:0];
    wire [7:0] mx_rg = (r1 > g1) ? r1 : g1;
    always @(posedge clk) begin
        if (rst) v2 <= 1'b0;
        else     v2 <= v1;
        sof2 <= sof1; eol2 <= eol1; rgb2 <= rgb1; x2 <= x1;
        V2   <= (mx_rg > b1) ? mx_rg : b1;
        tb2  <= tb_px;
        hb2  <= hb_px;
    end

    //histogram
    wire st_hre, st_hwe;
    wire [7:0] st_hra, st_hwa;
    wire [HIST_W-1:0] st_hq;
    ec_hist #(HIST_W) u_hist(.clk(clk), .rst(rst),
        .px_valid(v2 & ~init_busy), .px_v(V2), .px_bank(hb2),
        .st_bank(~hbank), .st_re(st_hre), .st_ra(st_hra), .st_q(st_hq),
        .st_we(st_hwe), .st_wa(st_hwa),
        .init_we(init_busy), .init_a(init_cnt[7:0]));

    //stats engine (writes the bank the pixels are not reading)
    wire l_we;
    wire [7:0] l_a;
    wire [31:0] l_d;
    ec_stats #(HIST_W) u_stats(.clk(clk), .rst(rst), .start(h_swap), .npix(npix_cur),
        .cfg_auto_shift(cfg_auto_shift), .cfg_shift(cfg_shift), .cfg_alpha(cfg_alpha),
        .cfg_smooth(cfg_smooth),
        .hist_re(st_hre), .hist_ra(st_hra), .hist_q(st_hq), .hist_we(st_hwe), .hist_wa(st_hwa),
        .gain_we(g_we), .gain_a(g_a), .gain_d(g_d), .lut_we(l_we), .lut_a(l_a), .lut_d(l_d),
        .busy(stats_busy), .done(stats_done), .shift_used(st_shift), .cycles(st_stats_cycles));

    //gain tables: bank 0/1, pixels read tb2, stats write ~tbank, init writes 1.0 to both
    wire [18:0] gq0, gq1;
    wire gw0 = init_busy | (g_we &  tbank);     //shadow bank = the one tbank does not point at
    wire gw1 = init_busy | (g_we & ~tbank);
    wire [7:0]  gwa = init_busy ? init_cnt[7:0] : g_a;
    wire [18:0] gwd = init_busy ? G_ONE : g_d;
    sram_1r1w #(19, 256) u_g0(.clk(clk), .we(gw0), .waddr(gwa), .wdata(gwd),
                              .re(v2 & ~tb2), .raddr(V2), .rdata(gq0));
    sram_1r1w #(19, 256) u_g1(.clk(clk), .we(gw1), .waddr(gwa), .wdata(gwd),
                              .re(v2 &  tb2), .raddr(V2), .rdata(gq1));

    //lut readback
    ram_2c #(32, 256) u_lut(.wclk(clk), .we(l_we), .waddr(l_a), .wdata(l_d),
                            .rclk(lut_clk), .re(lut_re), .raddr(lut_ra), .rdata(lut_rd));

    //---------------------------------------------------------------------------------- s3
    reg v3, sof3, eol3, tb3;
    reg [23:0] rgb3;
    reg [XW-1:0] x3;
    always @(posedge clk) begin
        if (rst) v3 <= 1'b0;
        else     v3 <= v2;
        sof3 <= sof2; eol3 <= eol2; rgb3 <= rgb2; x3 <= x2; tb3 <= tb2;
    end
    wire [18:0] gain3 = tb3 ? gq1 : gq0;

    //---------------------------------------------------------------------------------- s4
    reg v4, sof4, eol4, orig4, line4;
    reg [23:0] rgb4;
    reg [26:0] pr4, pg4, pb4;
    always @(posedge clk) begin
        if (rst) v4 <= 1'b0;
        else     v4 <= v3;
        sof4 <= sof3; eol4 <= eol3; rgb4 <= rgb3;
        pr4  <= rgb3[23:16] * gain3;
        pg4  <= rgb3[15:8]  * gain3;
        pb4  <= rgb3[7:0]   * gain3;
        orig4 <= !cfg_enable || init_busy || (x3 < cfg_split);
        line4 <= cfg_line && (cfg_split != 0) && ((x3 == cfg_split) || (x3 + 1'b1 == cfg_split));
    end

    //---------------------------------------------------------------------------------- s5
    function automatic [7:0] sat8(input [26:0] p);
        reg [26:0] t;
        begin
            t = (p + 27'd512) >> 10;
            sat8 = (|t[26:8]) ? 8'hFF : t[7:0];
        end
    endfunction

    wire [7:0] cr5 = sat8(pr4), cg5 = sat8(pg4), cb5 = sat8(pb4);
    always @(posedge clk) begin
        if (rst) out_valid <= 1'b0;
        else     out_valid <= v4;
        out_sof <= sof4;
        out_eol <= eol4;
        if (line4)      out_rgb <= 24'hFFFFFF;
        else if (orig4) out_rgb <= rgb4;
        else            out_rgb <= {cr5, cg5, cb5};
    end
endmodule
