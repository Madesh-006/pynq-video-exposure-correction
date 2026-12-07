`timescale 1ns / 1ps
//exposure correction, folded + pipelined version
//
//how to use it in some other design:
//  pixel side : AXI-stream like. send V (8 bit) pixels with pix_valid, a transfer happens when
//               pix_valid && pix_ready. put pix_last = 1 on the LAST pixel of the frame (max 65536 pixels / frame).
//               pix_ready goes low while the block is processing (clear + sweeps + output = a few thousand clocks), so upstream must wait.
//               if upstream is a sensor that cant wait, put a fifo in front (a pixel sent while pix_ready=0 is NOT taken)
//  lut side   : after the last pixel the block builds a 256 entry table and streams it out, lut_valid/lut_ready.
//               lut_idx = input intensity, lut_data = new intensity in q16.16 (value/65536, 0..256, take >>16 and clip to 255 for 8 bit)
//               lut_last on idx 255. frame_done pulses when the last entry is taken, block then clears itself for the next frame
//  busy       : 1 whenever the block is NOT sitting in the pixel-collect state
//  reset      : synchronous, active high. no other setup needed
//
//dataflow:  hist_unit -> minmax_scan -> pdf_w_l_v2 -> cum sum (cum ram) -> seq_div (per bin) -> final_transformation -> lut ram -> out
//3 rams: histogram 256x16, cum 256x32, lut 256x32

module exposure_top
(
    input clk,
    input rst,
    //pixel in
    input pix_valid,
    input [7:0] pix_data,
    input pix_last,
    output pix_ready,
    //lut out
    output lut_valid,
    input lut_ready,
    output [7:0] lut_idx,
    output [31:0] lut_data,
    output lut_last,
    //status
    output frame_done,
    output busy
);
    //fsm
    wire [8:0] bin;
    wire clear_en, mm_rd, w_rd, cdf_rd, div_req, out_rd;
    wire mm_done, w_done, div_ack, tf_done;

    wire pix_fire = pix_valid & pix_ready;

    exposure_ctrl u_ctrl(
        .clk(clk), .rst(rst),
        .pix_fire_last(pix_fire & pix_last),
        .mm_done(mm_done), .w_done(w_done), .div_ack(div_ack), .tf_done(tf_done),
        .lut_ready(lut_ready),
        .bin(bin), .clear_en(clear_en), .mm_rd(mm_rd), .w_rd(w_rd), .cdf_rd(cdf_rd),
        .div_req(div_req), .out_rd(out_rd),
        .pix_ready(pix_ready), .lut_valid(lut_valid), .lut_last(lut_last),
        .frame_done(frame_done), .busy(busy)
    );

    //histogram
    wire [15:0] hist_q;

    hist_unit u_hist(
        .clk(clk), .rst(rst),
        .clear_en(clear_en), .clear_addr(bin[7:0]),
        .pix_valid(pix_fire), .pix_data(pix_data),
        .rd_en(mm_rd | w_rd), .rd_addr(bin[7:0]),
        .rd_data(hist_q)
    );

    //the ram answers 1 clock after the read is issued, so valid + addr are delayed 1 clock
    reg mm_v1, w_v1;
    reg [7:0] sweep_a1;

    always @(posedge clk) begin
        if (rst) begin
            mm_v1 <= 1'b0;
            w_v1  <= 1'b0;
        end
        else begin
            mm_v1 <= mm_rd;
            w_v1  <= w_rd;
        end
        sweep_a1 <= bin[7:0];
    end

    //min / max
    wire [15:0] pdf_max, pdf_min;

    minmax_scan u_mm(.clk(clk), .init(clear_en), .valid(mm_v1), .data(hist_q),
                     .pdf_max(pdf_max), .pdf_min(pdf_min));

    assign mm_done = mm_v1 && (sweep_a1 == 8'd255);     //last bin is being compared this clock

    //weighted pdf
    wire pw_v;
    wire [7:0] pw_a;
    wire [31:0] pw_val;

    pdf_w_l_v2 u_w(.clk(clk), .rst(rst),
                   .valid_in(w_v1), .addr_in(sweep_a1),
                   .pdf_max(pdf_max), .pdf_min(pdf_min), .pdf_l(hist_q),
                   .valid_out(pw_v), .addr_out(pw_a), .pdf_w(pw_val));

    //running sum. cum[k] = pdf_w[0] + ... + pdf_w[k] goes into the cum ram, after bin 255 'cum' = total
    //(this replaces the adder tree and the 255 parametrised_adders)
    reg [31:0] cum;
    reg cum_v;
    reg [7:0] cum_a;

    always @(posedge clk) begin
        if (rst) cum_v <= 1'b0;
        else     cum_v <= pw_v;
        cum_a <= pw_a;
        if (clear_en)  cum <= 32'd0;
        else if (pw_v) cum <= cum + pw_val;
    end

    assign w_done = cum_v && (cum_a == 8'd255);

    wire [31:0] cum_q;

    sram_1r1w #(32, 256) u_cum(.clk(clk),
                               .we(cum_v), .waddr(cum_a), .wdata(cum),
                               .re(cdf_rd), .raddr(bin[7:0]), .rdata(cum_q));

    //cdf = cum[bin] / total, one division per bin
    wire [16:0] cdf_q;

    seq_div u_div(.clk(clk), .rst(rst), .req(div_req), .num(cum_q), .den(cum),
                  .ack(div_ack), .quot(cdf_q));

    //transform. ack of the divider is the valid of this pipeline, bin is still the same bin on that clock
    wire tf_v;
    wire [7:0] tf_a;
    wire [31:0] tf_val;

    final_transformation u_tf(.clk(clk), .rst(rst),
                              .valid_in(div_ack), .addr_in(bin[7:0]),
                              .T_l({8'd0, bin[7:0]}), .cdf_l(cdf_q),
                              .valid_out(tf_v), .addr_out(tf_a), .transformed_val(tf_val));

    assign tf_done = tf_v && (tf_a == 8'd255);

    //lut ram -> output stream
    sram_1r1w #(32, 256) u_lut(.clk(clk),
                               .we(tf_v), .waddr(tf_a), .wdata(tf_val),
                               .re(out_rd), .raddr(bin[7:0]), .rdata(lut_data));

    assign lut_idx = bin[7:0];
endmodule
