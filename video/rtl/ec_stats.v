`timescale 1ns / 1ps
//statistics engine: one finished histogram bank -> new gain table (+ the lut for readback)
//runs while the next frame is already streaming in (ping-pong histogram), ~14k clocks per frame
//
//  DRAIN    3 clocks, the last read-modify-writes of the frame land in the bank
//  (sweeps: ram read -> bank mux / shift / saturate register -> minmax or weighting)
//  MINMAX   sweep 256 bins -> min / max                       (minmax_scan, unchanged)
//  WEIGHT   sweep 256 bins -> weighted pdf -> running sum -> cum ram, and clear the bank
//           behind the read (read-first ram: read + write 0 on the same address/clock)
//  then per bin k = 0..255:
//  CDF      cum[k] / total                                    (seq_div, 18 clocks)
//  TF       lut[k] = 256^cdf * k^(1-cdf), q16.16              (final_transformation, 4 clocks)
//  GAIN     g = lut[k] / k in q8.10 (lut / (k<<6))            (udiv_seq, 25 clocks)
//  BLEND    strength: g = (g*alpha + 1.0*(256-alpha)) >> 8    (alpha 0..256 = 0..1.0)
//  SMOOTH   per-bin iir over frames on g<<8: s += (g<<8 - s) >>> k  (k = 0: off)
//           -> gain table (shadow bank) + lut readback ram
//
//histogram scaling (option a): counts are W bits, the weighting math is 16 bit like before.
//bins are read as min(count >> shift, 65535). auto shift = max(0, bitlength(npix) - 16), so a
//full frame always fits in 16 bits (720p: 921600 px -> shift 4).
//the reused modules (pdf_w_l_v2, seq_div, final_transformation, minmax_scan) are not modified,
//so the lut is bit-exact to exposure_folded's hw_model for the scaled histogram.

module ec_stats #(parameter W = 22)
(
    input clk,
    input rst,
    input start,
    input [23:0] npix,
    input cfg_auto_shift,
    input [3:0] cfg_shift,
    input [8:0] cfg_alpha,
    input [2:0] cfg_smooth,
    //histogram bank under evaluation
    output hist_re,
    output [7:0] hist_ra,
    input [W-1:0] hist_q,
    output hist_we,
    output [7:0] hist_wa,
    //results
    output reg gain_we,
    output reg [7:0] gain_a,
    output reg [18:0] gain_d,
    output reg lut_we,
    output reg [7:0] lut_a,
    output reg [31:0] lut_d,
    output busy,
    output reg done,
    output reg [3:0] shift_used,
    output reg [15:0] cycles
);
    localparam S_IDLE = 4'd0, S_DRAIN = 4'd1, S_MINMAX = 4'd2, S_WEIGHT = 4'd3,
               S_CDF_RD = 4'd4, S_CDF_REQ = 4'd5, S_CDF_WAIT = 4'd6, S_TF_WAIT = 4'd7,
               S_GDIV = 4'd8, S_GDIV_WAIT = 4'd9, S_BLEND = 4'd10, S_SMOOTH = 4'd11, S_NEXT = 4'd12;

    reg [3:0] state;
    reg [8:0] bin;            //bin[8] = all 256 reads issued
    reg [1:0] drain;
    reg [8:0] alpha;
    reg [2:0] sk;
    reg s_valid;              //smoothing state holds a previous table

    assign busy = (state != S_IDLE);

    //auto shift from the pixel count of the frame
    function [3:0] auto_shift(input [23:0] n);
        integer i;
        reg [4:0] bl;
        begin
            bl = 0;
            for (i = 0; i < 24; i = i + 1)
                if (n[i]) bl = i + 1;
            auto_shift = (bl > 16) ? (bl - 16) : 4'd0;
        end
    endfunction

    //----------------------------------------------------------------------------------------
    //sweeps: histogram read, 1 clock ram latency
    wire sweep_mm = (state == S_MINMAX) && !bin[8];
    wire sweep_w  = (state == S_WEIGHT) && !bin[8];
    assign hist_re = sweep_mm | sweep_w;
    assign hist_ra = bin[7:0];
    assign hist_we = sweep_w;          //clear behind the last read of this bank
    assign hist_wa = bin[7:0];

    reg mm_v1, w_v1, mm_v2, w_v2;
    reg [7:0] a1, a2;
    reg [15:0] pdf16;
    //bank mux + shift + saturation get their own clock (hist ram -> pdf16 register)
    wire [W-1:0] hq_sh = hist_q >> shift_used;
    always @(posedge clk) begin
        if (rst) begin
            mm_v1 <= 1'b0; w_v1 <= 1'b0; mm_v2 <= 1'b0; w_v2 <= 1'b0;
        end
        else begin
            mm_v1 <= sweep_mm; w_v1 <= sweep_w;
            mm_v2 <= mm_v1;    w_v2 <= w_v1;
        end
        a1 <= bin[7:0];
        a2 <= a1;
        pdf16 <= (|hq_sh[W-1:16]) ? 16'hFFFF : hq_sh[15:0];
    end

    wire [15:0] pdf_max, pdf_min;
    minmax_scan u_mm(.clk(clk), .init(state == S_DRAIN), .valid(mm_v2), .data(pdf16),
                     .pdf_max(pdf_max), .pdf_min(pdf_min));
    wire mm_done = mm_v2 && (a2 == 8'd255);

    wire pw_v;
    wire [7:0] pw_a;
    wire [31:0] pw_val;
    pdf_w_l_v2 u_w(.clk(clk), .rst(rst), .valid_in(w_v2), .addr_in(a2),
                   .pdf_max(pdf_max), .pdf_min(pdf_min), .pdf_l(pdf16),
                   .valid_out(pw_v), .addr_out(pw_a), .pdf_w(pw_val));

    //running sum -> cum ram, after bin 255 'cum' = total
    reg [31:0] cum;
    reg cum_v;
    reg [7:0] cum_a;
    always @(posedge clk) begin
        if (rst) cum_v <= 1'b0;
        else     cum_v <= pw_v;
        cum_a <= pw_a;
        if (state == S_DRAIN) cum <= 32'd0;
        else if (pw_v)        cum <= cum + pw_val;
    end
    wire w_done = cum_v && (cum_a == 8'd255);

    wire [31:0] cum_q;
    sram_1r1w #(32, 256) u_cum(.clk(clk), .we(cum_v), .waddr(cum_a), .wdata(cum),
                               .re(state == S_CDF_RD), .raddr(bin[7:0]), .rdata(cum_q));

    //----------------------------------------------------------------------------------------
    //per bin: cdf -> lut -> gain
    wire div_ack;
    wire [16:0] cdf_q;
    seq_div u_div(.clk(clk), .rst(rst), .req(state == S_CDF_REQ), .num(cum_q), .den(cum),
                  .ack(div_ack), .quot(cdf_q));

    wire tf_v;
    wire [7:0] tf_a;
    wire [31:0] tf_val;
    final_transformation u_tf(.clk(clk), .rst(rst), .valid_in(div_ack), .addr_in(bin[7:0]),
                              .T_l({8'd0, bin[7:0]}), .cdf_l(cdf_q),
                              .valid_out(tf_v), .addr_out(tf_a), .transformed_val(tf_val));

    reg [31:0] lut_k;
    wire gd_done;
    wire [24:0] gd_q;
    udiv_seq #(25, 14) u_gdiv(.clk(clk), .rst(rst), .start(state == S_GDIV),
                              .num(lut_k[24:0]), .den({bin[7:0], 6'd0}),
                              .done(gd_done), .quot(gd_q));

    //smoothing state ram, s = gain << 8 (27 bits). read issued with the cum read, used in S_SMOOTH
    wire [26:0] s_q;
    reg s_we;
    reg [26:0] s_wd;
    sram_1r1w #(27, 256) u_state(.clk(clk), .we(s_we), .waddr(bin[7:0]), .wdata(s_wd),
                                 .re(state == S_CDF_RD), .raddr(bin[7:0]), .rdata(s_q));

    reg [18:0] g_raw, g_bl;
    wire [18:0] g_div = (|gd_q[24:19]) ? 19'h7FFFF : gd_q[18:0];
    wire [27:0] bl_sum = g_raw * alpha + 19'd1024 * (9'd256 - alpha);

    wire [26:0] tgt = {g_bl, 8'd0};
    wire signed [27:0] diff = $signed({1'b0, tgt}) - $signed({1'b0, s_q});
    wire signed [27:0] step = diff >>> sk;
    wire [26:0] s_new = (!s_valid || sk == 3'd0) ? tgt : (s_q + step[26:0]);

    always @(posedge clk) begin
        if (rst) begin
            state   <= S_IDLE;
            bin     <= 9'd0;
            done    <= 1'b0;
            gain_we <= 1'b0;
            lut_we  <= 1'b0;
            s_we    <= 1'b0;
            s_valid <= 1'b0;
            cycles  <= 16'd0;
            shift_used <= 4'd0;
        end
        else begin
            done    <= 1'b0;
            gain_we <= 1'b0;
            lut_we  <= 1'b0;
            s_we    <= 1'b0;
            if (busy && cycles != 16'hFFFF) cycles <= cycles + 1'b1;

            case (state)
                S_IDLE: if (start) begin
                    alpha      <= (cfg_alpha > 9'd256) ? 9'd256 : cfg_alpha;
                    sk         <= cfg_smooth;
                    shift_used <= cfg_auto_shift ? auto_shift(npix) : cfg_shift;
                    cycles     <= 16'd1;
                    drain      <= 2'd0;
                    state      <= S_DRAIN;
                end

                S_DRAIN: begin
                    drain <= drain + 1'b1;
                    if (drain == 2'd2) begin
                        bin   <= 9'd0;
                        state <= S_MINMAX;
                    end
                end

                S_MINMAX: begin
                    if (!bin[8]) bin <= bin + 1'b1;
                    if (mm_done) begin
                        bin   <= 9'd0;
                        state <= S_WEIGHT;
                    end
                end

                S_WEIGHT: begin
                    if (!bin[8]) bin <= bin + 1'b1;
                    if (w_done) begin
                        bin   <= 9'd0;
                        state <= S_CDF_RD;
                    end
                end

                S_CDF_RD:   state <= S_CDF_REQ;
                S_CDF_REQ:  state <= S_CDF_WAIT;
                S_CDF_WAIT: if (div_ack) state <= S_TF_WAIT;

                S_TF_WAIT: if (tf_v) begin
                    lut_k  <= tf_val;
                    lut_we <= 1'b1;
                    lut_a  <= bin[7:0];
                    lut_d  <= tf_val;
                    state  <= S_GDIV;
                end

                S_GDIV: state <= S_GDIV_WAIT;

                S_GDIV_WAIT: if (gd_done) begin
                    g_raw <= (bin[7:0] == 8'd0) ? 19'd1024 : g_div;
                    state <= S_BLEND;
                end

                S_BLEND: begin
                    g_bl  <= bl_sum[26:8];
                    state <= S_SMOOTH;
                end

                S_SMOOTH: begin
                    s_we    <= 1'b1;
                    s_wd    <= s_new;
                    gain_we <= 1'b1;
                    gain_a  <= bin[7:0];
                    gain_d  <= s_new[26:8];
                    state   <= S_NEXT;
                end

                S_NEXT: begin
                    if (bin[7:0] == 8'd255) begin
                        bin     <= 9'd0;
                        s_valid <= 1'b1;
                        done    <= 1'b1;
                        state   <= S_IDLE;
                    end
                    else begin
                        bin   <= bin + 1'b1;
                        state <= S_CDF_RD;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
