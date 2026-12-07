`timescale 1ns / 1ps
//ping-pong histogram: 2 banks x 256 bins x W bits, saturating counters
//pixels count into one bank (px_bank) while the stats engine reads + clears the other one (st_bank),
//so the video never has to wait for the statistics.
//
//pixel side is the same read-modify-write as exposure_folded/rtl/hist_unit.v:
//  cycle t = read bin, cycle t+1 = +1 and write back, bypass when the same bin comes twice in a row
//  (ram is read-first, the 2nd read would get the old count otherwise). bank travels with the pixel,
//  so the last pixels of a frame still land in the old bank after the swap.
//stats side: st_re/st_ra read st_bank (data 1 clock later), st_we writes 0 there (clear while sweeping).
//init_we clears both banks (after reset).

module ec_hist #(parameter W = 22)
(
    input clk,
    input rst,
    //pixel side
    input px_valid,
    input [7:0] px_v,
    input px_bank,
    //stats side
    input st_bank,
    input st_re,
    input [7:0] st_ra,
    output [W-1:0] st_q,
    input st_we,
    input [7:0] st_wa,
    //init
    input init_we,
    input [7:0] init_a
);
    reg we_d1, bank_d1, bypass_d1;
    reg [7:0] v_d1;
    reg [W-1:0] last_wr;

    wire [W-1:0] q0, q1;
    wire [W-1:0] ram_q = bank_d1 ? q1 : q0;
    wire [W-1:0] cur = bypass_d1 ? last_wr : ram_q;
    wire [W-1:0] nxt = (&cur) ? cur : cur + 1'b1;

    //bank b: pixels have priority (the fsm never lets both touch the same bank anyway)
    wire px_re0 = px_valid & ~px_bank;
    wire px_re1 = px_valid &  px_bank;
    wire px_we0 = we_d1 & ~bank_d1;
    wire px_we1 = we_d1 &  bank_d1;
    wire st_re0 = st_re & ~st_bank,  st_re1 = st_re & st_bank;
    wire st_we0 = st_we & ~st_bank,  st_we1 = st_we & st_bank;

    sram_1r1w #(W, 256) u_b0(.clk(clk),
        .we(px_we0 | st_we0 | init_we),
        .waddr(px_we0 ? v_d1 : (init_we ? init_a : st_wa)),
        .wdata(px_we0 ? nxt : {W{1'b0}}),
        .re(px_re0 | st_re0), .raddr(px_re0 ? px_v : st_ra), .rdata(q0));

    sram_1r1w #(W, 256) u_b1(.clk(clk),
        .we(px_we1 | st_we1 | init_we),
        .waddr(px_we1 ? v_d1 : (init_we ? init_a : st_wa)),
        .wdata(px_we1 ? nxt : {W{1'b0}}),
        .re(px_re1 | st_re1), .raddr(px_re1 ? px_v : st_ra), .rdata(q1));

    //stats read data: st_bank is constant during a sweep
    assign st_q = st_bank ? q1 : q0;

    always @(posedge clk) begin
        if (rst) begin
            we_d1     <= 1'b0;
            bypass_d1 <= 1'b0;
        end
        else begin
            we_d1     <= px_valid;
            bypass_d1 <= px_valid && we_d1 && (px_v == v_d1) && (px_bank == bank_d1);
        end
        v_d1    <= px_v;
        bank_d1 <= px_bank;
        if (we_d1) last_wr <= nxt;
    end
endmodule
