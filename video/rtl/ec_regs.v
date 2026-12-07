`timescale 1ns / 1ps
//axi4-lite register block for ec_core, with the clock crossing to the core clock
//(same file for the dma design, core clock = axi clock, and the hdmi design, core clock = pixel clock)
//
//  0x000 ID        ro  0xEC0D0100
//  0x004 CTRL      rw  [0] enable (1)  [1] freeze  [2] auto shift (1)  [3] split line  [7:4] shift
//                      [8] sync stats (axis: wait for the table before the next frame)  [9] fmt (0 xrgb, 1 yuyv)
//  0x008 ALPHA     rw  [8:0] strength, 256 = full (256)
//  0x00C SMOOTH    rw  [2:0] temporal smoothing, 0 = off
//  0x010 SPLIT     rw  [11:0] pixels with x < split stay original
//  0x014 GEOM      rw  [11:0] width  [27:16] height        (axis wrapper framing)
//  0x018 SLICE     rw  [11:0] lines per output packet (tlast), 0 = whole frame
//  0x01C PREVIEW   wo  any write: send the next complete frame on the preview stream (hdmi design)
//  0x048 RESET     wo  any write: reset the core + stream logic (tables back to 1.0, counters 0)
//  0x020 FRAMES    ro  frames seen
//  0x024 TABLES    ro  tables computed
//  0x028 OVERRUNS  ro  frames that ended while the stats engine was still busy
//  0x02C STATS     ro  [15:0] stats cycles of the last table  [19:16] shift used  [20] table bank  [21] stats busy
//  0x030 SIZE      ro  measured [11:0] width  [27:16] height
//  0x034 PERIOD    ro  core clocks from sof to sof
//  0x038 LATENCY   ro  core clocks from sof in to sof out
//  0x03C NPIX      ro  pixels in the last evaluated frame
//  0x040 AUX0      ro  wrapper specific
//  0x044 AUX1      ro  wrapper specific
//  0x400..0x7FC    ro  lut of the last table, q16.16 (256 words)
//
//crossing: config -> core: every axi write toggles a flag, the core copies the (quasi static) config
//when the synchronised flag changes. status -> axi: the core snapshots all status every 4096 core
//clocks and toggles a flag, the axi side copies the snapshot when it sees the flag change (the
//snapshot is stable for 4096 clocks, so no bit can be caught mid change). lut ram has its own read clock.

module ec_regs
(
    input aclk,
    input aresetn,
    input [11:0] s_axi_awaddr,
    input s_axi_awvalid,
    output reg s_axi_awready,
    input [31:0] s_axi_wdata,
    input [3:0] s_axi_wstrb,
    input s_axi_wvalid,
    output reg s_axi_wready,
    output [1:0] s_axi_bresp,
    output reg s_axi_bvalid,
    input s_axi_bready,
    input [11:0] s_axi_araddr,
    input s_axi_arvalid,
    output reg s_axi_arready,
    output reg [31:0] s_axi_rdata,
    output [1:0] s_axi_rresp,
    output reg s_axi_rvalid,
    input s_axi_rready,
    //core side
    input core_clk,
    input core_rst,
    output reg c_enable,
    output reg c_freeze,
    output reg c_auto_shift,
    output reg c_line,
    output reg [3:0] c_shift,
    output reg c_sync,
    output reg c_fmt,
    output reg [8:0] c_alpha,
    output reg [2:0] c_smooth,
    output reg [11:0] c_split,
    output reg [11:0] c_width,
    output reg [11:0] c_height,
    output reg [11:0] c_slice,
    output reg c_preq,            //one core clock pulse per PREVIEW write
    output reg c_srst,            //one core clock pulse per RESET write
    input [31:0] s_frames,
    input [31:0] s_tables,
    input [31:0] s_overruns,
    input [15:0] s_stats_cycles,
    input [3:0] s_shift,
    input s_tbank,
    input s_busy,
    input [11:0] s_width,
    input [11:0] s_height,
    input [31:0] s_period,
    input [15:0] s_latency,
    input [23:0] s_npix,
    input [31:0] s_aux0,
    input [31:0] s_aux1,
    //lut readback (axi clock)
    output lut_re,
    output [7:0] lut_ra,
    input [31:0] lut_rd
);
    assign s_axi_bresp = 2'b00;
    assign s_axi_rresp = 2'b00;

    //------------------------------------------------------------------------ axi side registers
    reg [31:0] r_ctrl, r_alpha, r_smooth, r_split, r_geom, r_slice;
    reg cfg_t, preq_t, srst_t;
    localparam [31:0] CTRL_RST = 32'h0000_0005;   //enable + auto shift

    reg [11:0] wa;
    reg have_aw, have_w;
    reg [31:0] wd;
    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
            s_axi_bvalid  <= 1'b0;
            have_aw <= 1'b0;
            have_w  <= 1'b0;
            r_ctrl  <= CTRL_RST;
            r_alpha <= 32'd256;
            r_smooth <= 32'd0;
            r_split <= 32'd0;
            r_geom  <= {4'd0, 12'd720, 4'd0, 12'd1280};
            r_slice <= 32'd0;
            cfg_t   <= 1'b0;
            preq_t  <= 1'b0;
            srst_t  <= 1'b0;
        end
        else begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
            if (s_axi_awvalid && !have_aw && !s_axi_awready) begin
                s_axi_awready <= 1'b1;
                wa      <= s_axi_awaddr;
                have_aw <= 1'b1;
            end
            if (s_axi_wvalid && !have_w && !s_axi_wready) begin
                s_axi_wready <= 1'b1;
                wd     <= s_axi_wdata;
                have_w <= 1'b1;
            end
            if (have_aw && have_w && !s_axi_bvalid) begin
                case (wa[11:2])
                    10'h001: r_ctrl   <= wd;
                    10'h002: r_alpha  <= wd;
                    10'h003: r_smooth <= wd;
                    10'h004: r_split  <= wd;
                    10'h005: r_geom   <= wd;
                    10'h006: r_slice  <= wd;
                    10'h007: preq_t   <= ~preq_t;
                    10'h012: srst_t   <= ~srst_t;
                    default: ;
                endcase
                cfg_t        <= ~cfg_t;
                s_axi_bvalid <= 1'b1;
                have_aw      <= 1'b0;
                have_w       <= 1'b0;
            end
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
        end
    end

    //------------------------------------------------------------------------ config -> core
    (* ASYNC_REG = "TRUE" *) reg [2:0] cfg_sync, preq_sync, srst_sync;
    always @(posedge core_clk) begin
        preq_sync <= {preq_sync[1:0], preq_t};
        srst_sync <= {srst_sync[1:0], srst_t};
        c_preq <= !core_rst && (preq_sync[2] != preq_sync[1]);
        c_srst <= !core_rst && (srst_sync[2] != srst_sync[1]);
        if (core_rst) begin
            cfg_sync <= 3'b000;
            c_enable <= 1'b1; c_freeze <= 1'b0; c_auto_shift <= 1'b1; c_line <= 1'b0;
            c_shift <= 4'd0; c_sync <= 1'b0; c_fmt <= 1'b0;
            c_alpha <= 9'd256; c_smooth <= 3'd0; c_split <= 12'd0;
            c_width <= 12'd1280; c_height <= 12'd720; c_slice <= 12'd0;
        end
        else begin
            cfg_sync <= {cfg_sync[1:0], cfg_t};
            if (cfg_sync[2] != cfg_sync[1]) begin
                c_enable     <= r_ctrl[0];
                c_freeze     <= r_ctrl[1];
                c_auto_shift <= r_ctrl[2];
                c_line       <= r_ctrl[3];
                c_shift      <= r_ctrl[7:4];
                c_sync       <= r_ctrl[8];
                c_fmt        <= r_ctrl[9];
                c_alpha      <= (r_alpha[15:0] > 16'd256) ? 9'd256 : r_alpha[8:0];
                c_smooth     <= r_smooth[2:0];
                c_split      <= r_split[11:0];
                c_width      <= r_geom[11:0];
                c_height     <= r_geom[27:16];
                c_slice      <= r_slice[11:0];
            end
        end
    end

    //------------------------------------------------------------------------ status -> axi
    reg [11:0] snap_cnt;
    reg snap_t;
    reg [31:0] h_frames, h_tables, h_overruns, h_stats, h_size, h_period, h_latency, h_npix, h_aux0, h_aux1;
    always @(posedge core_clk) begin
        if (core_rst) begin
            snap_cnt <= 12'd0;
            snap_t   <= 1'b0;
        end
        else begin
            snap_cnt <= snap_cnt + 1'b1;
            if (snap_cnt == 12'd0) begin
                h_frames   <= s_frames;
                h_tables   <= s_tables;
                h_overruns <= s_overruns;
                h_stats    <= {10'd0, s_busy, s_tbank, s_shift, s_stats_cycles};
                h_size     <= {4'd0, s_height, 4'd0, s_width};
                h_period   <= s_period;
                h_latency  <= {16'd0, s_latency};
                h_npix     <= {8'd0, s_npix};
                h_aux0     <= s_aux0;
                h_aux1     <= s_aux1;
            end
            else if (snap_cnt == 12'd8) snap_t <= ~snap_t;   //toggle after the copy settled
        end
    end

    (* ASYNC_REG = "TRUE" *) reg [2:0] snap_sync;
    reg [31:0] a_frames, a_tables, a_overruns, a_stats, a_size, a_period, a_latency, a_npix, a_aux0, a_aux1;
    always @(posedge aclk) begin
        if (!aresetn) begin
            snap_sync <= 3'b000;
            a_frames <= 0; a_tables <= 0; a_overruns <= 0; a_stats <= 0; a_size <= 0;
            a_period <= 0; a_latency <= 0; a_npix <= 0; a_aux0 <= 0; a_aux1 <= 0;
        end
        else begin
            snap_sync <= {snap_sync[1:0], snap_t};
            if (snap_sync[2] != snap_sync[1]) begin
                a_frames <= h_frames; a_tables <= h_tables; a_overruns <= h_overruns;
                a_stats <= h_stats; a_size <= h_size; a_period <= h_period;
                a_latency <= h_latency; a_npix <= h_npix; a_aux0 <= h_aux0; a_aux1 <= h_aux1;
            end
        end
    end

    //------------------------------------------------------------------------ reads
    //register reads answer 1 clock after arready, lut reads 2 clocks (ram latency)
    reg [11:0] ra;
    reg [1:0] rphase;      //0 idle, 1 lut wait, 2 lut data
    assign lut_re = (rphase == 2'd1);
    assign lut_ra = ra[9:2];

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_arready <= 1'b0;
            s_axi_rvalid  <= 1'b0;
            rphase        <= 2'd0;
        end
        else begin
            s_axi_arready <= 1'b0;
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
            if (rphase == 2'd1) rphase <= 2'd2;
            else if (rphase == 2'd2) begin
                s_axi_rdata  <= lut_rd;
                s_axi_rvalid <= 1'b1;
                rphase       <= 2'd0;
            end
            else if (s_axi_arvalid && !s_axi_arready && !s_axi_rvalid) begin
                s_axi_arready <= 1'b1;
                ra <= s_axi_araddr;
                if (s_axi_araddr[10]) rphase <= 2'd1;
                else begin
                    s_axi_rvalid <= 1'b1;
                    case (s_axi_araddr[11:2])
                        10'h000: s_axi_rdata <= 32'hEC0D0100;
                        10'h001: s_axi_rdata <= r_ctrl;
                        10'h002: s_axi_rdata <= r_alpha;
                        10'h003: s_axi_rdata <= r_smooth;
                        10'h004: s_axi_rdata <= r_split;
                        10'h005: s_axi_rdata <= r_geom;
                        10'h006: s_axi_rdata <= r_slice;
                        10'h008: s_axi_rdata <= a_frames;
                        10'h009: s_axi_rdata <= a_tables;
                        10'h00A: s_axi_rdata <= a_overruns;
                        10'h00B: s_axi_rdata <= a_stats;
                        10'h00C: s_axi_rdata <= a_size;
                        10'h00D: s_axi_rdata <= a_period;
                        10'h00E: s_axi_rdata <= a_latency;
                        10'h00F: s_axi_rdata <= a_npix;
                        10'h010: s_axi_rdata <= a_aux0;
                        10'h011: s_axi_rdata <= a_aux1;
                        default: s_axi_rdata <= 32'd0;
                    endcase
                end
            end
        end
    end
endmodule
